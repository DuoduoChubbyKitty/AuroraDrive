// VTableSlotBackend 的实现：把「改一个虚表槽」适配成 HookBackend。
//
// 设计上刻意做薄：槽地址算术只有一处（Impl::SlotOf），改写动作只有一处
// （VTableHook::HookTable）。本文件不重新实现 mach_vm_protect、不重新判断
// __DATA_CONST 可写性 —— 那是 vtable_hook.cpp 的职责，这里只做适配。
//
// 【多表覆盖】构造时可以给多张候选类表。Create 只在「槽里当前值 == target」
// 的表上武装，其余表原样跳过：同一个虚函数被派生类继承时，派生类 _ZTV 存的是
// 同一份实现的指针，但那是另一张表的另一个槽，只改基类表对派生类实例无效。
// 锚点（第 0 张）必须匹配 target，这是「槽序号算错」的机械防线。

#include "anomaly/vtable_slot_backend.hpp"

#include <mach/mach.h>
#include <mach/mach_vm.h>

#include <algorithm>
#include <cstring>
#include <utility>
#include <vector>

namespace anomaly {
namespace {

constexpr std::size_t kPointerSize = sizeof(void*);

// 一次覆盖的候选类表上限。Profile 现为 5004 张；留一倍余量挡住把坏数据当表用。
// 超过上限直接拒绝，而不是截断：截断会让「哪些类被覆盖」依赖表顺序。
constexpr std::size_t kMaximumCandidateTables = 16384;

// 读槽前的可读性校验。Profile 里的类表地址来自 nm 清单，任何一条坏数据乘上
// slide 都可能是未映射地址；直接 memcpy 解引用会 SIGSEGV 整个游戏。
// 判据与 VTableHook::IsWritableRange 相同，只把权限位换成「当前可读」：
// 槽被 kernel 标成不可读时跳过，而不是冒险读。
bool IsReadableRange(const void* address, std::size_t size) noexcept {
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
    if ((info.protection & VM_PROT_READ) == 0) return false;
    const auto begin = reinterpret_cast<std::uintptr_t>(address);
    const auto region_begin = static_cast<std::uintptr_t>(region);
    return begin >= region_begin && begin + size <= region_begin + region_size;
}

bool ReadSlot(const void* slot, void** value) noexcept {
    if (slot == nullptr || value == nullptr) return false;
    if (!IsReadableRange(slot, kPointerSize)) return false;
    std::memcpy(value, slot, kPointerSize);
    return true;
}

// Create 阶段的预筛：只在「放得下且允许写」的槽上武装。
// 不加这一步时，一张不可写的表会让 Enable 的全有或全无整体回滚，把
// ProcessEvent 钩子从「覆盖不全」退化成「完全装不上」——比修复前更差。
bool IsWritableSlot(const void* slot) noexcept {
    if (slot == nullptr) return false;
    if (!IsReadableRange(slot, kPointerSize)) return false;
    mach_vm_address_t region = reinterpret_cast<mach_vm_address_t>(slot);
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
    return (info.max_protection & VM_PROT_WRITE) != 0;
}

}  // namespace

struct VTableSlotBackend::Impl {
    // 候选类表（__ZTV 起点，已加 slide）。第 0 张是锚点。
    std::vector<void*> class_vtables;
    std::uintptr_t adapter_slot{};
    // Create 选中的表：槽里当时确实存着 target。Enable 只改这些。
    std::vector<void*> armed_tables;
    std::vector<void*> armed_slots;
    // 是否已经写入了 detour（Enable 之后、Disable 之前）。
    bool written{};
    void* detour{};
    void* original{};
    VTableHook hook;

    [[nodiscard]] void* SlotOf(void* table) const noexcept {
        if (table == nullptr) return nullptr;
        return static_cast<std::uint8_t*>(table) + kVTableHeaderPointerCount * kPointerSize +
               adapter_slot * kPointerSize;
    }

    [[nodiscard]] void* anchor_table() const noexcept {
        return class_vtables.empty() ? nullptr : class_vtables.front();
    }

    [[nodiscard]] void* anchor_slot() const noexcept {
        return SlotOf(anchor_table());
    }
};

VTableSlotBackend::VTableSlotBackend(void* class_vtable, std::uintptr_t adapter_slot)
    : VTableSlotBackend(std::vector<void*>{class_vtable}, adapter_slot) {}

VTableSlotBackend::VTableSlotBackend(
    std::vector<void*> class_vtables, std::uintptr_t adapter_slot)
    : impl_(std::make_unique<Impl>()) {
    impl_->class_vtables = std::move(class_vtables);
    impl_->adapter_slot = adapter_slot;
    impl_->armed_tables.reserve(impl_->class_vtables.size());
    impl_->armed_slots.reserve(impl_->class_vtables.size());
}

VTableSlotBackend::~VTableSlotBackend() {
    // VTableHook 的析构会还原所有它写过的槽（vtable_hook.cpp:Impl::~Impl），
    // 因此这里不需要显式 Disable。保留这个空析构是为了让「析构即还原」的
    // 依赖关系有明确的落点，而不是隐含在成员顺序里。
}

bool VTableSlotBackend::Initialize() noexcept {
    return impl_ != nullptr && impl_->anchor_table() != nullptr &&
        impl_->class_vtables.size() <= kMaximumCandidateTables;
}

void VTableSlotBackend::Uninitialize() noexcept {
    // 槽改写在 Remove 里已还原；这里没有需要释放的 OS 资源。
}

bool VTableSlotBackend::Create(void* target, void* detour, void** original) noexcept {
    if (target == nullptr || detour == nullptr || original == nullptr) return false;
    *original = nullptr;
    if (impl_ == nullptr || impl_->anchor_table() == nullptr) return false;

    // 校验锚点槽里现在的值就是调用方说的那个函数。
    // 这是「槽序号算错」的唯一机械防线：算错时槽里是另一个函数（或 0），
    // 直接拒绝，而不是把 detour 装到一个无关的虚函数上。
    void* anchor_value = nullptr;
    if (!ReadSlot(impl_->anchor_slot(), &anchor_value) || anchor_value != target) return false;

    impl_->armed_tables.clear();
    impl_->armed_slots.clear();
    for (void* table : impl_->class_vtables) {
        void* slot = impl_->SlotOf(table);
        void* value = nullptr;
        // 读不了或不是 target：跳过。派生类覆盖成别的实现时这里是另一个函数，
        // 那类表就该由它自己的 hook 负责，不能硬塞我们的 detour。
        if (!ReadSlot(slot, &value) || value != target) continue;
        // 两张类表指向同一个槽时只武装一次：VTableHook 对同一槽只接受一个
        // owner，重复写入会让 Enable 整体失败。
        if (std::find(impl_->armed_slots.begin(), impl_->armed_slots.end(), slot) !=
            impl_->armed_slots.end()) {
            continue;
        }
        // 不可写的表跳过而不是让整体失败：见 IsWritableSlot 的说明。
        if (!IsWritableSlot(slot)) continue;
        impl_->armed_tables.push_back(table);
        impl_->armed_slots.push_back(slot);
    }
    // 锚点已匹配，因此至少有一张表被选中。
    if (impl_->armed_tables.empty()) return false;

    impl_->detour = detour;
    impl_->original = anchor_value;
    *original = anchor_value;
    return true;
}

bool VTableSlotBackend::Enable(void* target) noexcept {
    if (target == nullptr || impl_ == nullptr) return false;
    // Enable 的语义是「让 detour 生效」，重复调用是幂等的。
    if (impl_->written) return true;
    if (impl_->detour == nullptr || impl_->armed_tables.empty()) return false;

    // HookTable 的表内索引语义 = 2（offset-to-top + typeinfo）+ adapter N。
    // 用表起点 + 完整索引，保持与 ClassHookAdapter::HookVirtual 一致的路径，
    // 从而复用 vtable_hook 里的「可写映射」检查，而不是在这里另判一次。
    const std::size_t table_index = kVTableHeaderPointerCount + impl_->adapter_slot;
    std::size_t armed = 0;
    for (void* table : impl_->armed_tables) {
        void* previous = nullptr;
        if (!impl_->hook.HookTable(table, table_index, impl_->detour, &previous)) {
            // 全有或全无：任何一张表装不上就整体还原。半覆盖会让「哪些对象进
            // detour、哪些绕过」取决于表顺序，比装不上难查得多。
            for (std::size_t index = 0; index < armed; ++index) {
                static_cast<void>(impl_->hook.Unhook(impl_->armed_slots[index]));
            }
            return false;
        }
        ++armed;
    }
    impl_->written = true;
    return true;
}

bool VTableSlotBackend::Disable(void* target) noexcept {
    if (target == nullptr || impl_ == nullptr) return false;
    if (!impl_->written) return true;
    bool restored_all = true;
    for (void* slot : impl_->armed_slots) {
        if (!impl_->hook.Unhook(slot)) restored_all = false;
    }
    // 还原失败时保留 written，允许上层重试；成功才认为已经关掉。
    impl_->written = !restored_all;
    return restored_all;
}

bool VTableSlotBackend::Remove(void* target) noexcept {
    if (target == nullptr) return false;
    // 先还原再放弃记录；还原失败就保留状态，让上层能重试或走隔离路径。
    if (!Disable(target)) return false;
    impl_->detour = nullptr;
    impl_->original = nullptr;
    impl_->armed_tables.clear();
    impl_->armed_slots.clear();
    return true;
}

void* VTableSlotBackend::slot_address() const noexcept {
    return impl_ != nullptr ? impl_->anchor_slot() : nullptr;
}

void* VTableSlotBackend::slot_value() const noexcept {
    if (impl_ == nullptr) return nullptr;
    void* value = nullptr;
    if (!ReadSlot(impl_->anchor_slot(), &value)) return nullptr;
    return value;
}

std::size_t VTableSlotBackend::candidate_table_count() const noexcept {
    return impl_ != nullptr ? impl_->class_vtables.size() : 0;
}

std::size_t VTableSlotBackend::armed_table_count() const noexcept {
    return impl_ != nullptr ? impl_->armed_tables.size() : 0;
}

std::size_t VTableSlotBackend::MatchingTableCount(void* target) const noexcept {
    if (impl_ == nullptr || target == nullptr) return 0;
    std::size_t matches = 0;
    for (void* table : impl_->class_vtables) {
        void* value = nullptr;
        if (ReadSlot(impl_->SlotOf(table), &value) && value == target) ++matches;
    }
    return matches;
}

}  // namespace anomaly