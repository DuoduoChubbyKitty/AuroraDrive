// macOS 上的 vtable 槽 hook，替代「改函数入口字节」的 inline hook。
//
// 【为什么需要这条路】主可执行映像的 __TEXT 段 maxprot 固定 0x5（r-x），
// 内核不允许私有化写入：实测 mprotect 返回 EACCES(13)、mach_vm_protect 加
// WRITE 返回 KERN_PROTECTION_FAILURE(2)、加 VM_PROT_COPY 直接 Bus error；
// 即使给二进制加 allow-jit / allow-unsigned-executable-memory entitlements 也一样。
// 而异环是单体 554MB 主二进制，绝大多数 UE 函数都在主映像里 —— 也就是说
// inline hook 对这些函数根本不可用。
//
// 【为什么 vtable 槽可以】UE 的虚调用走 vtable，vtable 在 __DATA_CONST
// （实测 vmaddr 0x10fa4c000 起，maxprot=0x3 即 rw-，允许改写）。
// 把槽值换成我们的 detour 就能截获该类的虚调用，完全不碰 __TEXT。
// UE 的 ProcessEvent 本身也是虚函数，这条路同样能挂上去。
//
// 【为什么不复用 HookManager】HookManager 的语义是「一个 target 地址 → 一个
// 跳板」，且 Create 会把 original 交回给调用方去调；它假设我们能改 target
// 处的机器码。vtable hook 改的是数据槽、且同一函数可能被多个类共享，
// 直接套用会让 targets_ 的唯一性约束和 Disable 语义混淆。这里保持一个
// 更窄、语义更清楚的小接口，不与 HookManager 抢职责。
//
// 【与 inline hook 的分工】
//   · dylib 内的函数      → inline hook（src/hook/macos/arm64_backend.cpp）
//   · 主映像的虚函数      → vtable 槽 hook（本文件）
//   两者都只在本进程内工作，都不需要 task_for_pid。

#include "anomaly/vtable_hook.hpp"

#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <unistd.h>

#include <cstring>
#include <mutex>
#include <unordered_map>
#include <vector>

namespace anomaly {
namespace {

constexpr std::size_t kPointerSize = sizeof(void*);

// vtable 槽必须整块落在一段可写（或可私有化）的映射里，否则改写会崩游戏。
// 这里按 __DATA_CONST 的实际情况判断：maxprot 含 WRITE 才算可写。
// 与 inline hook 那边不同，__DATA_CONST 的 maxprot 是 0x3，不需要 COPY。
bool IsWritableRange(const void* address, std::size_t size) noexcept {
    mach_vm_address_t region = reinterpret_cast<mach_vm_address_t>(address);
    mach_vm_size_t region_size = 0;
    vm_region_basic_info_data_64_t info{};
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    const kern_return_t status = mach_vm_region(
        mach_task_self(), &region, &region_size, VM_REGION_BASIC_INFO_64,
        reinterpret_cast<vm_region_info_t>(&info), &count, &object);
    if (object != MACH_PORT_NULL) {
        static_cast<void>(mach_port_deallocate(mach_task_self(), object));
    }
    if (status != KERN_SUCCESS) return false;
    if ((info.max_protection & VM_PROT_WRITE) == 0) return false;
    const auto begin = reinterpret_cast<std::uintptr_t>(address);
    const auto region_begin = static_cast<std::uintptr_t>(region);
    return begin >= region_begin && begin + size <= region_begin + region_size;
}

// __DATA_CONST 在进程启动后通常是只读的（RO 段），改写前要先放开写权限。
// 这里用普通 PROT_READ|PROT_WRITE：__DATA_CONST 的 maxprot 允许写，
// 不需要 VM_PROT_COPY（那是 __TEXT 才需要且失败的路径）。
bool SetWritable(void* address, std::size_t size) noexcept {
    const std::uintptr_t page = static_cast<std::uintptr_t>(getpagesize());
    const std::uintptr_t begin = reinterpret_cast<std::uintptr_t>(address) & ~(page - 1);
    const std::uintptr_t end =
        (reinterpret_cast<std::uintptr_t>(address) + size + page - 1) & ~(page - 1);
    return mach_vm_protect(
               mach_task_self(), static_cast<mach_vm_address_t>(begin),
               static_cast<mach_vm_size_t>(end - begin), FALSE,
               VM_PROT_READ | VM_PROT_WRITE) == KERN_SUCCESS;
}

// 还原成只读。__DATA_CONST 原本就是 r--；写成 R 而不是 RX，
// 因为数据段不该可执行（也避免给 W^X 留口子）。
bool SetReadOnly(void* address, std::size_t size) noexcept {
    const std::uintptr_t page = static_cast<std::uintptr_t>(getpagesize());
    const std::uintptr_t begin = reinterpret_cast<std::uintptr_t>(address) & ~(page - 1);
    const std::uintptr_t end =
        (reinterpret_cast<std::uintptr_t>(address) + size + page - 1) & ~(page - 1);
    return mach_vm_protect(
               mach_task_self(), static_cast<mach_vm_address_t>(begin),
               static_cast<mach_vm_size_t>(end - begin), FALSE,
               VM_PROT_READ) == KERN_SUCCESS;
}

// 写一个指针槽的作用域守卫：进可写 → 写 → 回只读。
class ScopedSlotWrite final {
public:
    explicit ScopedSlotWrite(void* slot) noexcept
        : slot_(slot), writable_(SetWritable(slot, kPointerSize)) {}
    ~ScopedSlotWrite() {
        if (writable_) static_cast<void>(SetReadOnly(slot_, kPointerSize));
    }
    ScopedSlotWrite(const ScopedSlotWrite&) = delete;
    ScopedSlotWrite& operator=(const ScopedSlotWrite&) = delete;

    [[nodiscard]] bool writable() const noexcept { return writable_; }

private:
    void* slot_{};
    bool writable_{};
};

struct SlotRecord {
    // vtable 里这个槽的地址（不是 vtable 起点）。
    void* slot{};
    // 我们写进去的 detour。
    void* detour{};
    // 原来的函数指针，调用方通过它转调原实现。
    void* original{};
};

}  // namespace

struct VTableHook::Impl {
    std::mutex mutex;
    // 按槽地址索引：同一个槽只能被 hook 一次，重复 hook 会返回 false，
    // 而不是静默覆盖掉上一个 owner 的 detour。
    std::unordered_map<void*, SlotRecord> slots;

    ~Impl() {
        // 析构时不还原会留下指向已卸载 dylib 的 detour，那是最危险的状态。
        std::scoped_lock lock(mutex);
        for (auto& [slot_address, record] : slots) {
            ScopedSlotWrite guard(record.slot);
            if (guard.writable()) std::memcpy(record.slot, &record.original, kPointerSize);
        }
        slots.clear();
    }
};

VTableHook::VTableHook() : impl_(std::make_unique<Impl>()) {}
VTableHook::~VTableHook() = default;

VTableHook::VTableHook(VTableHook&&) noexcept = default;
VTableHook& VTableHook::operator=(VTableHook&&) noexcept = default;

void* VTableHook::ResolveSlot(void* instance, std::size_t slot_index) {
    if (instance == nullptr) return nullptr;
    // 对象首字是 vtable 指针。先读它，再按索引取槽地址。
    // 用 memcpy 而不是解引用指针数组：避免编译器以对齐假设做优化。
    void* table = nullptr;
    std::memcpy(&table, instance, kPointerSize);
    if (table == nullptr) return nullptr;
    return static_cast<void**>(table) + slot_index;
}

bool VTableHook::Hook(
    void* instance, std::size_t slot_index, void* detour, void** original) {
    if (instance == nullptr || detour == nullptr || original == nullptr) return false;
    *original = nullptr;
    void* slot = ResolveSlot(instance, slot_index);
    if (slot == nullptr) return false;
    // 槽必须在可写映射里（__DATA_CONST）；否则就地失败，绝不冒险改写。
    if (!IsWritableRange(slot, kPointerSize)) return false;

    std::scoped_lock lock(impl_->mutex);
    if (impl_->slots.contains(slot)) return false;

    void* current = nullptr;
    std::memcpy(&current, slot, kPointerSize);
    if (current == nullptr) return false;

    {
        ScopedSlotWrite guard(slot);
        if (!guard.writable()) return false;
        std::memcpy(slot, &detour, kPointerSize);
    }
    impl_->slots.emplace(slot, SlotRecord{slot, detour, current});
    *original = current;
    return true;
}

bool VTableHook::HookTable(
    void* table, std::size_t slot_index, void* detour, void** original) {
    if (table == nullptr || detour == nullptr || original == nullptr) return false;
    *original = nullptr;
    void* slot = static_cast<void**>(table) + slot_index;
    if (!IsWritableRange(slot, kPointerSize)) return false;

    std::scoped_lock lock(impl_->mutex);
    if (impl_->slots.contains(slot)) return false;

    void* current = nullptr;
    std::memcpy(&current, slot, kPointerSize);
    if (current == nullptr) return false;

    {
        ScopedSlotWrite guard(slot);
        if (!guard.writable()) return false;
        std::memcpy(slot, &detour, kPointerSize);
    }
    impl_->slots.emplace(slot, SlotRecord{slot, detour, current});
    *original = current;
    return true;
}

bool VTableHook::Unhook(void* slot) noexcept {
    if (slot == nullptr) return false;
    std::scoped_lock lock(impl_->mutex);
    const auto found = impl_->slots.find(slot);
    if (found == impl_->slots.end()) return false;
    {
        ScopedSlotWrite guard(slot);
        if (!guard.writable()) return false;
        std::memcpy(slot, &found->second.original, kPointerSize);
    }
    impl_->slots.erase(found);
    return true;
}

std::size_t VTableHook::UnhookAll() noexcept {
    std::scoped_lock lock(impl_->mutex);
    std::size_t restored = 0;
    for (auto& [slot_address, record] : impl_->slots) {
        ScopedSlotWrite guard(record.slot);
        if (!guard.writable()) continue;
        std::memcpy(record.slot, &record.original, kPointerSize);
        ++restored;
    }
    impl_->slots.clear();
    return restored;
}

std::size_t VTableHook::Count() const noexcept {
    std::scoped_lock lock(impl_->mutex);
    return impl_->slots.size();
}

}  // namespace anomaly
