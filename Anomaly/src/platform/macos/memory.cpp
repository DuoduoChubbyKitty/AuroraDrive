#include "memory.hpp"

// 裸名 VirtualAlloc / VirtualFree / VirtualProtect 的声明在 win32_compat.hpp（MISC ATOMICS
// 节），本文件末尾的三个定义必须与那份声明逐字同签名。平台层的 memory.hpp 只带
// ue5mem 命名空间内的 DWORD/PAGE_*/MEM_* 别名，**没有**全局 DWORD/BOOL/SetLastError，
// 所以这条 include 是定义所需的，不是重复包含。
#include "anomaly/win32_compat.hpp"

#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/vm_region.h>
#include <mach/vm_statistics.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/getsect.h>
#include <dlfcn.h>
#include <libkern/OSCacheControl.h>
#include <pthread.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cstring>
#include <limits>
#include <mutex>
#include <optional>
#include <string>
#include <unordered_map>
#include <vector>

namespace ue5mem {
namespace {

// Windows 版用 VirtualQuery 逐段校验，并把「已验证可读/可写」的区域按线程缓存 1 秒：
// 每帧上万次实体读取时，这一层决定了扫描是几十毫秒还是几百毫秒。macOS 上每次
// mach_vm_read_overwrite 本身就能反映真实可读性，但 mach_vm_region 是一次
// 内核往返，同样昂贵，所以保留同样的按线程缓存结构；条目仍带 TTL，过期后重建，
// 最坏情况只是落到 mach_vm_read_overwrite 自己失败返回，结果一致、安全性不变。
//
// 注：Anomaly 的 Core 在 Windows 上手工映射运行、不能带 loader 管理的静态 TLS，
// 因此上游用 ThreadLocalObject 而非 thread_local。macOS 侧由 dyld 正常加载，
// 静态 TLS 可用；这里用 thread_local 是因为本单元被单独编译成一个库，不应为了
// 一个缓存反向依赖 Windows 的 FLS 封装。
struct CachedRange {
    std::uintptr_t base{};
    std::uintptr_t end{};
    bool writable{};
};

constexpr auto kRangeCacheTtl = std::chrono::seconds(1);

struct RangeCacheState {
    std::vector<CachedRange> ranges;
    std::chrono::steady_clock::time_point stamp{};
};

thread_local RangeCacheState t_range_cache;

std::mutex g_allocations_mutex;
std::unordered_map<void*, std::size_t> g_allocations;

void RangeCacheRemember(
    std::vector<CachedRange>& cache, std::uintptr_t base, std::uintptr_t end, bool writable) {
    const auto position = std::lower_bound(
        cache.begin(), cache.end(), base,
        [](const CachedRange& range, std::uintptr_t value) { return range.base < value; });
    if (position != cache.end() && position->base == base) {
        position->writable = position->writable || writable;
        position->end = (std::max)(position->end, end);
        return;
    }
    cache.insert(position, CachedRange{base, end, writable});
}

// Windows 保护位 → mach 保护位。PAGE_GUARD 在 Windows 上是"访问即触发一次性异常"，
// macOS 的等价物是 VM_PROT_NONE（无访问权），因此 guard 直接折成不可访问。
vm_prot_t ToVmProtection(DWORD protection) {
    switch (protection & 0xff) {
    case PAGE_NOACCESS: return VM_PROT_NONE;
    case PAGE_READONLY: return VM_PROT_READ;
    case PAGE_READWRITE: return VM_PROT_READ | VM_PROT_WRITE;
    case PAGE_WRITECOPY: return VM_PROT_READ | VM_PROT_WRITE;
    case PAGE_EXECUTE: return VM_PROT_EXECUTE;
    case PAGE_EXECUTE_READ: return VM_PROT_READ | VM_PROT_EXECUTE;
    case PAGE_EXECUTE_READWRITE: return VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE;
    case PAGE_EXECUTE_WRITECOPY: return VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE;
    default: return VM_PROT_READ | VM_PROT_WRITE;
    }
}

// mach 保护位 → Windows 保护位，供 EnumerateRegions/ProtectMemory 的 previous 输出。
DWORD FromVmProtection(vm_prot_t protection) {
    const bool read = (protection & VM_PROT_READ) != 0;
    const bool write = (protection & VM_PROT_WRITE) != 0;
    const bool execute = (protection & VM_PROT_EXECUTE) != 0;
    if (protection == VM_PROT_NONE) return PAGE_NOACCESS;
    if (read && write && execute) return PAGE_EXECUTE_READWRITE;
    if (read && write) return PAGE_READWRITE;
    if (read && execute) return PAGE_EXECUTE_READ;
    if (execute) return PAGE_EXECUTE;
    if (read) return PAGE_READONLY;
    return PAGE_NOACCESS;
}

// 读一段区域信息；返回的 info 已按 Windows 的 MEMORY_BASIC_INFORMATION 语义翻译。
struct RegionQuery {
    std::uintptr_t base{};
    std::uintptr_t end{};
    vm_prot_t protection{VM_PROT_NONE};
    vm_prot_t max_protection{VM_PROT_NONE};
    vm_behavior_t behavior{VM_BEHAVIOR_DEFAULT};
    bool shared{};
    bool has_info{};
};

RegionQuery QueryRegion(std::uintptr_t address) {
    RegionQuery result;
    if (address == 0) return result;
    mach_vm_address_t cursor = static_cast<mach_vm_address_t>(address);
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info{};
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object_name = MACH_PORT_NULL;
    const kern_return_t status = mach_vm_region(
        mach_task_self(), &cursor, &size, VM_REGION_BASIC_INFO_64,
        reinterpret_cast<vm_region_info_t>(&info), &count, &object_name);
    if (object_name != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object_name);
    if (status != KERN_SUCCESS || size == 0) return result;
    // 查询游标是向下对齐到区域基址的，所以 cursor 就是本次返回区域的起点。
    result.base = static_cast<std::uintptr_t>(cursor);
    result.end = result.base + static_cast<std::uintptr_t>(size);
    if (result.end < result.base) return result;
    result.protection = static_cast<vm_prot_t>(info.protection);
    result.max_protection = static_cast<vm_prot_t>(info.max_protection);
    result.behavior = static_cast<vm_behavior_t>(info.behavior);
    result.shared = info.shared != 0;
    result.has_info = true;
    return result;
}

// Windows 的 State/Type 二维在 mach 里没有一一对应。这里按行为与共享属性给出最接近
// 的分类：`__TEXT`/`__DATA` 映射段属于映射，匿名分配属于私有。宁可明确近似，
// 也不虚构一个"镜像/私有"的精度——诊断输出只用于人读，不参与控制流。
DWORD StateOf(const RegionQuery& region) {
    if (!region.has_info) return MEM_FREE;
    // mach 用 VM_PROT_NONE 表示已保留但不可访问；Windows 把这种区域算作 COMMIT
    // 加 PAGE_NOACCESS，保持一致以免把"已提交但被 guard"误报成 free。
    return MEM_COMMIT;
}

DWORD TypeOf(const RegionQuery& region) {
    if (!region.has_info) return 0;
    // 命名内存对象（shared 且非零 object）视为 mapped，其余视为 private。
    return region.shared ? MEM_MAPPED : MEM_PRIVATE;
}

bool HasRange(std::uintptr_t address, std::size_t size, bool write) {
    if (address == 0 || size == 0 || address > std::numeric_limits<std::uintptr_t>::max() - size) {
        return false;
    }
    const auto end = address + size;
    auto& state = t_range_cache;
    auto& cache = state.ranges;
    const auto now = std::chrono::steady_clock::now();
    if (state.stamp.time_since_epoch().count() == 0 || now - state.stamp > kRangeCacheTtl) {
        cache.clear();
        state.stamp = now;
    }
    const auto covering = std::upper_bound(
        cache.begin(), cache.end(), address,
        [](std::uintptr_t value, const CachedRange& range) { return value < range.base; });
    if (covering != cache.begin()) {
        const auto& range = *(covering - 1);
        if (address >= range.base && end <= range.end && (!write || range.writable)) {
            return true;
        }
    }
    auto cursor = address;
    while (cursor < end) {
        const auto region = QueryRegion(cursor);
        if (!region.has_info || region.base > cursor) return false;
        const bool readable = (region.protection & VM_PROT_READ) != 0;
        const bool writable = (region.protection & VM_PROT_WRITE) != 0;
        if (!readable || (write && !writable)) return false;
        if (region.end <= cursor) return false;
        RangeCacheRemember(cache, region.base, region.end, writable);
        cursor = (std::min)(region.end, end);
    }
    return true;
}

// 读自身地址空间。mach_vm_read_overwrite 直接拷进目标缓冲区，不分配中间 VM 对象，
// 也不像 mach_vm_read 那样需要调用方 vm_deallocate。
bool ReadSelf(std::uintptr_t address, void* destination, std::size_t size) {
    if (address == 0 || destination == nullptr || size == 0) return false;
    mach_vm_size_t copied = 0;
    const kern_return_t status = mach_vm_read_overwrite(
        mach_task_self(), static_cast<mach_vm_address_t>(address),
        static_cast<mach_vm_size_t>(size),
        reinterpret_cast<mach_vm_address_t>(destination), &copied);
    return status == KERN_SUCCESS && copied == static_cast<mach_vm_size_t>(size);
}

template <typename T>
bool ReadLocal(std::uintptr_t address, T& output) {
    return ReadSelf(address, &output, sizeof(output));
}

std::wstring BaseName(const std::wstring& path) {
    const auto slash = path.find_last_of(L"\\/");
    return slash == std::wstring::npos ? path : path.substr(slash + 1);
}

bool EqualInsensitive(std::wstring_view left, std::wstring_view right) {
    if (left.size() != right.size()) return false;
    for (std::size_t index = 0; index < left.size(); ++index) {
        const wchar_t a = left[index];
        const wchar_t b = right[index];
        const wchar_t lower_a = (a >= L'A' && a <= L'Z') ? static_cast<wchar_t>(a - L'A' + L'a') : a;
        const wchar_t lower_b = (b >= L'A' && b <= L'Z') ? static_cast<wchar_t>(b - L'A' + L'b') : b;
        if (lower_a != lower_b) return false;
    }
    return true;
}

// Mach-O 段与节。上游 Profile 用 ".text" 这类 PE 风格段名寻址，所以这里要把 Mach-O
// 的 (segment, section) 组合映射成同一个字符串：__TEXT,__text → ".text"，
// __TEXT,__cstring → ".cstring"。若只按 segment 匹配，__TEXT 会把可执行段和数据段
// 混在一起，扫描结果会包含大量误命中。
struct SectionLayout {
    std::string name;
    std::uintptr_t address{};
    std::size_t size{};
    DWORD flags{};
};

std::string SectionKey(std::string_view segment, std::string_view section) {
    if (section.empty()) return std::string(segment);
    if (section == "__text") return ".text";
    if (section == "__data") return ".data";
    if (section == "__bss") return ".bss";
    if (section == "__cstring") return ".cstring";
    if (section == "__const") return ".rodata";
    if (section == "__DATA_CONST") return ".data";
    // 其余保持 "段.节" 的可辨认形式，避免不同 section 撞名。
    return std::string(segment) + "." + std::string(section);
}

// 从已加载镜像的 load command 直接读段表。用内存里的 header 而不是文件，是因为
// 运行期可能已被 patch，且能直接拿到 vmaddr 换算后的真实地址。
std::vector<SectionLayout> ReadImageSections(std::uintptr_t base) {
    std::vector<SectionLayout> sections;
    mach_header_64 header{};
    // 不限定 cputype：arm64 与 x86_64（Rosetta/Intel）的 64 位 Mach-O 头都是 MH_MAGIC_64。
    if (!ReadLocal(base, header) || header.magic != MH_MAGIC_64 || header.sizeofcmds == 0) {
        return sections;
    }
    const auto commands_end = static_cast<std::size_t>(header.sizeofcmds);
    if (commands_end > 64 * 1024) return sections;

    std::vector<std::uint8_t> commands(commands_end);
    if (!ReadSelf(base + sizeof(mach_header_64), commands.data(), commands.size())) {
        return sections;
    }

    std::optional<std::uint64_t> image_vmaddr;
    std::size_t header_cursor{};
    for (std::uint32_t index = 0; index < header.ncmds &&
         header_cursor + sizeof(load_command) <= commands.size(); ++index) {
        load_command command{};
        std::memcpy(&command, commands.data() + header_cursor, sizeof(command));
        if (command.cmdsize < sizeof(load_command) || header_cursor + command.cmdsize > commands.size()) return {};
        if (command.cmd == LC_SEGMENT_64) {
            if (command.cmdsize < sizeof(segment_command_64)) return {};
            segment_command_64 segment{};
            std::memcpy(&segment, commands.data() + header_cursor, sizeof(segment));
            if (segment.fileoff == 0 && segment.filesize >= sizeof(mach_header_64)) {
                image_vmaddr = segment.vmaddr;
                break;
            }
        }
        header_cursor += command.cmdsize;
    }
    if (!image_vmaddr) return {};

    std::uintptr_t cursor = 0;
    for (std::uint32_t index = 0; index < header.ncmds && cursor + sizeof(load_command) <= commands.size();
         ++index) {
        load_command command{};
        std::memcpy(&command, commands.data() + cursor, sizeof(command));
        if (command.cmdsize < sizeof(load_command) || cursor + command.cmdsize > commands.size()) break;

        if (command.cmd == LC_SEGMENT_64) {
            if (command.cmdsize < sizeof(segment_command_64)) return {};
            segment_command_64 segment{};
            std::memcpy(&segment, commands.data() + cursor, sizeof(segment));
            // __TEXT 的 vmaddr 是镜像的首个映射地址，slide 用它换算。
            if (segment.nsects > 0) {
                const auto sections_offset = sizeof(segment_command_64);
                if (sections_offset + static_cast<std::size_t>(segment.nsects) * sizeof(section_64) <=
                    command.cmdsize) {
                    for (std::uint32_t section_index = 0; section_index < segment.nsects;
                         ++section_index) {
                        section_64 section{};
                        std::memcpy(&section,
                                    commands.data() + cursor + sections_offset +
                                        section_index * sizeof(section_64),
                                    sizeof(section));
                        if (section.size == 0) continue;
                        std::array<char, 17> name{};
                        std::memcpy(name.data(), section.sectname, 16);
                        std::array<char, 17> segment_name{};
                        std::memcpy(segment_name.data(), section.segname, 16);
                        SectionLayout layout;
                        layout.name = SectionKey(segment_name.data(), name.data());
                        // section.addr 是未加 slide 的 vmaddr；用 base + (addr - image_base)
                        // 换算成运行期地址，避免依赖镜像是否 PIE。
                        if (section.addr < *image_vmaddr ||
                            section.addr - *image_vmaddr > std::numeric_limits<std::uintptr_t>::max() - base)
                            return {};
                        layout.address = base + static_cast<std::uintptr_t>(section.addr - *image_vmaddr);
                        layout.size = static_cast<std::size_t>(section.size);
                        layout.flags = static_cast<DWORD>(section.flags);
                        sections.push_back(std::move(layout));
                    }
                }
            }
        }
        cursor += command.cmdsize;
    }
    return sections;
}

std::size_t ImageSize(std::uintptr_t base) {
    mach_header_64 header{};
    if (!ReadLocal(base, header) || header.magic != MH_MAGIC_64 || header.sizeofcmds == 0) {
        return 0;
    }
    const auto commands_end = static_cast<std::size_t>(header.sizeofcmds);
    if (commands_end > 64 * 1024) return 0;
    std::vector<std::uint8_t> commands(commands_end);
    if (!ReadSelf(base + sizeof(mach_header_64), commands.data(), commands.size())) return 0;

    // SizeOfImage 的等价物是各段 vmaddr 跨度：段首是相对镜像起点的 vmaddr，
    // 段末是 vmaddr + vmsize，取所有段的最大结束偏移。
    std::optional<std::uint64_t> image_vmaddr;
    std::uint64_t highest_end = 0;
    std::uintptr_t cursor = 0;
    for (std::uint32_t index = 0; index < header.ncmds && cursor + sizeof(load_command) <= commands.size();
         ++index) {
        load_command command{};
        std::memcpy(&command, commands.data() + cursor, sizeof(command));
        if (command.cmdsize < sizeof(load_command) || cursor + command.cmdsize > commands.size()) break;
        if (command.cmd == LC_SEGMENT_64) {
            if (command.cmdsize < sizeof(segment_command_64)) return 0;
            segment_command_64 segment{};
            std::memcpy(&segment, commands.data() + cursor, sizeof(segment));
            if (segment.fileoff == 0 && segment.filesize >= sizeof(mach_header_64))
                image_vmaddr = segment.vmaddr;
            if (segment.vmsize != 0) {
                if (segment.vmsize > std::numeric_limits<std::uint64_t>::max() - segment.vmaddr) return 0;
                highest_end = (std::max)(highest_end, segment.vmaddr + segment.vmsize);
            }
        }
        cursor += command.cmdsize;
    }
    if (!image_vmaddr || highest_end <= *image_vmaddr) return 0;
    static_cast<void>(base);
    return static_cast<std::size_t>(highest_end - *image_vmaddr);
}

}  // namespace

std::wstring ToWidePath(std::string_view utf8) {
    // macOS 的 wchar_t 是 4 字节，正好容纳一个 Unicode 码点。按 UTF-8 正确解码，
    // 而不是做 Windows 版那种 &0x7f 的 ASCII 截断，否则中文路径会变成乱码。
    std::wstring wide;
    wide.reserve(utf8.size());
    if (utf8.empty()) return wide;
    const char* cursor = utf8.data();
    const char* const end = cursor + utf8.size();
    while (cursor < end) {
        char32_t codepoint{};
        if (!anomaly::win32_compat::DecodeUtf8CodePoint(cursor, end, codepoint)) return {};
        wide.push_back(static_cast<wchar_t>(codepoint));
    }
    return wide;
}

std::string ToNarrowPath(std::wstring_view wide) {
    std::string utf8;
    utf8.reserve(wide.size());
    for (const wchar_t character : wide) {
        const auto codepoint = static_cast<char32_t>(character);
        if (codepoint > 0x10FFFFU || (codepoint >= 0xD800U && codepoint <= 0xDFFFU)) return {};
        char encoded[4];
        const auto count = anomaly::win32_compat::EncodeUtf8CodePoint(codepoint, encoded);
        utf8.append(encoded, count);
    }
    return utf8;
}

std::vector<ModuleInfo> EnumerateModules() {
    // dyld 的镜像表就是本进程的模块列表。_dyld_get_image_header 给出 header 地址，
    // 也就是 Windows 里 lpBaseOfDll 的等价物。
    const std::uint32_t count = _dyld_image_count();
    std::vector<ModuleInfo> modules;
    modules.reserve(count);
    for (std::uint32_t index = 0; index < count; ++index) {
        const auto* header = _dyld_get_image_header(index);
        if (header == nullptr) continue;
        const char* name = _dyld_get_image_name(index);
        ModuleInfo module;
        module.base = reinterpret_cast<std::uintptr_t>(header);
        module.path = ToWidePath(name != nullptr ? name : "");
        module.name = BaseName(module.path);
        module.size = ImageSize(module.base);
        modules.push_back(std::move(module));
    }
    std::sort(modules.begin(), modules.end(), [](const auto& left, const auto& right) {
        return left.base < right.base;
    });
    return modules;
}

std::optional<ModuleInfo> FindModule(std::wstring_view name) {
    const auto modules = EnumerateModules();
    if (name.empty()) {
        // Windows 的空名表示主模块。macOS 的镜像 0 是可执行文件本身，与
        // GetModuleHandleW(nullptr) 语义一致。
        if (modules.empty()) return std::nullopt;
        const auto* main_header = _dyld_get_image_header(0);
        const auto main_base = reinterpret_cast<std::uintptr_t>(main_header);
        const auto main_module = std::find_if(modules.begin(), modules.end(), [&](const auto& module) {
            return module.base == main_base;
        });
        return main_module == modules.end() ? std::nullopt : std::optional<ModuleInfo>(*main_module);
    }
    for (const auto& module : modules) {
        if (EqualInsensitive(module.name, name) || EqualInsensitive(module.path, name)) {
            return module;
        }
    }
    return std::nullopt;
}

std::vector<SectionInfo> EnumerateSections(const ModuleInfo& module) {
    const auto layout = ReadImageSections(module.base);
    const auto image_size = module.size != 0 ? module.size : ImageSize(module.base);
    std::vector<SectionInfo> sections;
    sections.reserve(layout.size());
    for (const auto& section : layout) {
        if (section.address < module.base) continue;
        const auto offset = section.address - module.base;
        if (image_size != 0 && offset >= image_size) continue;
        const auto size = image_size != 0
            ? (std::min)(section.size, image_size - offset)
            : section.size;
        sections.push_back({section.name, section.address, size, section.flags});
    }
    return sections;
}

std::vector<RegionInfo> EnumerateRegions(const ModuleInfo& module) {
    std::vector<RegionInfo> regions;
    if (module.base == 0 || module.size == 0 ||
        module.size > std::numeric_limits<std::uintptr_t>::max() - module.base) return regions;
    const auto end = module.base + module.size;
    auto cursor = module.base;
    while (cursor < end) {
        const auto region = QueryRegion(cursor);
        if (!region.has_info || region.base >= end) break;
        const auto clipped_base = (std::max)(region.base, cursor);
        const auto clipped_end = (std::min)(region.end, end);
        regions.push_back({
            clipped_base,
            clipped_end - clipped_base,
            StateOf(region),
            FromVmProtection(region.protection),
            TypeOf(region)});
        if (region.end <= cursor) break;
        cursor = region.end;
    }
    return regions;
}

std::vector<std::uintptr_t> ScanSection(
    const ModuleInfo& module,
    std::string_view section_name,
    const Pattern& pattern,
    std::size_t limit) {
    const auto sections = EnumerateSections(module);
    const auto found = std::find_if(sections.begin(), sections.end(), [&](const auto& section) {
        return section.name == section_name;
    });
    if (found == sections.end() || found->virtual_size == 0) {
        return {};
    }
    return ScanSection(*found, pattern, limit);
}

std::vector<std::uintptr_t> ScanSection(
    const SectionInfo& section,
    const Pattern& pattern,
    std::size_t limit) {
    if (section.virtual_size == 0 || !HasRange(section.base, section.virtual_size, false)) return {};
    // 保护位缓存可能已过期；扫描内核读取的副本，避免直接访问失效映射。
    std::vector<std::uint8_t> snapshot(section.virtual_size);
    if (!ReadSelf(section.base, snapshot.data(), snapshot.size())) return {};
    const auto offsets = pattern.FindAll(snapshot, limit);
    std::vector<std::uintptr_t> addresses;
    addresses.reserve(offsets.size());
    for (const auto offset : offsets) {
        addresses.push_back(section.base + offset);
    }
    return addresses;
}

std::vector<std::vector<std::uintptr_t>> ScanSectionBatch(
    const SectionInfo& section,
    std::span<const Pattern> patterns,
    std::size_t limit) {
    std::vector<std::vector<std::uintptr_t>> addresses(patterns.size());
    if (section.virtual_size == 0 || !HasRange(section.base, section.virtual_size, false)) return addresses;
    std::vector<std::uint8_t> snapshot(section.virtual_size);
    if (!ReadSelf(section.base, snapshot.data(), snapshot.size())) return addresses;
    const auto offsets = Pattern::FindAllBatch(snapshot, patterns, limit);
    for (std::size_t index = 0; index < offsets.size(); ++index) {
        addresses[index].reserve(offsets[index].size());
        for (const auto offset : offsets[index]) addresses[index].push_back(section.base + offset);
    }
    return addresses;
}

std::optional<std::uintptr_t> ResolveRipRelative(
    std::uintptr_t instruction,
    std::size_t displacement_offset,
    std::size_t instruction_size,
    std::ptrdiff_t addend) {
    std::int32_t displacement{};
    if (!ReadLocal(instruction + displacement_offset, displacement)) {
        return std::nullopt;
    }
    // ARM64 上没有 RIP 相对寻址；且 ARM64 指令定长 4 字节，不存在 E8 rel32。
    // 该函数只在 x86_64（Rosetta/Intel）切片上有意义，签名保持不变以免调用点分平台。
    return instruction + instruction_size + displacement + addend;
}

std::optional<std::vector<std::uint8_t>> ReadMemory(std::uintptr_t address, std::size_t size) {
    if (size == 0 || size > 4096) return std::nullopt;
    std::vector<std::uint8_t> bytes(size);
    if (!ReadMemoryInto(address, bytes.data(), size)) return std::nullopt;
    return bytes;
}

bool ReadMemoryInto(std::uintptr_t address, void* destination, std::size_t size) {
    if (destination == nullptr || !HasRange(address, size, false)) return false;
    return ReadSelf(address, destination, size);
}

bool WriteMemory(std::uintptr_t address, const void* source, std::size_t size) {
    if (source == nullptr || !HasRange(address, size, true)) return false;
    // mach_vm_write 要求目标在 max_protection 内含 VM_PROT_WRITE 且当前已可写。
    // 先读回当前保护位，显式放开写权限再写，写完立即恢复——与 Windows 版
    // WriteProcessMemory 的"目标必须已可写"语义一致，但不受 W^X 限制打断。
    const auto region = QueryRegion(address);
    if (!region.has_info) return false;
    vm_prot_t current = region.protection;
    const bool needs_protect = (current & VM_PROT_WRITE) == 0;
    if (needs_protect) {
        if (mach_vm_protect(mach_task_self(), static_cast<mach_vm_address_t>(address),
                            static_cast<mach_vm_size_t>(size), FALSE,
                            current | VM_PROT_WRITE) != KERN_SUCCESS) {
            return false;
        }
    }
    const kern_return_t status = mach_vm_write(
        mach_task_self(), static_cast<mach_vm_address_t>(address),
        reinterpret_cast<vm_offset_t>(source), static_cast<mach_msg_type_number_t>(size));
    if (needs_protect) {
        static_cast<void>(mach_vm_protect(
            mach_task_self(), static_cast<mach_vm_address_t>(address),
            static_cast<mach_vm_size_t>(size), FALSE, current));
    }
    if (status != KERN_SUCCESS) return false;
    // 改了代码段就要失效指令缓存；对数据段调用无副作用，与 Windows 版
    // 无条件 FlushInstructionCache 的取舍相同。
    sys_icache_invalidate(reinterpret_cast<void*>(address), size);
    return true;
}

namespace {

// 对 max_protection 不含 VM_PROT_WRITE 的页（典型是 __TEXT），mach_vm_protect 无法
// 加写权限——Apple Silicon 上实测返回 KERN_PROTECTION_FAILURE。这是 W^X 的硬边界，
// 也是 Windows 版没有的问题：Windows 的 VirtualProtect 可以临时把代码页改成
// PAGE_EXECUTE_READWRITE。macOS 上给代码打补丁的标准做法是：
//   1) 分配一块临时匿名内存，拷入要改的整页；
//   2) 在临时页上写入补丁；
//   3) mach_vm_remap(VM_FLAGS_FIXED|OVERWRITE) 把临时页覆盖回原地址。
// 覆盖后原页的 maxprot 会继承临时页（含 EXECUTE），代码继续可执行。
bool PatchByRemap(std::uintptr_t address, const void* source, std::size_t size) {
    const auto page = static_cast<std::size_t>(getpagesize());
    const auto start = address & ~static_cast<std::uintptr_t>(page - 1);
    const auto span = ((address + size) - start + page - 1) / page * page;
    mach_vm_address_t temporary = 0;
    if (mach_vm_allocate(mach_task_self(), &temporary, static_cast<mach_vm_size_t>(span),
                         VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
        return false;
    }
    // 原页内容必须完整保留，否则覆盖后同页其它函数会变成废码。
    std::memcpy(reinterpret_cast<void*>(temporary), reinterpret_cast<const void*>(start), span);
    std::memcpy(reinterpret_cast<void*>(temporary + (address - start)), source, size);
    // remap 后原地址的权限来自临时页的 maxprot，所以这里把临时页设为可执行。
    // 不能先用 set_maximum(TRUE) 去"扩大"maxprot：匿名页的 maxprot 已固定，
    // 该调用在 Apple Silicon 上返回 KERN_PROTECTION_FAILURE；直接 protect 即可，
    // remap 后 dst 的 maxprot 会是 RWX（实测 cur=5 max=7）。
    const bool prepared =
        mach_vm_protect(mach_task_self(), temporary, static_cast<mach_vm_size_t>(span), FALSE,
                        VM_PROT_READ | VM_PROT_EXECUTE) == KERN_SUCCESS;
    if (!prepared) {
        static_cast<void>(mach_vm_deallocate(mach_task_self(), temporary,
                                             static_cast<mach_vm_size_t>(span)));
        return false;
    }
    mach_vm_address_t destination = start;
    vm_prot_t current{};
    vm_prot_t maximum{};
    const kern_return_t status = mach_vm_remap(
        mach_task_self(), &destination, static_cast<mach_vm_size_t>(span), 0,
        VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(), temporary, FALSE,
        &current, &maximum, VM_INHERIT_NONE);
    static_cast<void>(mach_vm_deallocate(mach_task_self(), temporary,
                                         static_cast<mach_vm_size_t>(span)));
    if (status != KERN_SUCCESS) return false;
    sys_icache_invalidate(reinterpret_cast<void*>(address), size);
    return true;
}

}  // namespace

bool PatchMemory(std::uintptr_t address, const void* source, std::size_t size) {
    if (source == nullptr || !HasRange(address, size, false)) return false;
    // 第一选择：目标区域本来就可写（堆、数据段），直接按区域逐段临时改权限后写回。
    // 这是最快路径，也是 Windows 版 VirtualProtect + WriteProcessMemory 的直译。
    struct ProtectedSpan {
        std::uintptr_t address{};
        std::size_t size{};
        vm_prot_t previous{VM_PROT_NONE};
    };
    std::vector<ProtectedSpan> spans;
    const auto end = address + size;
    auto cursor = address;
    bool writable_max = true;
    while (cursor < end) {
        const auto region = QueryRegion(cursor);
        if (!region.has_info) break;
        const auto span_end = (std::min)(region.end, end);
        if (span_end <= cursor) break;
        if ((region.max_protection & VM_PROT_WRITE) == 0) {
            writable_max = false;
            break;
        }
        ProtectedSpan span{cursor, static_cast<std::size_t>(span_end - cursor), region.protection};
        if (mach_vm_protect(mach_task_self(), static_cast<mach_vm_address_t>(span.address),
                            static_cast<mach_vm_size_t>(span.size), FALSE,
                            region.protection | VM_PROT_WRITE | VM_PROT_READ) != KERN_SUCCESS) {
            break;
        }
        spans.push_back(span);
        cursor = span_end;
    }
    const auto restore = [&spans]() {
        for (auto iterator = spans.rbegin(); iterator != spans.rend(); ++iterator) {
            static_cast<void>(mach_vm_protect(
                mach_task_self(), static_cast<mach_vm_address_t>(iterator->address),
                static_cast<mach_vm_size_t>(iterator->size), FALSE, iterator->previous));
        }
    };
    if (!writable_max) {
        restore();
        // 代码段（__TEXT）不可写是常态，走 remap 路线而不是判失败。
        return PatchByRemap(address, source, size);
    }
    if (cursor != end) {
        restore();
        return false;
    }
    const kern_return_t status = mach_vm_write(
        mach_task_self(), static_cast<mach_vm_address_t>(address),
        reinterpret_cast<vm_offset_t>(source), static_cast<mach_msg_type_number_t>(size));
    restore();
    if (status != KERN_SUCCESS) return false;
    sys_icache_invalidate(reinterpret_cast<void*>(address), size);
    return true;
}

bool ProtectMemory(std::uintptr_t address, std::size_t size, DWORD protection, DWORD& previous) {
    if (address == 0 || size == 0) return false;
    const auto region = QueryRegion(address);
    if (!region.has_info) return false;
    previous = FromVmProtection(region.protection);
    return mach_vm_protect(
               mach_task_self(), static_cast<mach_vm_address_t>(address),
               static_cast<mach_vm_size_t>(size), FALSE, ToVmProtection(protection)) == KERN_SUCCESS;
}

void* AllocateMemory(std::size_t size, DWORD protection) {
    if (size == 0) return nullptr;
    // 页对齐：mach_vm_allocate 要求尺寸按页对齐，Windows 的 VirtualAlloc 会自动向上取整。
    const auto page = static_cast<std::size_t>(getpagesize());
    if (size > std::numeric_limits<std::size_t>::max() - (page - 1)) return nullptr;
    const auto aligned = (size + page - 1) / page * page;
    mach_vm_address_t region = 0;
    if (mach_vm_allocate(mach_task_self(), &region, static_cast<mach_vm_size_t>(aligned),
                         VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
        return nullptr;
    }
    // 分配出来默认是可读写的；若请求了更严的保护（例如只读或可执行）只收紧不放开。
    const auto target = ToVmProtection(protection);
    if (target != (VM_PROT_READ | VM_PROT_WRITE)) {
        if (mach_vm_protect(mach_task_self(), region, static_cast<mach_vm_size_t>(aligned),
                            FALSE, target) != KERN_SUCCESS) {
            static_cast<void>(mach_vm_deallocate(mach_task_self(), region,
                                                 static_cast<mach_vm_size_t>(aligned)));
            return nullptr;
        }
    }
    void* const address = reinterpret_cast<void*>(region);
    try {
        const std::lock_guard lock(g_allocations_mutex);
        g_allocations.emplace(address, aligned);
    } catch (...) {
        static_cast<void>(mach_vm_deallocate(mach_task_self(), region,
                                             static_cast<mach_vm_size_t>(aligned)));
        return nullptr;
    }
    return address;
}

bool FreeMemory(void* address) {
    if (address == nullptr) return false;
    // VM region 会随保护位拆分或合并，释放范围必须来自原始分配记录。
    const std::lock_guard lock(g_allocations_mutex);
    const auto found = g_allocations.find(address);
    if (found == g_allocations.end()) return false;
    if (mach_vm_deallocate(mach_task_self(), reinterpret_cast<mach_vm_address_t>(address),
            static_cast<mach_vm_size_t>(found->second)) != KERN_SUCCESS) return false;
    g_allocations.erase(found);
    return true;
}

std::optional<std::uintptr_t> ResolvePointerChain(
    std::uintptr_t base,
    const std::ptrdiff_t* offsets,
    std::size_t count) {
    if (base == 0 || (count != 0 && offsets == nullptr) || count > 64) return std::nullopt;
    auto current = base;
    for (std::size_t index = 0; index < count; ++index) {
        std::uintptr_t next{};
        if (!ReadMemoryInto(current, &next, sizeof(next)) || next == 0) return std::nullopt;
        const auto offset = offsets[index];
        if (offset >= 0) {
            const auto magnitude = static_cast<std::uintptr_t>(offset);
            if (next > std::numeric_limits<std::uintptr_t>::max() - magnitude) return std::nullopt;
            current = next + magnitude;
        } else {
            const auto magnitude = std::uintptr_t{0} - static_cast<std::uintptr_t>(offset);
            if (next < magnitude) return std::nullopt;
            current = next - magnitude;
        }
    }
    return current;
}

std::string ProtectionName(DWORD protection) {
    if (protection == 0) return "none";
    const DWORD base = protection & 0xff;
    std::string result;
    switch (base) {
    case PAGE_NOACCESS: result = "noaccess"; break;
    case PAGE_READONLY: result = "r"; break;
    case PAGE_READWRITE: result = "rw"; break;
    case PAGE_WRITECOPY: result = "wc"; break;
    case PAGE_EXECUTE: result = "x"; break;
    case PAGE_EXECUTE_READ: result = "rx"; break;
    case PAGE_EXECUTE_READWRITE: result = "rwx"; break;
    case PAGE_EXECUTE_WRITECOPY: result = "xwc"; break;
    default: result = "unknown"; break;
    }
    if ((protection & PAGE_GUARD) != 0) result += "|guard";
    if ((protection & PAGE_NOCACHE) != 0) result += "|nocache";
    if ((protection & PAGE_WRITECOMBINE) != 0) result += "|writecombine";
    return result;
}

std::string StateName(DWORD state) {
    switch (state) {
    case MEM_COMMIT: return "commit";
    case MEM_RESERVE: return "reserve";
    case MEM_FREE: return "free";
    default: return "unknown";
    }
}

std::string TypeName(DWORD type) {
    switch (type) {
    case MEM_IMAGE: return "image";
    case MEM_MAPPED: return "mapped";
    case MEM_PRIVATE: return "private";
    default: return "unknown";
    }
}

}  // namespace ue5mem

// Windows 裸名 Virtual* 的实现：声明在 include/anomaly/win32_compat.hpp（MISC ATOMICS），
// 这里只做转调。必须写在 namespace ue5mem **之外**——头里的声明是全局作用域的
// （与 ReadFile / CreateFileW 同一层），放进命名空间会变成另一个从未被声明的函数。
//
// 为什么定义在 .cpp 而不是头里 inline：include/memory.hpp 已经反过来包含 win32_compat.hpp
// （:11），若在头里写 inline 定义，就需要 ue5mem::AllocateMemory 在本头被包含时已可见，
// 那是一个环。头里只放声明、实现在平台层，正好也是本仓库既有的分界。

void* VirtualAlloc(void* address, std::size_t size, DWORD allocation_type,
    DWORD protection) noexcept {
    // 与 VirtualAllocEx 同一判据（module.cpp:125）：MEM_COMMIT|MEM_RESERVE 是常规用法，
    // 单独 MEM_RESERVE 或 MEM_COMMIT 在 mach 里没有对应状态（保留即已映射），
    // 明确拒绝而不是猜一个近似语义。
    if (allocation_type != (MEM_COMMIT | MEM_RESERVE)) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return nullptr;
    }
    // address 是建议地址。mach_vm_allocate(VM_FLAGS_FIXED) 在被占用时会失败、并且可能
    // 破坏已有映射，风险高于收益，所以忽略建议地址、由内核选址。
    static_cast<void>(address);
    void* region = ue5mem::AllocateMemory(size, protection);
    if (region == nullptr) SetLastError(ERROR_NOT_ENOUGH_MEMORY);
    return region;
}

BOOL VirtualFree(void* address, std::size_t size, DWORD free_type) noexcept {
    // 只支持 MEM_RELEASE：MEM_DECOMMIT 在 mach 里没有"保留但不提交"的等价状态。
    // MEM_RELEASE 时 Windows 要求 size 为 0 但会忽略该值，这里同样不校验它，
    // 与 ue5mem::FreeMemory"整段释放"的既有语义保持一致。
    static_cast<void>(size);
    if (free_type != MEM_RELEASE) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    if (!ue5mem::FreeMemory(address)) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    return TRUE;
}

BOOL VirtualProtect(void* address, std::size_t size, DWORD new_protection,
    DWORD* old_protection) noexcept {
    // previous 由 ProtectMemory 按区域现状填；即使调用方不关心旧值也要传一个实参出去，
    // 因为该函数的 out 参数不是可选的。
    DWORD previous{};
    if (!ue5mem::ProtectMemory(reinterpret_cast<std::uintptr_t>(address), size, new_protection,
                               previous)) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    // Windows 的 lpflOldProtect 是必填，但调用点里既有传 nullptr 的写法；
    // 这里容忍空指针而不改语义（保护属性已经生效，只是没人收旧值）。
    if (old_protection != nullptr) *old_protection = previous;
    return TRUE;
}
