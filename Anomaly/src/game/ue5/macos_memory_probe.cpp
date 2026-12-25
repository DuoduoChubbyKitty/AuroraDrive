// macOS 进程内内存探测/改写实现。
//
// 【分层】本文件只负责「UE5 语义」：对象数组遍历、vtable 类识别、FField 属性链、
// FName 解析、ESP 通道写入。所有原始内存访问都走 ue5mem::ReadMemoryInto /
// WriteMemory，由 platform 层处理 mach_vm_* 与 W^X —— 这里不直接调写权限 API，
// 避免出现第二套权限逻辑。
//
// 【为什么所有读都要过 ReadMemoryInto 而不是裸解引用】引擎未就绪时对象指针可能
// 非空但指向未映射内存，裸解引用直接 SIGSEGV 把游戏弄崩。mach_vm_read_overwrite
// 在目标不可读时返回失败而不是崩溃，这是进程内探测的安全底线。
//
// 【为什么写属性要先查 max_protection】__TEXT 段 maxprot=0x5 不含写，对它调
// mach_vm_protect 加写会返回 KERN_PROTECTION_FAILURE 甚至让调用线程 Bus error。
// 属性数据在 __DATA/__DATA_CONST（maxprot=0x3），必须校验后再写。

#include "anomaly/macos_memory_probe.hpp"

#include "memory.hpp"

#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/mach_vm.h>
#include <pthread.h>
#include <sys/mman.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <sstream>
#include <string>
#include <system_error>
#include <thread>
#include <unordered_map>
#include <utility>
#include <vector>

namespace anomaly::macos {
namespace {

// 用户态地址的合理范围：ARM64 上堆/栈/映像都在这个区间。
constexpr std::uintptr_t kMinPlausibleAddress = 0x100000000ULL;
constexpr std::uintptr_t kMaxPlausibleAddress = 0x7FFFFFFFFFFFULL;

// 对象数组的单块容量上限。实测 chunkSize=65536；超过说明布局读错了。
constexpr std::uint32_t kMaxChunkSize = 1U << 20;
constexpr std::uint32_t kMaxChunks = 1024U;
// 属性链与 FName 的长度上限，防止损坏数据导致死循环/巨量分配。
constexpr int kMaxProperties = 4096;
constexpr std::size_t kMaxNameBytes = 1024;

bool IsPlausiblePointer(std::uintptr_t value) noexcept {
    if (value < kMinPlausibleAddress || value > kMaxPlausibleAddress) return false;
    return (value & 0x7U) == 0U;  // UE 对象 8 字节对齐
}

// 查询地址所在映射。两个判据都要用：max_protection 决定「能不能写」，
// 实际区间决定「这个地址是不是真的映射过」。
struct RegionInfo {
    kern_return_t status{KERN_INVALID_ADDRESS};
    bool mapped{};
    std::uintptr_t begin{};
    std::uintptr_t end{};
    vm_prot_t protection{};
    vm_prot_t max_protection{};
};

RegionInfo QueryRegion(std::uintptr_t address) noexcept {
    RegionInfo result;
    mach_vm_address_t region = static_cast<mach_vm_address_t>(address);
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info{};
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    const kern_return_t status = mach_vm_region(
        mach_task_self(), &region, &size, VM_REGION_BASIC_INFO_64,
        reinterpret_cast<vm_region_info_t>(&info), &count, &object);
    result.status = status;
    if (object != MACH_PORT_NULL) {
        static_cast<void>(mach_port_deallocate(mach_task_self(), object));
    }
    if (status != KERN_SUCCESS) return result;
    result.mapped = true;
    result.begin = static_cast<std::uintptr_t>(region);
    result.end = result.begin + static_cast<std::uintptr_t>(size);
    result.protection = info.protection;
    result.max_protection = info.max_protection;
    return result;
}

bool IsMappedRange(std::uintptr_t address, std::size_t size) noexcept {
    if (address == 0 || size == 0) return false;
    const RegionInfo region = QueryRegion(address);
    return region.mapped && (region.protection & VM_PROT_READ) != 0 &&
        address >= region.begin && address < region.end && size <= region.end - address;
}

std::string DescribeCameraPointer(std::string_view step, std::uintptr_t storage) {
    const RegionInfo region = QueryRegion(storage);
    std::uintptr_t raw = 0;
    const bool read = storage >= region.begin && storage < region.end &&
        sizeof(raw) <= region.end - storage && (region.protection & VM_PROT_READ) != 0 &&
        ue5mem::ReadMemoryInto(storage, &raw, sizeof(raw));
    const RegionInfo pointee = read && raw != 0 ? QueryRegion(raw) : RegionInfo{};
    std::ostringstream text;
    text << ' ' << step << "={storage=0x" << std::hex << storage
         << " raw=0x" << raw << " region=[0x" << region.begin << ",0x" << region.end
         << ") prot=0x" << region.protection << " maxprot=0x" << region.max_protection
         << " pointee=[0x" << pointee.begin << ",0x" << pointee.end
         << ") pointeeProt=0x" << pointee.protection << std::dec
         << " regionStatus=" << region.status << " read=" << read << '}';
    return text.str();
}

bool IsWritableRange(std::uintptr_t address, std::size_t size) noexcept {
    if (address == 0 || size == 0) return false;
    const RegionInfo region = QueryRegion(address);
    if (!region.mapped) return false;
    if ((region.max_protection & VM_PROT_WRITE) == 0) return false;
    return address >= region.begin && address + size <= region.end;
}

template <typename T>
bool ReadAt(std::uintptr_t address, T& out) noexcept {
    return ue5mem::ReadMemoryInto(address, &out, sizeof(T));
}

// 校验读出的指针形状。目标是否可读由后续 ReadAt/ReadMemoryInto 的实际读取决定；
// 未映射的目标会安全地读取失败，无需在每条属性链上额外查询一次地址区域。
bool ReadPlausiblePointer(std::uintptr_t address, std::uintptr_t& out) noexcept {
    std::uintptr_t value = 0;
    if (!ReadAt(address, value)) return false;
    if (!IsPlausiblePointer(value)) return false;
    out = value;
    return true;
}

// UTF-16 → UTF-8。没有跨平台标准库入口，且必须与 UE 的行为一致：
// 未配对代理直接判失败返回空串，不替换成 U+FFFD。
std::string Utf16ToUtf8(const char16_t* value, std::size_t length) {
    std::string result;
    result.reserve(length);
    for (std::size_t index = 0; index < length; ++index) {
        std::uint32_t code_point = value[index];
        if (code_point >= 0xD800U && code_point <= 0xDBFFU) {
            if (index + 1U >= length) return {};
            const std::uint32_t trail = value[index + 1U];
            if (trail < 0xDC00U || trail > 0xDFFFU) return {};
            code_point = 0x10000U + ((code_point - 0xD800U) << 10U) + (trail - 0xDC00U);
            ++index;
        } else if (code_point >= 0xDC00U && code_point <= 0xDFFFU) {
            return {};
        }
        if (code_point < 0x80U) {
            result.push_back(static_cast<char>(code_point));
        } else if (code_point < 0x800U) {
            result.push_back(static_cast<char>(0xC0U | (code_point >> 6U)));
            result.push_back(static_cast<char>(0x80U | (code_point & 0x3FU)));
        } else if (code_point < 0x10000U) {
            result.push_back(static_cast<char>(0xE0U | (code_point >> 12U)));
            result.push_back(static_cast<char>(0x80U | ((code_point >> 6U) & 0x3FU)));
            result.push_back(static_cast<char>(0x80U | (code_point & 0x3FU)));
        } else {
            result.push_back(static_cast<char>(0xF0U | (code_point >> 18U)));
            result.push_back(static_cast<char>(0x80U | ((code_point >> 12U) & 0x3FU)));
            result.push_back(static_cast<char>(0x80U | ((code_point >> 6U) & 0x3FU)));
            result.push_back(static_cast<char>(0x80U | (code_point & 0x3FU)));
        }
    }
    return result;
}
// 属性定位结果：偏移 + 元素字节宽。宽度用来做类型分派
// （FVector=12、对象指针=8、标量=1/4/8），避免把指针当 float 读。
struct PropertySlot {
    std::uintptr_t offset{};
    std::uint32_t element_size{};
};

}  // namespace

struct MemoryProbe::Impl {
    ProbeConfig config;
    std::mutex channel_mutex;
    std::condition_variable channel_wakeup;
    bool channel_stopping{};
    int channel_fd{-1};
    void* channel_base{};
    std::thread channel_heartbeat;

    struct ArraySnapshot {
        std::uintptr_t items{};
        std::uint32_t count{};
        std::uint32_t num_chunks{};
    };

    bool ReadObjectArray(ArraySnapshot& out) const {
        if (config.gobjects_address == 0) return false;
        // 一次读 64 字节，覆盖到 numChunksOffset(44)+4。
        std::uint8_t raw[64]{};
        if (!ue5mem::ReadMemoryInto(config.gobjects_address, raw, sizeof(raw))) return false;
        std::memcpy(&out.items, raw + config.objects.items_offset, sizeof(out.items));
        std::memcpy(&out.count, raw + config.objects.count_offset, sizeof(out.count));
        std::memcpy(&out.num_chunks, raw + config.objects.num_chunks_offset,
                    sizeof(out.num_chunks));

        if (!IsPlausiblePointer(out.items) || !IsMappedRange(out.items, sizeof(void*))) {
            return false;
        }
        // 实测：刚启动约 1.2 万，完全加载后约 9.5 万。上限 2000 万是「布局读错」的判据。
        if (out.count == 0 || out.count > 20000000U) return false;
        if (out.num_chunks == 0 || out.num_chunks > kMaxChunks) return false;
        if (config.objects.chunk_size == 0 || config.objects.chunk_size > kMaxChunkSize) {
            return false;
        }
        return true;
    }

    std::uintptr_t ObjectAt(const ArraySnapshot& array, std::uint32_t index) const {
        const std::uint32_t per_chunk = config.objects.chunk_size;
        if (per_chunk == 0) return 0;
        const std::uint32_t chunk_index = index / per_chunk;
        const std::uint32_t within = index % per_chunk;
        if (chunk_index >= array.num_chunks) return 0;

        std::uintptr_t chunk = 0;
        if (!ReadPlausiblePointer(array.items + chunk_index * sizeof(void*), chunk)) return 0;

        const std::uintptr_t item =
            chunk + static_cast<std::uintptr_t>(within) * config.objects.item_stride;
        std::uintptr_t object = 0;
        if (!ReadAt(item, object)) return 0;
        return IsPlausiblePointer(object) ? object : 0;
    }

    // 一次性读出一整个 chunk 的对象槽位，再按 item_stride 解出每个对象指针。
    // 【为什么值得单独入口】ObjectAt 每个对象要两次 ReadMemoryInto（chunk 指针 +
    // 槽位），38.9 万对象就是 ~78 万次 mach_vm_read_overwrite；整块读把内核调用
    // 降到 numChunks 次（实测 chunkSize=65536，约 6 次），这是扫描耗时的大头。
    // 【为什么整块读而不是只读每个槽位的头 8 字节】chunk 是连续映射的槽位数组，
    // 整块读一次拿全，跨页也无所谓；按 16 字节步长逐段读反而变成每对象一次调用。
    bool ReadChunkObjects(const ArraySnapshot& array, std::uint32_t chunk_index,
                          std::uint32_t items, std::vector<std::uintptr_t>& out) const {
        out.clear();
        if (chunk_index >= array.num_chunks || items == 0) return false;
        const std::uint32_t stride = config.objects.item_stride;
        if (stride < sizeof(void*) || stride > 4096U) return false;
        // 单块字节上限 16MB：chunkSize 实测 65536 × 16B = 1MB，异常值直接退回逐对象读。
        constexpr std::size_t kMaxChunkBytes = 16U * 1024U * 1024U;
        if (static_cast<std::size_t>(items) * stride > kMaxChunkBytes) return false;

        std::uintptr_t chunk = 0;
        if (!ReadPlausiblePointer(array.items + chunk_index * sizeof(void*), chunk)) {
            return false;
        }
        const std::size_t bytes = static_cast<std::size_t>(items) * stride;
        // 先确认整段都在同一映射内，再读；跨映射时退回逐对象读（ObjectAt 自己会校验）。
        if (!IsMappedRange(chunk, bytes)) return false;

        // 缓冲区按调用复用：5Hz 下每帧 6 个 chunk，每次新分配会持续产生 MB 级抖动。
        scratch_.resize(bytes);
        if (!ue5mem::ReadMemoryInto(chunk, scratch_.data(), bytes)) return false;

        out.reserve(items);
        for (std::uint32_t index = 0; index < items; ++index) {
            std::uintptr_t object = 0;
            std::memcpy(&object, scratch_.data() + static_cast<std::size_t>(index) * stride,
                        sizeof(object));
            out.push_back(IsPlausiblePointer(object) ? object : 0);
        }
        return true;
    }

    // 块读的复用缓冲。ReadChunkObjects 是 const 方法（查询语义），缓冲用 mutable：
    // 它只是读操作的临时暂存，不构成可观察状态。
    mutable std::vector<std::uint8_t> scratch_;

    struct CachedClass {
        std::uintptr_t object{};
        std::uintptr_t vptr{};
        const std::string* name{};
    };
    mutable std::vector<std::uintptr_t> scan_objects_, chunk_objects_, scan_vptrs_;
    mutable std::vector<std::size_t> scan_read_order_;
    // 轮转校验：待读子集（地址失配槽位 + 本轮轮到的命中槽位）与游标。
    mutable std::vector<std::uint8_t> scan_page_bytes_;
    mutable std::vector<std::size_t> scan_read_subset_;
    mutable std::size_t scan_validation_cursor_{};
    // Registry-slot indexing keeps this cache compact. Address AND vptr must
    // match, but the vptr is only re-read for misses plus a rotating 1/N slice
    // of hits each cycle (see FindObjectsByClasses); same-generation address
    // reuse still invalidates immediately because the address stops matching.
    mutable std::vector<CachedClass> scan_classes_;
    mutable std::vector<std::string> scan_class_names_, scan_slot_names_;
    mutable std::unordered_map<const std::string*, std::size_t> scan_slots_;

    // 查询缓冲及布局缓存非线程安全，仅由发布线程使用。
    mutable ArraySnapshot generation_;
    mutable bool generation_valid_{};
    mutable std::unordered_map<std::uintptr_t,
        std::array<std::optional<PropertySlot>, 4>> world_location_slots_;

    void ObserveGeneration(const ArraySnapshot& snapshot) const {
        if (!generation_valid_ || generation_.items != snapshot.items ||
            generation_.count != snapshot.count || generation_.num_chunks != snapshot.num_chunks) {
            world_location_slots_.clear();
            scan_classes_.clear();
            generation_ = snapshot;
            generation_valid_ = true;
        }
    }

    std::optional<PropertySlot> FindPropertySlot(
        std::uintptr_t object, std::string_view property_name) const {
        std::optional<PropertySlot> found;
        ForEachProperty(object, [&](std::uintptr_t field) {
            if (FieldName(field) != property_name) return true;
            std::int32_t offset = 0;
            if (!ReadAt(field + config.reflection.fproperty_offset_internal, offset)) return false;
            PropertySlot slot;
            slot.offset = static_cast<std::uintptr_t>(offset);
            std::uint32_t element_size = 0;
            if (ReadAt(field + config.reflection.fproperty_element_size, element_size)) {
                slot.element_size = element_size;
            }
            found = slot;
            return false;
        });
        return found;
    }

    std::optional<PropertySlot> WorldLocationSlot(std::uintptr_t object, std::size_t index) const {
        const auto klass = ClassStructOf(object);
        if (klass == 0) return std::nullopt;
        auto& slot = world_location_slots_[klass][index];
        if (!slot) {
            constexpr const char* names[] = {"RootComponent", "Root", "SceneComponent", "RelativeLocation"};
            // Do not cache failed reflection reads; a later frame can retry.
            slot = FindPropertySlot(object, names[index]);
        }
        return slot;
    }

    // 对象 vptr = _ZTV + 16（前两槽 offset-to-top / typeinfo）。
    const std::string* ClassOf(std::uintptr_t object) const {
        if (config.class_vtables.empty()) return nullptr;
        std::uintptr_t vptr = 0;
        if (!ReadAt(object, vptr)) return nullptr;
        return ClassFromVptr(vptr);
    }

    const std::string* ClassFromVptr(std::uintptr_t vptr) const {
        if (!IsPlausiblePointer(vptr)) return nullptr;
        // 不会下溢：IsPlausiblePointer 已把 vptr 下界钳在 0x100000000，
        // 减去两个前置槽（16 字节）仍远大于 0。
        const std::uintptr_t ztv = vptr - 2 * sizeof(void*);

        const auto found = std::lower_bound(
            config.class_vtables.begin(), config.class_vtables.end(), ztv,
            [](const std::pair<std::uintptr_t, std::string>& entry, std::uintptr_t value) {
                return entry.first < value;
            });
        if (found == config.class_vtables.end() || found->first != ztv) return nullptr;
        return &found->second;
    }

    // 只读暴露 vtable 表：批量扫描要用「类名字符串的地址」做命中键。
    // ClassOf 返回的就是表内元素的地址，表构造后不再改动，因此该地址稳定；
    // 用它做键可以让每个对象只做一次指针哈希，而不是一次字符串哈希。
    const std::vector<std::pair<std::uintptr_t, std::string>>& ClassVtables() const noexcept {
        return config.class_vtables;
    }

    std::uintptr_t ClassStructOf(std::uintptr_t object) const {
        std::uintptr_t klass = 0;
        if (!ReadPlausiblePointer(object + config.reflection.object_class, klass)) return 0;
        return klass;
    }

    // 沿继承链枚举属性：先本类，再 superStruct 指向的父类，直到链顶。
    // 【为什么必须递归】Velocity / Collision / Health 这类属性多数定义在
    // AActor/APawn 等父类上，只查本类 UStruct.propertyLink 找不到它们。
    // 【为什么防环】继承链数据异常时 superStruct 可能指回自己或形成环；
    // 用 visited 集合 + 深度上限双保险，避免死循环把游戏主线程卡死。
    template <typename Callback>
    void ForEachProperty(std::uintptr_t object, Callback&& callback) const {
        constexpr int kMaxInheritanceDepth = 32;
        constexpr std::size_t kMaxVisited = 64;
        std::uintptr_t visited[kMaxVisited]{};
        std::size_t visited_count = 0;

        std::uintptr_t klass = ClassStructOf(object);
        for (int depth = 0; depth < kMaxInheritanceDepth && klass != 0; ++depth) {
            // 防环：这个 UStruct 已经走过就停止。
            bool already_seen = false;
            for (std::size_t index = 0; index < visited_count; ++index) {
                if (visited[index] == klass) {
                    already_seen = true;
                    break;
                }
            }
            if (already_seen) return;
            if (visited_count < kMaxVisited) visited[visited_count++] = klass;

            std::uintptr_t field = 0;
            if (ReadPlausiblePointer(
                    klass + config.reflection.ustruct_property_link, field)) {
                for (int index = 0; index < kMaxProperties && field != 0; ++index) {
                    std::uintptr_t next = 0;
                    const bool has_next =
                        ReadPlausiblePointer(field + config.reflection.ffield_next, next);
                    if (!callback(field)) return;
                    if (!has_next || next == field) break;
                    field = next;
                }
            }

            // 继续父类。superStruct 为 0 表示已到链顶。
            std::uintptr_t parent = 0;
            if (!ReadPlausiblePointer(
                    klass + config.reflection.ustruct_super_struct, parent)) {
                return;
            }
            klass = parent;
        }
    }

    // 把 FField 的 FName 索引解析成字符串。
    // 布局来自 profile 的 names.*；地址是 ue5.FNamePool 的运行时地址。
    // 任一条件不满足返回空串（明确不可用，而不是猜）。
    std::string ResolveName(std::uint32_t id) const {
        if (id == 0 || config.fname_pool_address == 0) return {};
        const auto& names = config.names;
        if (names.block_bits == 0 || names.block_bits >= 31) return {};
        // 边界校验与 ue5_assets.cpp 的 ReadUe5AssetName 保持一致：
        //   · block_bits 超过 16 会让 entry_index 的乘法溢出到别的 block；
        //   · entry_stride 超过 16 不是合法对齐单位，会把地址算到 block 外；
        //   · block_index 上限防止 pool 指针数组被越界索引。
        // 这三条在 profile 被改坏或读到脏数据时是最后一道防线。
        if (names.entry_stride == 0 || names.entry_stride > 16 ||
            names.header_length_shift == 0 || names.header_length_shift >= 16) {
            return {};
        }

        const std::uint32_t block_index = id >> names.block_bits;
        // 与权威实现相同的上限：FNamePool 的 block 指针表不会超过这个规模。
        if (block_index >= 8192) return {};
        const std::uint32_t entry_index = id & ((std::uint32_t{1} << names.block_bits) - 1U);

        std::uintptr_t block = 0;
        const std::uintptr_t block_slot =
            config.fname_pool_address + names.blocks_offset +
            static_cast<std::uintptr_t>(block_index) * sizeof(std::uintptr_t);
        if (!ReadPlausiblePointer(block_slot, block)) return {};

        const std::uintptr_t entry =
            block + static_cast<std::uintptr_t>(entry_index) * names.entry_stride;
        std::uint16_t header = 0;
        if (!ReadAt(entry, header)) return {};

        const std::size_t length = header >> names.header_length_shift;
        const bool wide = (header & 1U) != 0;
        if (length == 0 || length > kMaxNameBytes) return {};

        const std::uintptr_t text_address = entry + sizeof(header);
        if (!wide) {
            std::string result(length, '\0');
            if (!ue5mem::ReadMemoryInto(text_address, result.data(), result.size())) return {};
            return result;
        }
        std::vector<char16_t> utf16(length);
        if (!ue5mem::ReadMemoryInto(text_address, utf16.data(),
                                    utf16.size() * sizeof(char16_t))) {
            return {};
        }
        return Utf16ToUtf8(utf16.data(), utf16.size());
    }

    std::string FieldName(std::uintptr_t field) const {
        std::uint32_t index = 0;
        if (!ReadAt(field + config.reflection.ffield_name, index)) return {};
        return ResolveName(index);
    }
};

MemoryProbe::MemoryProbe(ProbeConfig config) : impl_(std::make_unique<Impl>()) {
    impl_->config = std::move(config);
    std::sort(impl_->config.class_vtables.begin(), impl_->config.class_vtables.end(),
              [](const auto& left, const auto& right) { return left.first < right.first; });
}

MemoryProbe::~MemoryProbe() {
    if (impl_->channel_heartbeat.joinable()) {
        {
            std::lock_guard lock(impl_->channel_mutex);
            impl_->channel_stopping = true;
        }
        impl_->channel_wakeup.notify_one();
        impl_->channel_heartbeat.join();
    }
    if (impl_->channel_base != nullptr) munmap(impl_->channel_base, esp::kTotalSize);
    if (impl_->channel_fd >= 0) close(impl_->channel_fd);
}

bool MemoryProbe::Initialize() {
    // 布局必须由 Profile 提供。缺失说明接线错误，直接失败而不是读错偏移。
    const auto& objects = impl_->config.objects;
    if (objects.chunk_size == 0 || objects.item_stride == 0 || objects.items_offset == 0 ||
        objects.count_offset == 0 || objects.num_chunks_offset == 0) {
        return false;
    }
    Impl::ArraySnapshot snapshot;
    if (!impl_->ReadObjectArray(snapshot)) return false;
    if (snapshot.count == 0) return false;
    // 至少要能读到一个对象才算就绪；数组已分配但全空说明还在早期加载。
    if (impl_->ObjectAt(snapshot, 0) == 0) return false;
    impl_->ObserveGeneration(snapshot);
    ready_ = true;
    return true;
}

std::uint32_t MemoryProbe::ObjectCount() const {
    Impl::ArraySnapshot snapshot;
    if (!impl_->ReadObjectArray(snapshot)) return 0;
    return snapshot.count;
}

std::vector<ProbeObject> MemoryProbe::FindObjectsByClass(
    std::string_view class_name, std::size_t limit) const {
    std::vector<ProbeObject> result;
    if (!ready_ || class_name.empty()) return result;

    Impl::ArraySnapshot snapshot;
    if (!impl_->ReadObjectArray(snapshot)) return result;

    const std::uint32_t scan_limit =
        std::min(snapshot.count, impl_->config.max_objects_to_scan);
    for (std::uint32_t index = 0; index < scan_limit && result.size() < limit; ++index) {
        const std::uintptr_t object = impl_->ObjectAt(snapshot, index);
        if (object == 0) continue;
        const std::string* name = impl_->ClassOf(object);
        // 精确比较：用 strstr("PlayerCharacter") 会误中
        // UHTPlayerCharacterStateDataAsset（实测踩过），必须完整类名。
        if (name == nullptr || *name != class_name) continue;
        result.push_back({object, *name});
    }
    return result;
}

std::unordered_map<std::string, std::vector<ProbeObject>> MemoryProbe::FindObjectsByClasses(
    const std::vector<std::string>& class_names, std::size_t limit_per_class) const {
    std::unordered_map<std::string, std::vector<ProbeObject>> result;
    if (!ready_ || class_names.empty()) return result;

    // The configured table is immutable. Rebuild its target index only when
    // the caller changes the ordered class list; empty names and duplicates
    // preserve the public method's existing semantics.
    if (impl_->scan_class_names_ != class_names) {
        impl_->scan_class_names_ = class_names;
        impl_->scan_slot_names_.clear();
        impl_->scan_slots_.clear();
        std::unordered_map<std::string, std::size_t> target_index;
        for (const auto& name : class_names) {
            if (!name.empty() && target_index.emplace(name, impl_->scan_slot_names_.size()).second) {
                impl_->scan_slot_names_.push_back(name);
            }
        }
        impl_->scan_slots_.reserve(target_index.size() * 2);
        for (const auto& entry : impl_->ClassVtables()) {
            const auto found = target_index.find(entry.second);
            if (found != target_index.end()) impl_->scan_slots_.emplace(&entry.second, found->second);
        }
    }
    const auto& slot_names = impl_->scan_slot_names_;
    const auto& slot_by_class_address = impl_->scan_slots_;
    if (slot_names.empty()) return result;
    if (limit_per_class == 0) {
        for (const auto& name : slot_names) result.emplace(name, std::vector<ProbeObject>{});
        return result;
    }

    // 桶按输入顺序预建，返回的 map 里每个类名都有条目（可能是空桶），
    // 调用方不需要先判存在再取值。
    std::vector<std::vector<ProbeObject>> buckets(slot_names.size());
    for (auto& bucket : buckets) {
        bucket.reserve(std::min<std::size_t>(limit_per_class, 32));
    }

    // 只读一次 GObjects、只遍历一次对象数组——这是本入口存在的全部理由。
    Impl::ArraySnapshot snapshot;
    if (!impl_->ReadObjectArray(snapshot)) return result;
    impl_->ObserveGeneration(snapshot);
    const std::uint32_t scan_limit =
        std::min(snapshot.count, impl_->config.max_objects_to_scan);
    const std::uint32_t per_chunk = impl_->config.objects.chunk_size;

    // Keep registry order for the public buckets, and group reads by address separately.
    auto& object_addresses = impl_->scan_objects_;
    object_addresses.reserve(scan_limit);
    bool addresses_changed = false;
    std::size_t object_count = 0;
    const auto record_object = [&](std::uintptr_t object) {
        if (object_count == object_addresses.size()) {
            object_addresses.push_back(object);
            addresses_changed = true;
        } else {
            addresses_changed |= object_addresses[object_count] != object;
            object_addresses[object_count] = object;
        }
        ++object_count;
    };
    if (per_chunk > 0) {
        auto& objects = impl_->chunk_objects_;
        for (std::uint32_t chunk_index = 0; chunk_index < snapshot.num_chunks; ++chunk_index) {
            const std::uint32_t chunk_start = chunk_index * per_chunk;
            if (chunk_start >= scan_limit) break;
            const std::uint32_t items = std::min(per_chunk, scan_limit - chunk_start);
            if (impl_->ReadChunkObjects(snapshot, chunk_index, items, objects)) {
                for (const auto object : objects) record_object(object);
            } else {
                for (std::uint32_t index = 0; index < items; ++index) {
                    record_object(impl_->ObjectAt(snapshot, chunk_start + index));
                }
            }
        }
    } else {
        for (std::uint32_t index = 0; index < scan_limit; ++index) {
            record_object(impl_->ObjectAt(snapshot, index));
        }
    }

    if (object_addresses.size() != object_count) {
        addresses_changed = true;
        object_addresses.resize(object_count);
    }
    auto& read_order = impl_->scan_read_order_;
    if (addresses_changed) {
        read_order.clear();
        read_order.reserve(object_addresses.size());
        for (std::size_t index = 0; index < object_addresses.size(); ++index) {
            if (object_addresses[index] != 0) read_order.push_back(index);
        }
        std::sort(read_order.begin(), read_order.end(), [&](std::size_t left, std::size_t right) {
            return object_addresses[left] < object_addresses[right];
        });
    }
    // ── 轮转抽样校验：只重读「地址失配槽位 + 1/N 的缓存命中」的 vptr ──────────
    // 全量重读约 21K 页（43 万注册表槽）单周期约 50ms，5Hz 下占 25% 单核。
    // 类缓存按「槽位地址 + vptr」双匹配：地址复用会立即失配重读；类型翻转只
    // 表现为同地址上的 vptr 变化，轮转抽样（默认 N=8，每条目约 1.6s 轮到一次）
    // 足以捕获。世界/关卡切换由 ObserveGeneration 清空整个缓存，天然回到全量。
    auto& cached_classes = impl_->scan_classes_;
    cached_classes.resize(object_addresses.size());
    const auto stride = std::max<std::size_t>(impl_->config.scan_validation_stride, 1);
    const auto total = read_order.size();
    if (impl_->scan_validation_cursor_ > total) impl_->scan_validation_cursor_ = 0;
    const auto block = (total + stride - 1) / stride;
    const auto slice_end =
        std::min<std::size_t>(total, impl_->scan_validation_cursor_ + block);
    auto& subset = impl_->scan_read_subset_;
    subset.clear();
    for (std::size_t position = 0; position < total; ++position) {
        const auto index = read_order[position];
        if (cached_classes[index].object == object_addresses[index] &&
            (position < impl_->scan_validation_cursor_ || position >= slice_end)) {
            continue;  // 缓存命中且不在本轮校验窗口：直接信任缓存里的类
        }
        subset.push_back(index);  // 地址失配（新对象/读失败重试）或轮到校验
    }
    impl_->scan_validation_cursor_ = slice_end >= total ? 0 : slice_end;

    auto& vptrs = impl_->scan_vptrs_;
    vptrs.assign(object_addresses.size(), 0);
    const auto page_size = static_cast<std::size_t>(getpagesize());
    auto& page_bytes = impl_->scan_page_bytes_;
    page_bytes.resize(page_size);
    for (std::size_t begin = 0; begin < subset.size();) {
        const auto first = object_addresses[subset[begin]];
        const auto page = first / page_size;
        std::size_t end = begin + 1;
        while (end < subset.size() && object_addresses[subset[end]] / page_size == page) {
            ++end;
        }
        const auto last = object_addresses[subset[end - 1]];
        const auto bytes = static_cast<std::size_t>(last - first) + sizeof(std::uintptr_t);
        const bool read = ue5mem::ReadMemoryInto(first, page_bytes.data(), bytes);
        for (std::size_t position = begin; position < end; ++position) {
            const auto index = subset[position];
            if (read) {
                std::memcpy(&vptrs[index], page_bytes.data() + object_addresses[index] - first,
                            sizeof(vptrs[index]));
            } else {
                static_cast<void>(ReadAt(object_addresses[index], vptrs[index]));
            }
        }
        begin = end;
    }
    // 校验结果回写：vptr 未变 → 缓存续期；变了（类型翻转）→ 立即重解析；
    // 读取失败（vptr==0）→ 清空条目，下一周期作为失配重试。
    for (const auto index : subset) {
        auto& cached = cached_classes[index];
        const auto object = object_addresses[index];
        const auto vptr = vptrs[index];
        if (cached.object == object && cached.vptr == vptr) continue;
        if (vptr == 0) {
            cached = {};
            continue;
        }
        cached = {object, vptr, impl_->ClassFromVptr(vptr)};
    }

    std::size_t remaining = buckets.size();
    std::vector<bool> full(buckets.size(), false);
    // 每个类都收满 limit 后就没有继续扫的必要（典型是 limit=32、场景里同类别很多）。
    const auto visit = [&](std::size_t index) -> bool {
        if (object_addresses[index] == 0) return true;
        // vptr 的读取与缓存刷新已在抽样阶段完成；这里只消费缓存结果。
        const std::string* name = cached_classes[index].name;
        if (name == nullptr) return true;
        // 精确匹配：键就是 ClassOf 命中的那个表内元素地址，与 FindObjectsByClass
        // 的 `*name != class_name` 是同一判据（同一次 lower_bound 命中），禁止 substring。
        const auto found = slot_by_class_address.find(name);
        if (found == slot_by_class_address.end()) return true;
        const std::size_t slot = found->second;
        if (full[slot]) return true;
        const auto object = object_addresses[index];
        buckets[slot].push_back({object, *name});
        if (buckets[slot].size() >= limit_per_class) {
            full[slot] = true;
            --remaining;
            if (remaining == 0) return false;  // 全部收满，提前结束
        }
        return true;
    };

    for (std::size_t index = 0; index < object_addresses.size(); ++index) {
        if (!visit(index)) break;
    }

    // 统一收尾：任何提前结束路径都必须在这里把已收集的桶交给调用方。
    result.reserve(slot_names.size());
    for (std::size_t slot = 0; slot < slot_names.size(); ++slot) {
        result.emplace(slot_names[slot], std::move(buckets[slot]));
    }
    return result;
}

std::vector<std::pair<std::string, std::size_t>> MemoryProbe::ClassTally(
    std::size_t limit) const {
    std::vector<std::pair<std::string, std::size_t>> result;
    if (!ready_) return result;

    Impl::ArraySnapshot snapshot;
    if (!impl_->ReadObjectArray(snapshot)) return result;

    std::unordered_map<std::string, std::size_t> tally;
    const std::uint32_t scan_limit =
        std::min(snapshot.count, impl_->config.max_objects_to_scan);
    for (std::uint32_t index = 0; index < scan_limit; ++index) {
        const std::uintptr_t object = impl_->ObjectAt(snapshot, index);
        if (object == 0) continue;
        const std::string* name = impl_->ClassOf(object);
        if (name == nullptr) continue;
        if (name->rfind("AHT", 0) != 0 && name->rfind("UHT", 0) != 0) continue;
        ++tally[*name];
    }
    result.assign(tally.begin(), tally.end());
    std::sort(result.begin(), result.end(), [](const auto& left, const auto& right) {
        if (left.second != right.second) return left.second > right.second;
        return left.first < right.first;
    });
    if (result.size() > limit) result.resize(limit);
    return result;
}
std::optional<std::uintptr_t> MemoryProbe::FindPropertyOffset(
    std::uintptr_t object, std::string_view property_name) const {
    if (!ready_ || object == 0 || property_name.empty()) return std::nullopt;
    std::optional<std::uintptr_t> found;
    impl_->ForEachProperty(object, [&](std::uintptr_t field) -> bool {
        const std::string name = impl_->FieldName(field);
        if (name != property_name) return true;
        std::int32_t offset = 0;
        if (!ReadAt(field + impl_->config.reflection.fproperty_offset_internal, offset)) {
            return false;
        }
        found = static_cast<std::uintptr_t>(offset);
        return false;  // 找到即停
    });
    return found;
}

PropertyValue MemoryProbe::ReadStructField(
    std::uintptr_t object, std::string_view struct_name, std::string_view nested_path,
    std::string_view field_name) const {
    PropertyValue value;
    if (!ready_ || object == 0 || struct_name.empty() || field_name.empty()) return value;

    // 1) 在对象上找这个内嵌结构体属性，取出它的 UScriptStruct 指针。
    //    同时记下结构体属性在对象内的偏移（内嵌结构体的值就在 object + offset）。
    std::uintptr_t struct_offset = 0;
    std::uintptr_t script_struct = 0;
    bool found_struct = false;
    impl_->ForEachProperty(object, [&](std::uintptr_t field) -> bool {
        if (impl_->FieldName(field) != struct_name) return true;
        std::int32_t offset = 0;
        if (!ReadAt(field + impl_->config.reflection.fproperty_offset_internal, offset)) {
            return false;
        }
        struct_offset = static_cast<std::uintptr_t>(offset);
        // FStructProperty::Struct 是相对 FField 起点的指针字段。
        if (!ReadPlausiblePointer(
                field + impl_->config.reflection.fstruct_property_struct, script_struct)) {
            return false;
        }
        found_struct = true;
        return false;
    });
    if (!found_struct || script_struct == 0) return value;

    // 2) 沿 nested_path（点分，如 "POV"）逐层下钻。每一层都是内嵌结构体，
    //    需要再从当前 UScriptStruct 的 propertyLink 里找下一层。
    std::uintptr_t current_struct = script_struct;
    std::uintptr_t current_offset = struct_offset;

    const auto read_leaf = [&](std::uintptr_t parent_struct, std::uintptr_t parent_offset,
                               std::string_view name) -> PropertyValue {
        PropertyValue leaf;
        std::uintptr_t leaf_offset = 0;
        std::uint32_t leaf_size = 0;
        bool found = false;
        // UScriptStruct 是 UStruct 的派生类，propertyLink 在 UStruct 布局里，
        // 与普通 UClass 一致，所以复用同一个偏移。
        std::uintptr_t field = 0;
        if (!ReadPlausiblePointer(
                parent_struct + impl_->config.reflection.ustruct_property_link, field)) {
            return leaf;
        }
        for (int index = 0; index < kMaxProperties && field != 0; ++index) {
            std::uintptr_t next = 0;
            const bool has_next =
                ReadPlausiblePointer(field + impl_->config.reflection.ffield_next, next);
            if (impl_->FieldName(field) == name) {
                std::int32_t offset = 0;
                if (ReadAt(field + impl_->config.reflection.fproperty_offset_internal, offset)) {
                    leaf_offset = static_cast<std::uintptr_t>(offset);
                    found = true;
                }
                static_cast<void>(
                    ReadAt(field + impl_->config.reflection.fproperty_element_size, leaf_size));
                break;
            }
            if (!has_next || next == field) break;
            field = next;
        }
        if (!found) return leaf;

        const std::uintptr_t address = object + parent_offset + leaf_offset;
        // UE5 LWC：FVector / FRotator 是 3×double（24 字节）。缺这个分支会把
        // double 的头 4 字节按 float 读出去，返回 kFloat 而不是 kVector3——
        // 相机 POV 的 Location/Rotation 就是这样被判成「不可用」的
        // （PID 89900 实测 FMinimalViewInfo: Location@0 elem=24、Rotation@24 elem=24）。
        if (leaf_size == 24) {
            double xyz[3]{};
            if (!ReadAt(address, xyz[0]) || !ReadAt(address + 8, xyz[1]) ||
                !ReadAt(address + 16, xyz[2])) {
                return leaf;
            }
            if (!std::isfinite(xyz[0]) || !std::isfinite(xyz[1]) || !std::isfinite(xyz[2])) {
                return leaf;
            }
            leaf.kind = PropertyValue::Kind::kVector3;
            leaf.vector[0] = static_cast<float>(xyz[0]);
            leaf.vector[1] = static_cast<float>(xyz[1]);
            leaf.vector[2] = static_cast<float>(xyz[2]);
            return leaf;
        }
        if (leaf_size == 12) {
            float xyz[3]{};
            if (!ReadAt(address, xyz[0]) || !ReadAt(address + 4, xyz[1]) ||
                !ReadAt(address + 8, xyz[2])) {
                return leaf;
            }
            if (!std::isfinite(xyz[0]) || !std::isfinite(xyz[1]) || !std::isfinite(xyz[2])) {
                return leaf;
            }
            leaf.kind = PropertyValue::Kind::kVector3;
            leaf.vector[0] = xyz[0];
            leaf.vector[1] = xyz[1];
            leaf.vector[2] = xyz[2];
            return leaf;
        }
        if (leaf_size == 8) {
            std::uint64_t raw = 0;
            if (!ReadAt(address, raw)) return leaf;
            double as_double = 0.0;
            std::memcpy(&as_double, &raw, sizeof(as_double));
            if (!std::isfinite(as_double)) return leaf;
            leaf.kind = PropertyValue::Kind::kDouble;
            leaf.double_value = as_double;
            return leaf;
        }
        float as_float = 0.0f;
        if (!ReadAt(address, as_float) || !std::isfinite(as_float)) return leaf;
        leaf.kind = PropertyValue::Kind::kFloat;
        leaf.float_value = as_float;
        return leaf;
    };

    // nested_path 形如 "POV" 或 "A.B"：逐层换 UScriptStruct 并累加偏移。
    std::size_t start = 0;
    while (start <= nested_path.size()) {
        const std::size_t dot = nested_path.find('.', start);
        const std::string_view segment = nested_path.substr(
            start, dot == std::string_view::npos ? std::string_view::npos : dot - start);
        if (segment.empty()) break;

        // 在当前结构体里找这个中间字段，它必须也是结构体属性。
        std::uintptr_t next_struct = 0;
        std::uintptr_t next_offset = 0;
        bool found_mid = false;
        std::uintptr_t field = 0;
        if (!ReadPlausiblePointer(
                current_struct + impl_->config.reflection.ustruct_property_link, field)) {
            return value;
        }
        for (int index = 0; index < kMaxProperties && field != 0; ++index) {
            std::uintptr_t next = 0;
            const bool has_next =
                ReadPlausiblePointer(field + impl_->config.reflection.ffield_next, next);
            if (impl_->FieldName(field) == segment) {
                std::int32_t offset = 0;
                if (ReadAt(field + impl_->config.reflection.fproperty_offset_internal, offset)) {
                    next_offset = static_cast<std::uintptr_t>(offset);
                }
                if (ReadPlausiblePointer(
                        field + impl_->config.reflection.fstruct_property_struct, next_struct)) {
                    found_mid = next_struct != 0;
                }
                break;
            }
            if (!has_next || next == field) break;
            field = next;
        }
        if (!found_mid) return value;
        current_offset += next_offset;
        current_struct = next_struct;

        if (dot == std::string_view::npos) break;
        start = dot + 1;
    }

    const auto leaf = read_leaf(current_struct, current_offset, field_name);
    return leaf;
}

std::vector<MemoryProbe::PropertyInfo> MemoryProbe::EnumerateProperties(
    std::uintptr_t object) const {
    std::vector<PropertyInfo> result;
    if (!ready_ || object == 0) return result;

    impl_->ForEachProperty(object, [&](std::uintptr_t field) -> bool {
        PropertyInfo info;
        info.name = impl_->FieldName(field);
        std::int32_t offset = 0;
        if (ReadAt(field + impl_->config.reflection.fproperty_offset_internal, offset)) {
            info.offset = static_cast<std::uintptr_t>(offset);
        }
        std::uint32_t element_size = 0;
        static_cast<void>(
            ReadAt(field + impl_->config.reflection.fproperty_element_size, element_size));
        info.element_size = element_size;

        // 结构体属性：记录 UScriptStruct 的类名与它的字段名，
        // 让调用方能在真机上直接发现「哪个字段是相机结构体、里面有什么」，
        // 不需要预先知道结构体叫什么。
        std::uintptr_t script_struct = 0;
        if (impl_->config.reflection.fstruct_property_struct != 0 &&
            ReadPlausiblePointer(
                field + impl_->config.reflection.fstruct_property_struct, script_struct) &&
            script_struct != 0) {
            // UScriptStruct 是 UObject，但它未必在 vtable 清单里（清单只登记
            // 游戏里出现过的 Actor 类），所以 ClassOf 可能返回 null。这里退一步：
            // 只要该字段确实是结构体属性，就标记 "struct"，让调用方按
            // nested_fields 判断它是不是相机结构体。不为此猜类名。
            const std::string* script_name = impl_->ClassOf(script_struct);
            info.type_name = script_name != nullptr ? *script_name : "struct";

            std::uintptr_t nested = 0;
            if (ReadPlausiblePointer(
                    script_struct + impl_->config.reflection.ustruct_property_link, nested)) {
                for (int nested_index = 0;
                     nested_index < 32 && nested != 0; ++nested_index) {
                    const std::string nested_name = impl_->FieldName(nested);
                    if (!nested_name.empty()) info.nested_fields.push_back(nested_name);
                    std::uintptr_t next = 0;
                    if (!ReadPlausiblePointer(
                            nested + impl_->config.reflection.ffield_next, next) ||
                        next == nested) {
                        break;
                    }
                    nested = next;
                }
            }
        }

        result.push_back(std::move(info));
        return result.size() < static_cast<std::size_t>(kMaxProperties);
    });
    return result;
}

namespace {

PropertyValue ReadPropertySlot(std::uintptr_t object, const PropertySlot& slot) {
    PropertyValue value;
    const std::uintptr_t address = object + slot.offset;

    // 按元素宽度分派。宽度来自 FProperty::ElementSize，是可靠的类型线索：
    //   · 12 字节 → FVector（3 × float）
    //   · 8 字节  → 可能是 double、int64 或 UObject*。这里的取舍：宽度 8 且值
    //     看起来像本进程内的合法对象地址时按 kObjectPtr 返回，否则按 double。
    //     这个判定顺序很重要——对象指针被当 double 读出去会变成天文数字，
    //     上层会把它当坐标算出屏幕外的值。
    //   · 4 字节  → float / int32 / uint32，按 float 返回（UE 的数值属性以 float 为主）
    //   · 1 字节  → bool / uint8
    // 【UE5 LWC：FVector 是 3×double，共 24 字节】
    // 这是本移植中最容易踩的一个坑：按 float(12B) 读 24 字节的 LWC 向量，
    // 会把两个 double 的字节按 float 重新解释，得到 NaN 或 10^21 量级的垃圾值。
    // 真机实测同一组件同一偏移：double 读 (-481.451, -56.756, 151.497)，
    // float 读 (-3.07e21, -3.97, 1.13e8)。所以必须先判 24 字节走 double。
    if (slot.element_size == 24) {
        double xyz[3]{};
        if (!ReadAt(address, xyz[0]) || !ReadAt(address + 8, xyz[1]) ||
            !ReadAt(address + 16, xyz[2])) {
            return value;
        }
        if (!std::isfinite(xyz[0]) || !std::isfinite(xyz[1]) || !std::isfinite(xyz[2])) {
            return value;
        }
        value.kind = PropertyValue::Kind::kVector3;
        value.vector[0] = static_cast<float>(xyz[0]);
        value.vector[1] = static_cast<float>(xyz[1]);
        value.vector[2] = static_cast<float>(xyz[2]);
        return value;
    }

    if (slot.element_size == 12) {
        float xyz[3]{};
        if (!ReadAt(address, xyz[0]) || !ReadAt(address + 4, xyz[1]) ||
            !ReadAt(address + 8, xyz[2])) {
            return value;
        }
        if (!std::isfinite(xyz[0]) || !std::isfinite(xyz[1]) || !std::isfinite(xyz[2])) {
            return value;
        }
        value.kind = PropertyValue::Kind::kVector3;
        value.vector[0] = xyz[0];
        value.vector[1] = xyz[1];
        value.vector[2] = xyz[2];
        return value;
    }
    if (slot.element_size == 8) {
        std::uint64_t raw = 0;
        if (!ReadAt(address, raw)) return value;
        const auto as_pointer = static_cast<std::uintptr_t>(raw);
        if (as_pointer != 0 && IsPlausiblePointer(as_pointer)) {
            value.kind = PropertyValue::Kind::kObjectPtr;
            value.object_ptr = as_pointer;
            return value;
        }
        double as_double = 0.0;
        std::memcpy(&as_double, &raw, sizeof(as_double));
        if (!std::isfinite(as_double)) return value;
        value.kind = PropertyValue::Kind::kDouble;
        value.double_value = as_double;
        return value;
    }
    if (slot.element_size == 1) {
        std::uint8_t byte = 0;
        if (!ReadAt(address, byte)) return value;
        value.kind = PropertyValue::Kind::kBool;
        value.bool_value = byte != 0;
        return value;
    }
    // 4 字节及未知宽度：按 float 读（UE 最常见的数值类型）。
    float as_float = 0.0f;
    if (!ReadAt(address, as_float)) return value;
    if (!std::isfinite(as_float)) return value;
    value.kind = PropertyValue::Kind::kFloat;
    value.float_value = as_float;
    return value;
}

}  // namespace

PropertyValue MemoryProbe::ReadProperty(
    std::uintptr_t object, std::string_view property_name) const {
    if (!ready_ || object == 0 || property_name.empty()) return {};
    const auto slot = impl_->FindPropertySlot(object, property_name);
    return slot ? ReadPropertySlot(object, *slot) : PropertyValue{};
}

bool MemoryProbe::WriteProperty(
    std::uintptr_t object, std::string_view property_name, const PropertyValue& value) {
    if (!ready_ || object == 0 || property_name.empty() || !value.Available()) return false;
    const auto offset = FindPropertyOffset(object, property_name);
    if (!offset.has_value()) return false;

    const std::uintptr_t address = object + *offset;
    switch (value.kind) {
        case PropertyValue::Kind::kBool: {
            const std::uint8_t byte = value.bool_value ? 1 : 0;
            if (!IsWritableRange(address, sizeof(byte))) return false;
            return ue5mem::WriteMemory(address, &byte, sizeof(byte));
        }
        case PropertyValue::Kind::kInt32:
            if (!IsWritableRange(address, sizeof(value.int32_value))) return false;
            return ue5mem::WriteMemory(address, &value.int32_value, sizeof(value.int32_value));
        case PropertyValue::Kind::kUInt32:
            if (!IsWritableRange(address, sizeof(value.uint32_value))) return false;
            return ue5mem::WriteMemory(address, &value.uint32_value, sizeof(value.uint32_value));
        case PropertyValue::Kind::kInt64:
            if (!IsWritableRange(address, sizeof(value.int64_value))) return false;
            return ue5mem::WriteMemory(address, &value.int64_value, sizeof(value.int64_value));
        case PropertyValue::Kind::kFloat:
            if (!IsWritableRange(address, sizeof(value.float_value))) return false;
            return ue5mem::WriteMemory(address, &value.float_value, sizeof(value.float_value));
        case PropertyValue::Kind::kDouble:
            if (!IsWritableRange(address, sizeof(value.double_value))) return false;
            return ue5mem::WriteMemory(address, &value.double_value, sizeof(value.double_value));
        case PropertyValue::Kind::kObjectPtr: {
            // 写对象指针属于高风险操作（指针写错会让游戏访问野地址）。
            // 只允许写入本进程内的合法对象地址；0（置空）也允许，语义是解引用。
            if (value.object_ptr != 0 && !IsPlausiblePointer(value.object_ptr)) return false;
            const auto raw = static_cast<std::uint64_t>(value.object_ptr);
            if (!IsWritableRange(address, sizeof(raw))) return false;
            return ue5mem::WriteMemory(address, &raw, sizeof(raw));
        }
        case PropertyValue::Kind::kVector3:
        case PropertyValue::Kind::kRotator:
            if (!IsWritableRange(address, sizeof(value.vector))) return false;
            return ue5mem::WriteMemory(address, value.vector, sizeof(value.vector));
        case PropertyValue::Kind::kUnavailable:
            return false;
    }
    return false;
}

namespace {

// 读 object+offset 处的对象指针并校验。offset == 0 表示 profile 没给这个键，
// 直接视为不可用——绝不用 0 偏移去"碰巧"读第一个字段。
bool ReadPointerAtOffset(std::uintptr_t object, std::uintptr_t offset,
                         std::uintptr_t& out) noexcept {
    if (object == 0 || offset == 0) return false;
    return ReadPlausiblePointer(object + offset, out);
}

// 读绝对地址处的 UE5 LWC 向量（3×double，24 字节）。
// 相机 POV 的 Location / Rotation 就是这种类型：PID 89900 实测
// FMinimalViewInfo.Location 在 +0、elem=24，Rotation 在 +24、elem=24。
// 按 double 读是唯一正确的解释；按 float 读会得到 1e21 量级垃圾值。
bool ReadLwcVector(std::uintptr_t address, float out[3]) noexcept {
    if (address == 0 || out == nullptr) return false;
    double xyz[3]{};
    if (!ReadAt(address, xyz[0]) || !ReadAt(address + 8, xyz[1]) ||
        !ReadAt(address + 16, xyz[2])) {
        return false;
    }
    if (!std::isfinite(xyz[0]) || !std::isfinite(xyz[1]) || !std::isfinite(xyz[2])) {
        return false;
    }
    out[0] = static_cast<float>(xyz[0]);
    out[1] = static_cast<float>(xyz[1]);
    out[2] = static_cast<float>(xyz[2]);
    return true;
}

}  // namespace

std::uintptr_t MemoryProbe::ReadActivePawnAddress() const {
    if (!ready_) return 0;
    if (impl_->config.gworld_address == 0) return 0;
    const CameraChainLayout& chain = impl_->config.camera_chain;

    // 前三跳与 ReadCameraView / ue5_nte_adapter 的 ReadCurrentPlayerLocation
    // 相同：GWorld → GameInstance → LocalPlayers[0] → PlayerController。
    // 偏移优先，读不到回退按属性名反射——与相机链的解析规则保持一致，
    // 保证两个入口在任意 profile 状态下解析到同一个 controller。
    std::uintptr_t world = 0;
    if (!ReadAt(impl_->config.gworld_address, world) || !IsPlausiblePointer(world)) return 0;

    std::uintptr_t game_instance = 0;
    if (!ReadPointerAtOffset(world, chain.world_game_instance, game_instance)) {
        const PropertyValue reflected = ReadProperty(world, "OwningGameInstance");
        if (reflected.kind == PropertyValue::Kind::kObjectPtr && reflected.object_ptr != 0) {
            game_instance = reflected.object_ptr;
        }
    }
    if (game_instance == 0) return 0;

    std::uintptr_t local_player = 0;
    std::uintptr_t players_offset = chain.game_instance_local_players;
    if (players_offset == 0) {
        if (const auto reflected = FindPropertyOffset(game_instance, "LocalPlayers")) {
            players_offset = *reflected;
        }
    }
    if (players_offset != 0 && chain.tarray_offsets_present) {
        const std::uintptr_t array_base = game_instance + players_offset;
        std::uintptr_t players_data = 0;
        std::uint32_t players_count = 0;
        if (ReadAt(array_base + chain.tarray_data, players_data) &&
            IsPlausiblePointer(players_data) &&
            ReadAt(array_base + chain.tarray_num, players_count) &&
            players_count > 0 && players_count <= 16) {
            static_cast<void>(
                ReadPlausiblePointer(players_data, local_player));
        }
    }

    std::uintptr_t controller = 0;
    if (local_player != 0) {
        if (!ReadPointerAtOffset(local_player, chain.local_player_controller, controller)) {
            for (const char* const field : {"PlayerController", "Controller"}) {
                const PropertyValue value = ReadProperty(local_player, field);
                if (value.kind == PropertyValue::Kind::kObjectPtr &&
                    value.object_ptr != 0) {
                    controller = value.object_ptr;
                    break;
                }
            }
        }
    }
    if (controller == 0) {
        // 与 ReadCameraView 第 3 步相同的兼容回退：未知版本在 GameInstance 上
        // 直接找 controller。正常情况不命中，保留只为与相机链行为对齐。
        for (const char* const field : {"PlayerController", "FirstPlayerController",
                                        "GamePlayerController"}) {
            const PropertyValue value = ReadProperty(game_instance, field);
            if (value.kind == PropertyValue::Kind::kObjectPtr &&
                value.object_ptr != 0) {
                controller = value.object_ptr;
                break;
            }
        }
    }
    if (controller == 0) return 0;

    // 最后一跳：AController::Pawn。偏移来自 profile 的 controller.pawn；
    // 缺键或读不到时按属性名反射——AController::Pawn 是 UPROPERTY（引擎
    // 自带 K2_GetPawn 即由它生成），客户端视角 AcknowledgedPawn 在换人
    // 窗口里可能晚于 Pawn 更新，只作兜底。
    std::uintptr_t pawn = 0;
    if (!ReadPointerAtOffset(controller, chain.controller_pawn, pawn)) {
        for (const char* const field : {"Pawn", "AcknowledgedPawn"}) {
            const PropertyValue value = ReadProperty(controller, field);
            if (value.kind == PropertyValue::Kind::kObjectPtr &&
                value.object_ptr != 0) {
                pawn = value.object_ptr;
                break;
            }
        }
    }
    return pawn;
}

bool MemoryProbe::ReadCameraView(CameraView& out, std::string* reason) const {
    out = CameraView{};
    if (reason != nullptr) reason->clear();
    const auto note = [reason](const char* text) {
        if (reason != nullptr) *reason = text;
    };
    if (!ready_) { note("probe not ready"); return false; }
    if (impl_->config.gworld_address == 0) { note("GWorld address not provided"); return false; }

    const CameraChainLayout& chain = impl_->config.camera_chain;
    std::uintptr_t world = 0;
    std::uintptr_t game_instance = 0;
    std::uintptr_t local_player = 0;
    std::uintptr_t controller = 0;
    std::uintptr_t manager = 0;
    const auto fail = [&](std::string_view step) {
        if (reason == nullptr) return;
        *reason = "stage=" + std::string(step);
        *reason += DescribeCameraPointer("GWorld", impl_->config.gworld_address);
        if (world != 0) {
            *reason += DescribeCameraPointer("world.gameInstance", world + chain.world_game_instance);
        }
        if (game_instance != 0) {
            *reason += DescribeCameraPointer("gameInstance.localPlayers",
                game_instance + chain.game_instance_local_players + chain.tarray_data);
        }
        if (local_player != 0) {
            *reason += DescribeCameraPointer("localPlayer.controller",
                local_player + chain.local_player_controller);
        }
        if (controller != 0) {
            *reason += DescribeCameraPointer("controller.playerCameraManager",
                controller + chain.controller_player_camera_manager);
        }
        if (manager != 0) {
            *reason += " povAddress=" + std::to_string(
                manager + chain.camera_cache_private + chain.camera_cache_pov);
        }
    };

    // UWorld 是对象本身，但 config 里给的是「全局变量地址」，需要先把它存的
    // UWorld* 读出来（可能为空——世界还没加载）。
    if (!ReadAt(impl_->config.gworld_address, world) || world == 0 || !IsPlausiblePointer(world)) {
        fail("GWorld");
        return false;
    }

    // 1) UWorld -> UGameInstance。
    //
    // 【为什么优先用偏移】macOS arm64 上 UWorld 的 GameInstance 在 752(0x2F0)，
    // Windows 的 560 在这条架构上不成立；而按属性名反射（OwningGameInstance）
    // 在真机上从未命中，是 ESP 冻结 45 小时的直接原因之一。偏移来自 profile
    // 的 world.gameInstance，是活进程实测值。名字反射保留为回退：profile 缺键
    // 或换了游戏版本时仍有机会走通，也让两种失败原因可区分。
    if (!ReadPointerAtOffset(world, chain.world_game_instance, game_instance)) {
        const PropertyValue reflected = ReadProperty(world, "OwningGameInstance");
        if (reflected.kind == PropertyValue::Kind::kObjectPtr && reflected.object_ptr != 0) {
            game_instance = reflected.object_ptr;
        }
    }
    if (game_instance == 0) {
        fail("world.gameInstance/reflection");
        return false;
    }

    // 2) UGameInstance -> LocalPlayers（TArray）-> 第一个 ULocalPlayer。
    //
    // 【旧实现在这里漏了一整环，这是相机永远失败的真正原因】
    // 旧代码跳过 LocalPlayers，直接在 UGameInstance 上按名字找
    // PlayerController / FirstPlayerController / GamePlayerController。
    // 活进程反射实测表明这三个属性在 UGameInstance 的 UStruct 上都不存在：
    // PlayerController 声明在 ULocalPlayer（偏移 48），OwningGameInstance 在
    // UWorld（752）。所以那一跳在构造上就不可能命中，与平台/名字差异无关。
    std::uintptr_t players_offset = chain.game_instance_local_players;
    if (players_offset == 0) {
        if (const auto reflected = FindPropertyOffset(game_instance, "LocalPlayers")) {
            players_offset = *reflected;
        }
    }
    if (players_offset != 0 && chain.tarray_offsets_present) {
        const std::uintptr_t array_base = game_instance + players_offset;
        std::uintptr_t players_data = 0;
        std::uint32_t players_count = 0;
        if (ReadAt(array_base + chain.tarray_data, players_data) &&
            IsPlausiblePointer(players_data) &&
            ReadAt(array_base + chain.tarray_num, players_count) &&
            players_count > 0 && players_count <= 16) {
            static_cast<void>(
                ReadPlausiblePointer(players_data, local_player));
        }
    }

    // 3) ULocalPlayer -> APlayerController。
    if (local_player != 0) {
        if (!ReadPointerAtOffset(local_player, chain.local_player_controller, controller)) {
            for (const char* const field : {"PlayerController", "Controller"}) {
                const PropertyValue value = ReadProperty(local_player, field);
                if (value.kind == PropertyValue::Kind::kObjectPtr &&
                    value.object_ptr != 0) {
                    controller = value.object_ptr;
                    break;
                }
            }
        }
    }
    if (controller == 0) {
        // 最后的兼容回退：旧行为（在 GameInstance 上找 controller）。
        // 正常情况下不会命中（见上面第 2 步的说明），保留只为未知版本兜底。
        for (const char* const field : {"PlayerController", "FirstPlayerController",
                                        "GamePlayerController"}) {
            const PropertyValue value = ReadProperty(game_instance, field);
            if (value.kind == PropertyValue::Kind::kObjectPtr && value.object_ptr != 0) {
                controller = value.object_ptr;
                break;
            }
        }
    }
    if (controller == 0) {
        fail("localPlayers.controller/reflection");
        return false;
    }

    // 4) APlayerController -> APlayerCameraManager。
    //    偏移优先（profile controller.playerCameraManager，实测 896，声明类
    //    HottaPlayerController）；缺键或读不到时回退按属性名。HTPlayerCameraManager
    //    是游戏自定义别名，PID 89900 实测与标准字段指向同一个 manager。
    if (!ReadPointerAtOffset(controller, chain.controller_player_camera_manager, manager)) {
        for (const char* const field : {"PlayerCameraManager", "HTPlayerCameraManager"}) {
            const PropertyValue value = ReadProperty(controller, field);
            if (value.kind == PropertyValue::Kind::kObjectPtr && value.object_ptr != 0) {
                manager = value.object_ptr;
                break;
            }
        }
    }
    if (manager == 0) {
        fail("controller.playerCameraManager/reflection");
        return false;
    }

    // 5) APlayerCameraManager -> CameraCachePrivate（内嵌 FCameraCacheEntry）-> POV
    //    -> Location / Rotation / FOV。
    //
    //    【偏移优先】profile 给出 manager+cameraCachePrivate(6544) 与
    //    CameraCachePrivate+cameraCachePrivate.pov(16)，再叠加 POV 内
    //    pov.location(0) / pov.rotation(24) / pov.fov(48)。
    //    【反射回退】任一键缺失或偏移读不到时，回到 ReadStructField 的反射下钻。
    //    【关键】POV.Location / Rotation 是 UE5 LWC 的 3×double（elem=24），
    //    必须按 double 读；read_leaf 早期缺 24 字节分支，把 double 当 float 读，
    //    返回 kFloat 而非 kVector3，于是整条相机链在最后一跳被判失败。
    if (chain.camera_cache_offsets_present) {
        const std::uintptr_t pov_base =
            manager + chain.camera_cache_private + chain.camera_cache_pov;
        float location[3]{};
        float rotation[3]{};
        float fov = 0.0f;
        if (ReadLwcVector(pov_base + chain.pov_location, location) &&
            ReadLwcVector(pov_base + chain.pov_rotation, rotation) &&
            ReadAt(pov_base + chain.pov_fov, fov) && std::isfinite(fov)) {
            out.valid = true;
            out.location[0] = location[0];
            out.location[1] = location[1];
            out.location[2] = location[2];
            out.rotation[0] = rotation[0];
            out.rotation[1] = rotation[1];
            out.rotation[2] = rotation[2];
            out.fov_degrees = fov > 0.0f ? fov : 90.0f;
            note("");
            return true;
        }
    }

    for (const char* const cache_name : {"CameraCachePrivate", "CameraCache"}) {
        const PropertyValue location =
            ReadStructField(manager, cache_name, "POV", "Location");
        if (location.kind != PropertyValue::Kind::kVector3) continue;

        const PropertyValue rotation =
            ReadStructField(manager, cache_name, "POV", "Rotation");
        const PropertyValue fov = ReadStructField(manager, cache_name, "POV", "FOV");
        if (rotation.kind != PropertyValue::Kind::kVector3 || !fov.Available()) continue;

        out.valid = true;
        out.location[0] = location.vector[0];
        out.location[1] = location.vector[1];
        out.location[2] = location.vector[2];
        out.rotation[0] = rotation.vector[0];
        out.rotation[1] = rotation.vector[1];
        out.rotation[2] = rotation.vector[2];
        out.fov_degrees = fov.kind == PropertyValue::Kind::kFloat ? fov.float_value
                                                                 : static_cast<float>(fov.double_value);
        // FOV 为 0 时无法投影，按 90 度兜底（UE 的默认相机 FOV 就是 90）。
        if (!(out.fov_degrees > 0.0f) || !std::isfinite(out.fov_degrees)) {
            out.fov_degrees = 90.0f;
        }
        note("");
        return true;
    }

    fail("cameraCache.POV/location.rotation.fov");
    return false;
}

bool MemoryProbe::ReadWorldLocation(std::uintptr_t object, float out[3]) const {
    if (out == nullptr || object == 0) return false;
    if (!ready_) return false;

    // Actor 的世界坐标在 RootComponent->RelativeLocation。这里**不硬编码任何偏移**
    // （偏移随版本变化，profile 里也没有 RootComponent 字段），而是沿 UE 的反射
    // 属性链读两级指针：
    //   object --"RootComponent"--> component --"RelativeLocation"--> FVector
    // 属性名来自引擎的类型定义，是稳定的；偏移由 FField 提供，因此版本无关。
    //
    // 取不到时返回 false，调用方跳过该对象——绝不能画在 (0,0)。
    const auto read_location_property = [&](std::uintptr_t address, std::size_t index) {
        const auto slot = impl_->WorldLocationSlot(address, index);
        return slot ? ReadPropertySlot(address, *slot) : PropertyValue{};
    };
    const PropertyValue root = read_location_property(object, 0);
    if (!root.Available()) {
        // 部分 Actor 用一个独立的 SceneComponent 而不是 RootComponent；
        // 依次尝试常见别名，命中即用。
        for (std::size_t alias = 0; alias < 3; ++alias) {
            const PropertyValue candidate = read_location_property(object, alias);
            if (candidate.Available() &&
                candidate.kind == PropertyValue::Kind::kObjectPtr &&
                candidate.object_ptr != 0) {
                const PropertyValue offset = read_location_property(candidate.object_ptr, 3);
                if (offset.Available() && offset.kind == PropertyValue::Kind::kVector3) {
                    out[0] = offset.vector[0];
                    out[1] = offset.vector[1];
                    out[2] = offset.vector[2];
                    return true;
                }
            }
        }
        return false;
    }
    if (root.kind != PropertyValue::Kind::kObjectPtr || root.object_ptr == 0) return false;

    const PropertyValue location = read_location_property(root.object_ptr, 3);
    if (!location.Available() || location.kind != PropertyValue::Kind::kVector3) {
        // 少数组件把位置存在 ComponentToWorld 的平移列里；未验证前不猜，
        // 直接失败让上层跳过。
        return false;
    }
    out[0] = location.vector[0];
    out[1] = location.vector[1];
    out[2] = location.vector[2];
    return true;
}

namespace {

// ESP 通道心跳的时间基准：mach 绝对秒。
//
// 【必须是 mach，不能用 CLOCK_MONOTONIC —— 实测依据】
// 通道契约把 offHeartbeat 定义为「mach 绝对秒」（anomaly/esp_channel.h；读端
// EspIpc.swift 的 offHeartbeat 注释同口径），而读端拿到的当前时刻来自 Swift
// `ProcessInfo.systemUptime`，那正是 mach 绝对秒。Darwin 的 CLOCK_MONOTONIC
// 把系统休眠也计入，mach_absolute_time() 不计入，两者不是同一个钟：
// 2026-12-02 本机两进程实测固定相差 1.877220 秒（两次取样完全一致），
// 该差值等于本机累计休眠时长，并随每次休眠继续增长。
//
double EspHeartbeatSeconds() noexcept {
    mach_timebase_info_data_t timebase{};
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.denom == 0) return 0.0;
    return static_cast<double>(mach_absolute_time()) *
           static_cast<double>(timebase.numer) / static_cast<double>(timebase.denom) / 1e9;
}

void WriteEspHeartbeat(std::uint8_t* base) noexcept {
    const double heartbeat = EspHeartbeatSeconds();
    std::memcpy(base + esp::kOffHeartbeat, &heartbeat, sizeof(heartbeat));
}

}  // namespace

std::size_t MemoryProbe::PublishEspEntities(
    const std::vector<esp::Entity>& entities, std::uint32_t flags) const {
    if (entities.empty()) return 0;
    std::lock_guard channel_lock(impl_->channel_mutex);

    // 写端是通道的**唯一创建者**（与 esp_writer.cpp 的 CreateChannel 一致）：
    // 读端只以 O_RDONLY 打开并校验 magic，它不会创建通道。早期这里的注释写成
    // 「通道归 AuroraDrive 创建、游戏进程只写」，于是只做 O_RDWR 打开——通道
    // 不存在时永远打不开，浮层永远收不到数据，而且失败是静默的。
    //
    // 每轮都 unlink 重建是为了清掉上次残留（进程被 kill 会留下尺寸/权限异常的
    // 对象）。每帧 unlink 会打断读端的映射，所以只在需要重建时做一次。
    if (impl_->channel_base == nullptr) {
        shm_unlink(esp::kChannelName);
        const int created = shm_open(esp::kChannelName, O_CREAT | O_RDWR, 0600);
        if (created < 0) return 0;
        if (ftruncate(created, static_cast<off_t>(esp::kTotalSize)) != 0) {
            close(created);
            return 0;
        }
        void* mapped = mmap(nullptr, esp::kTotalSize, PROT_READ | PROT_WRITE,
                            MAP_SHARED, created, 0);
        if (mapped == MAP_FAILED) {
            close(created);
            return 0;
        }
        impl_->channel_fd = created;
        impl_->channel_base = mapped;
        std::memset(impl_->channel_base, 0, esp::kTotalSize);

        // 自描述头部：读端靠 magic 判断「这是不是 ESP 通道」，靠 version /
        // headerSize / capacity / stride 判断布局是否与它一致，任一不符就拒绝映射。
        auto* header = static_cast<std::uint8_t*>(impl_->channel_base);
        const auto store_u32 = [header](std::size_t offset, std::uint32_t value) {
            std::memcpy(header + offset, &value, sizeof(value));
        };
        store_u32(esp::kOffMagic, esp::kChannelMagic);
        store_u32(esp::kOffVersion, esp::kChannelVersion);
        store_u32(esp::kOffHeaderSize, esp::kHeaderSize);
        store_u32(esp::kOffCapacity, esp::kMaxEntities);
        store_u32(esp::kOffStride, esp::kEntityStride);
        WriteEspHeartbeat(header);
        try {
            impl_->channel_heartbeat = std::thread([state = impl_.get(), header] {
                (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
                std::unique_lock lock(state->channel_mutex);
                while (!state->channel_wakeup.wait_for(lock, esp::kHeartbeatInterval,
                                                       [state] { return state->channel_stopping; })) {
                    WriteEspHeartbeat(header);
                }
            });
        } catch (const std::system_error&) {
            // 线程资源耗尽时，仍随发布的数据帧刷新心跳。
        }
    }

    auto* base = static_cast<std::uint8_t*>(impl_->channel_base);
    const std::size_t count = std::min<std::size_t>(entities.size(), esp::kMaxEntities);

    // seqlock：写前把 seq 加到**奇数**表示「正在写」，写完再加到**偶数**表示稳定。
    // 读端（EspIpc.swift readFrame）有两道判定：① seq 必须是偶数；
    // ② 读前读后 seq 必须相同。早期这里只 ++seq 一次，seq 在奇偶间交替，
    // 读端约一半的采样会判「写端正在写」而返回 nil——表现为浮层间歇性丢帧。
    // 项目里 esp_writer.cpp 的注释（「严格按这个顺序」）就是这条契约。
    std::uint64_t seq = 0;
    std::memcpy(&seq, base + esp::kOffSeq, sizeof(seq));
    ++seq;
    std::memcpy(base + esp::kOffSeq, &seq, sizeof(seq));

    // 先写实体区，最后写 count 与 seq —— 读端以 seq 变化判定新帧，
    // 若先写 count 再写实体，读端可能读到半新半旧的记录。
    for (std::size_t index = 0; index < count; ++index) {
        const esp::Entity& entity = entities[index];
        std::uint8_t* record = base + esp::kEntitiesOffset + index * esp::kEntityStride;
        std::memcpy(record + esp::kOffEntX, &entity.x, sizeof(float));
        std::memcpy(record + esp::kOffEntY, &entity.y, sizeof(float));
        std::memcpy(record + esp::kOffEntW, &entity.width, sizeof(float));
        std::memcpy(record + esp::kOffEntH, &entity.height, sizeof(float));
        record[esp::kOffEntR] = entity.r;
        record[esp::kOffEntG] = entity.g;
        record[esp::kOffEntB] = entity.b;
        record[esp::kOffEntA] = entity.a;
        record[esp::kOffEntCategory] = static_cast<std::uint8_t>(entity.category);
        std::size_t label_length = 0;
        if (entity.label != nullptr) {
            label_length = std::min<std::size_t>(std::strlen(entity.label), esp::kLabelMaxBytes);
            std::memcpy(record + esp::kOffEntLabel, entity.label, label_length);
        }
        record[esp::kOffEntLabelLen] = static_cast<std::uint8_t>(label_length);
    }

    std::uint32_t count32 = static_cast<std::uint32_t>(count);
    std::memcpy(base + esp::kOffCount, &count32, sizeof(count32));
    std::uint32_t flags32 = flags;
    std::memcpy(base + esp::kOffFlags, &flags32, sizeof(flags32));
    const std::int32_t pid = static_cast<std::int32_t>(getpid());
    std::memcpy(base + esp::kOffWriterPid, &pid, sizeof(pid));

    // 碰撞三态：本写端**没有**可靠的碰撞观测源（要 hook UE 的碰撞事件，而
    // macOS 上 inline hook 被内核禁止）。必须显式写 kUnknown：读端据此回落到
    // 「速度骤降」推断；写 kClear 会让它误报「没撞」，直接污染 RL 的 reward。
    const std::uint32_t collision32 = static_cast<std::uint32_t>(esp::CollisionState::kUnknown);
    std::memcpy(base + esp::kOffCollision, &collision32, sizeof(collision32));

    if (!impl_->channel_heartbeat.joinable()) WriteEspHeartbeat(base);
    // 收尾：seq 再加一 → 偶数，表示本帧已完整可读。顺序不能颠倒。
    ++seq;
    std::memcpy(base + esp::kOffSeq, &seq, sizeof(seq));

    // 不 munmap：通道在进程生命周期内保持映射，每帧只更新实体区与 seq。
    // 反复 mmap/munmap 会让读端看到通道短暂消失。
    return count;
}

// 世界坐标 → 屏幕归一化坐标（左上原点，y 向下）。
//
// 用相机位姿（Location + FRotator）构造视图基向量，再做透视投影。
// 返回 false 表示该点在相机后方或数值不可用——调用方必须丢弃它，
// 绝不能把背面点投影成镜像坐标画到屏幕上。
bool ProjectPointToScreen(const MemoryProbe::CameraView& camera, const float world[3],
                          float out[2], float& out_depth) {
    if (!camera.valid) return false;

    constexpr double kDegToRad = 3.14159265358979323846 / 180.0;
    const double pitch = static_cast<double>(camera.rotation[0]) * kDegToRad;
    const double yaw = static_cast<double>(camera.rotation[1]) * kDegToRad;
    const double roll = static_cast<double>(camera.rotation[2]) * kDegToRad;

    const double sp = std::sin(pitch), cp = std::cos(pitch);
    const double sy = std::sin(yaw), cy = std::cos(yaw);
    const double sr = std::sin(roll), cr = std::cos(roll);

    // UE 的 FRotationMatrix 基向量（前向 +X、右向 +Y、上向 +Z）
    const double forward[3] = {cp * cy, cp * sy, sp};
    const double right[3] = {cy * sp * sr - sy * cr, sy * sp * sr + cy * cr, -cp * sr};
    const double up[3] = {-cy * sp * cr - sy * sr, -sy * sp * cr + cy * sr, cp * cr};

    const double delta[3] = {static_cast<double>(world[0]) - camera.location[0],
                             static_cast<double>(world[1]) - camera.location[1],
                             static_cast<double>(world[2]) - camera.location[2]};

    const double depth = delta[0] * forward[0] + delta[1] * forward[1] + delta[2] * forward[2];
    // 近裁剪：贴到相机近平面的点投影会爆炸，1 个世界单位（1cm）以下直接丢。
    if (!std::isfinite(depth) || depth < 1.0) return false;

    const double lateral = delta[0] * right[0] + delta[1] * right[1] + delta[2] * right[2];
    const double vertical = delta[0] * up[0] + delta[1] * up[1] + delta[2] * up[2];

    const double fov = std::clamp(static_cast<double>(camera.fov_degrees), 1.0, 179.0) * kDegToRad;
    const double focal = 1.0 / std::tan(fov * 0.5);
    if (!std::isfinite(focal) || focal <= 0.0) return false;

    const double ndc_x = (lateral / depth) / focal;
    const double ndc_y = (vertical / depth) / focal;
    const double screen_x = (ndc_x + 1.0) * 0.5;
    const double screen_y = (1.0 - ndc_y) * 0.5;   // y 向下
    if (!std::isfinite(screen_x) || !std::isfinite(screen_y)) return false;

    out[0] = static_cast<float>(screen_x);
    out[1] = static_cast<float>(screen_y);
    out_depth = static_cast<float>(depth);
    return true;
}

// 把一个实体（世界坐标）投影成 2D 包围盒。
// 用中心点 + 头顶（+180cm）两点定位，宽度按高度的 0.45 估（人物轮廓竖长条）。
// 这是「能看出位置和大小」的最小实现，不是精确骨骼包围盒。
bool ProjectEntity(const MemoryProbe::CameraView& camera, const float world[3],
                   esp::Category category, const char* label, esp::Entity& out) {
    const float head[3] = {world[0], world[1], world[2] + 180.0f};  // 世界单位是厘米
    float center[2]{}, top[2]{};
    float center_depth = 0.0f, top_depth = 0.0f;
    if (!ProjectPointToScreen(camera, world, center, center_depth)) return false;
    if (!ProjectPointToScreen(camera, head, top, top_depth)) return false;

    const float height = center[1] - top[1];
    if (!std::isfinite(height) || height <= 0.0f) return false;
    const float width = height * 0.45f;
    const float left = center[0] - width * 0.5f;
    const float top_edge = top[1];

    // 完全在屏幕外的实体不发布（留 0.5 屏余量，避免边缘框被整条砍掉）。
    constexpr float kMargin = 0.5f;
    if (left + width < -kMargin || left > 1.0f + kMargin ||
        top_edge + height < -kMargin || top_edge > 1.0f + kMargin) {
        return false;
    }

    out.x = std::clamp(left, -kMargin, 1.0f + kMargin);
    out.y = std::clamp(top_edge, -kMargin, 1.0f + kMargin);
    out.width = std::clamp(width, 0.0f, 2.0f);
    out.height = std::clamp(height, 0.0f, 2.0f);
    out.category = category;
    out.label = label;
    out.a = 255;
    // 自车红、载具蓝，与 esp_writer 的约定一致。
    if (category == esp::Category::kSelfVehicle) {
        out.r = 255; out.g = 80; out.b = 80;
    } else {
        out.r = 80; out.g = 200; out.b = 255;
    }
    return true;
}

ProbeConfig BuildProbeConfigFromLayout(
    std::uintptr_t gobjects_address,
    std::uintptr_t image_slide,
    const std::vector<std::pair<std::string, std::uintptr_t>>& layout_values) {
    ProbeConfig config;
    config.gobjects_address = gobjects_address;
    config.image_slide = image_slide;

    // 键名与 profile JSON 完全一致（点分命名）。缺失的键保持结构体默认值 0，
    // 由 Initialize 的布局校验判失败 —— 不在这里猜任何偏移。
    const auto find = [&layout_values](std::string_view key) -> std::uintptr_t {
        for (const auto& [name, value] : layout_values) {
            if (name == key) return value;
        }
        return 0;
    };
    // tarray.data 的合法值就是 0，不能用 find()==0 判定「键缺失」，否则会把
    // 一个正确的 profile 误判成缺键。这里单独判存在性。
    const auto has = [&layout_values](std::string_view key) -> bool {
        for (const auto& [name, value] : layout_values) {
            static_cast<void>(value);
            if (name == key) return true;
        }
        return false;
    };

    // 对象数组（FChunkedFixedUObjectArray）
    config.objects.items_offset = find("objects.itemsOffset");
    config.objects.count_offset = find("objects.countOffset");
    config.objects.max_count_offset = find("objects.maxCountOffset");
    config.objects.max_chunks_offset = find("objects.maxChunksOffset");
    config.objects.num_chunks_offset = find("objects.numChunksOffset");
    config.objects.chunk_size = static_cast<std::uint32_t>(find("objects.chunkSize"));
    config.objects.item_stride = static_cast<std::uint32_t>(find("objects.itemStride"));

    // UE 反射（UStruct / FField / FProperty）
    config.reflection.ustruct_super_struct = find("ustruct.superStruct");
    config.reflection.ustruct_property_link = find("ustruct.propertyLink");
    config.reflection.ffield_next = find("ffield.next");
    config.reflection.ffield_class = find("ffield.class");
    config.reflection.ffield_name = find("ffield.name");
    config.reflection.fproperty_offset_internal = find("fproperty.offsetInternal");
    config.reflection.fproperty_array_dim = find("fproperty.arrayDim");
    config.reflection.fproperty_element_size = find("fproperty.elementSize");
    config.reflection.fstruct_property_struct = find("fstructProperty.struct");
    config.reflection.object_class = find("object.class");
    config.reflection.object_name_offset = find("object.nameOffset");

    // FNamePool
    config.names.blocks_offset = find("names.blocksOffset");
    config.names.block_bits = static_cast<std::uint32_t>(find("names.blockBits"));
    config.names.entry_stride = static_cast<std::uint32_t>(find("names.entryStride"));
    config.names.header_length_shift =
        static_cast<std::uint32_t>(find("names.headerLengthShift"));

    // 玩家/相机链（profile layout 段）。缺任何一个键都保持 0，由 ReadCameraView
    // 对那一跳回退到按属性名反射——两条路都失败才报错，不在代码里补默认值。
    config.camera_chain.world_game_instance = find("world.gameInstance");
    config.camera_chain.game_instance_local_players = find("gameInstance.localPlayers");
    config.camera_chain.local_player_controller = find("localPlayer.controller");
    config.camera_chain.tarray_data = find("tarray.data");
    config.camera_chain.tarray_num = find("tarray.num");
    config.camera_chain.tarray_offsets_present = has("tarray.data") && has("tarray.num");

    // 相机段。pov.location 的合法值就是 0（POV 第一个字段），所以全部用 has()
    // 判存在性，不能靠值判空，否则一份正确的 profile 会被判成缺键。
    config.camera_chain.controller_player_camera_manager = find("controller.playerCameraManager");
    config.camera_chain.controller_pawn = find("controller.pawn");
    config.camera_chain.camera_cache_private = find("cameraCachePrivate");
    config.camera_chain.camera_cache_pov = find("cameraCachePrivate.pov");
    config.camera_chain.pov_location = find("pov.location");
    config.camera_chain.pov_rotation = find("pov.rotation");
    config.camera_chain.pov_fov = find("pov.fov");
    config.camera_chain.camera_cache_offsets_present =
        has("cameraCachePrivate") && has("cameraCachePrivate.pov") && has("pov.location") &&
        has("pov.rotation") && has("pov.fov");
    return config;
}

}  // namespace anomaly::macos
