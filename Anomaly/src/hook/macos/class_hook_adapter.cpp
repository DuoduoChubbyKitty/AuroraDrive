// 按类名 hook 虚函数的适配层实现。
//
// 设计要点（为什么这样切）：
//   · 地址换算集中在这里，VTableHook 只负责「改一个槽」这一件机械动作。
//     调用方永远不需要知道 _ZTV+16 这件事。
//   · vtable 表由调用方注入（构造参数），不在这里读文件：
//     表的来源是 Profile/配置，读文件属于上层编排。
//   · 锁定粒度：批量 hook 期间持有锁，保证「查表 + 算地址 + 写槽」
//     对同一张表是原子的，避免并发改写同一槽。
//
// 【复用而不是重写】类名查表复用 anomaly::ClassVTableTable（ue5_rtti.hpp），
// 槽改写复用 anomaly::VTableHook（vtable_hook.hpp，已通过验收）。

#include "anomaly/class_hook_adapter.hpp"

#include <mach/mach.h>
#include <mach/mach_vm.h>

#include <algorithm>
#include <cstring>

namespace anomaly {
namespace {

// 槽必须落在 maxprot 含 WRITE 的映射里（__DATA_CONST 是 0x3，满足；
// __TEXT 是 0x5，不满足）。这与 VTableHook 内部的判断一致，但这里提前暴露
// 为公开查询，让调用方能在写之前就确认，而不是等 Hook 返回 false 才排查。
bool IsSlotAddressWritable(const void* address, std::size_t size) noexcept {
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

bool StartsWith(std::string_view value, std::string_view prefix) noexcept {
    return value.size() >= prefix.size() && value.compare(0, prefix.size(), prefix) == 0;
}

}  // namespace

ClassHookAdapter::ClassHookAdapter(const ClassVTableTable& table, std::uintptr_t slide) {
    entries_.reserve(table.entries.size());
    for (const auto& entry : table.entries) {
        if (entry.class_name.empty() || entry.address == 0) continue;
        entries_.push_back({entry.class_name, entry.address + slide});
    }
    // 按名字排序后仍保留重复项：重复名在 ParseClassVTableTable 阶段已因
    // 「同址撞键」被拒绝，但同名不同址仍可能出现（数据错误）。
    // 这里不做静默去重——FindClassVTable 命中第一条并返回，由调用方
    // 通过 ClassCount() 与表条目数比对发现异常。
    std::sort(entries_.begin(), entries_.end(),
              [](const ResolvedClass& left, const ResolvedClass& right) {
                  return left.name < right.name;
              });

    // 计算每个 vtable 的上界：按地址排序后，下一个类的起点就是本类的终点。
    // 这是「不用知道每个类有多少虚函数也能拒绝越界索引」的关键：
    // 槽索引算出的地址一旦越过下一个 vtable 的起点，就一定不属于本类。
    by_address_.resize(entries_.size());
    for (std::size_t index = 0; index < entries_.size(); ++index) by_address_[index] = index;
    std::sort(by_address_.begin(), by_address_.end(),
              [&](std::size_t left, std::size_t right) {
                  return entries_[left].vtable < entries_[right].vtable;
              });
    for (std::size_t position = 0; position + 1 < by_address_.size(); ++position) {
        ResolvedClass& current = entries_[by_address_[position]];
        const std::uintptr_t next = entries_[by_address_[position + 1]].vtable;
        // 相等地址说明表数据异常（同址应已在解析阶段被拒），此时不设上界，
        // 让后续「地址可写」检查兜底，避免把一个合法槽误判为越界。
        if (next > current.vtable) current.vtable_limit = next;
    }
}

const void* ClassHookAdapter::FindClassVTable(std::string_view class_name) const {
    std::scoped_lock lock(mutex_);
    const auto found = std::lower_bound(
        entries_.begin(), entries_.end(), class_name,
        [](const ResolvedClass& entry, std::string_view value) { return entry.name < value; });
    if (found == entries_.end() || found->name != class_name) return nullptr;
    return reinterpret_cast<const void*>(found->vtable);
}

std::optional<std::uintptr_t> ClassHookAdapter::ComputeSlotAddress(
    std::string_view class_name, std::size_t slot_index) const {
    std::scoped_lock lock(mutex_);
    const auto found = std::lower_bound(
        entries_.begin(), entries_.end(), class_name,
        [](const ResolvedClass& entry, std::string_view value) { return entry.name < value; });
    if (found == entries_.end() || found->name != class_name) return std::nullopt;

    // 越界保护：槽地址必须仍然落在本类 vtable 的地址范围内。
    // 只检查「可写」不够——过大的索引会算到相邻映射，实测索引 999999
    // 会命中 __DATA 的可写页，那样就是往无关内存写指针。
    // 同时限制单个类的槽数上限，防止 slot_index * 8 本身溢出。
    constexpr std::size_t kMaxSlotsPerClass = 4096;
    if (slot_index >= kMaxSlotsPerClass) return std::nullopt;

    // 基准换算：表里存的是 _ZTV 符号地址，跳过 offset-to-top 与 typeinfo 后
    // 才是第 0 个虚函数槽。这一步就是本层存在的理由。
    const auto slot_address = found->vtable + kVTableHeaderSize + slot_index * sizeof(void*);
    if (found->vtable_limit != kUnboundedVTable && slot_address >= found->vtable_limit) {
        return std::nullopt;
    }
    return slot_address;
}

std::optional<VirtualSlot> ClassHookAdapter::ResolveSlot(
    std::string_view class_name, std::size_t slot_index) const {
    const auto slot_address = ComputeSlotAddress(class_name, slot_index);
    if (!slot_address.has_value()) return std::nullopt;
    auto* slot = reinterpret_cast<void*>(*slot_address);
    if (!IsSlotAddressWritable(slot, sizeof(void*))) return std::nullopt;

    std::scoped_lock lock(mutex_);
    VirtualSlot result;
    result.class_name = std::string(class_name);
    result.slot_index = slot_index;
    result.address = slot;
    std::memcpy(&result.current_target, slot, sizeof(void*));
    return result;
}

bool ClassHookAdapter::IsSlotWritable(
    std::string_view class_name, std::size_t slot_index) const {
    return ResolveSlot(class_name, slot_index).has_value();
}

std::optional<std::uintptr_t> ClassHookAdapter::SlotTarget(
    std::string_view class_name, std::size_t slot_index) const {
    const auto slot = ResolveSlot(class_name, slot_index);
    if (!slot.has_value()) return std::nullopt;
    return reinterpret_cast<std::uintptr_t>(slot->current_target);
}

bool ClassHookAdapter::HookVirtual(
    std::string_view class_name, std::size_t slot_index,
    void* detour, void** original, void** out_slot) {
    if (detour == nullptr || original == nullptr) return false;
    std::scoped_lock lock(mutex_);
    const auto slot = ResolveSlot(class_name, slot_index);
    if (!slot.has_value()) return false;
    const auto vtable = FindClassVTable(class_name);
    if (vtable == nullptr) return false;

    // 按类 vtable 定位而不是按槽地址：同一类的所有实例共用一张 vtable，
    // 用 VTableHook 的「表起点 + 索引」语义命名更清楚，也避免调用方
    // 误以为可以把任意槽地址当表传进去。
    // 表内索引 = 2（offset-to-top + typeinfo）+ slot_index。
    void* previous = nullptr;
    if (!hooks_.HookTable(
            const_cast<void*>(vtable),
            kVTableHeaderSize / sizeof(void*) + slot_index,
            detour, &previous)) {
        return false;
    }
    *original = previous;
    if (out_slot != nullptr) *out_slot = slot->address;
    return true;
}

std::size_t ClassHookAdapter::HookVirtualForClasses(
    const std::vector<std::string>& class_names, std::size_t slot_index,
    void* detour, std::vector<std::string>* rejected) {
    if (detour == nullptr) return 0;
    std::size_t hooked = 0;
    std::scoped_lock lock(mutex_);
    for (const auto& name : class_names) {
        void* original = nullptr;
        if (HookVirtual(name, slot_index, detour, &original, nullptr)) {
            ++hooked;
            continue;
        }
        if (rejected != nullptr) rejected->push_back(name);
    }
    return hooked;
}

std::size_t ClassHookAdapter::HookVirtualByPrefix(
    std::string_view prefix, std::string_view contains, std::size_t slot_index,
    void* detour, std::vector<std::string>* rejected) {
    if (detour == nullptr) return 0;
    std::vector<std::string> candidates;
    {
        std::scoped_lock lock(mutex_);
        for (const auto& entry : entries_) {
            if (!StartsWith(entry.name, prefix)) continue;
            if (!contains.empty() && entry.name.find(contains) == std::string::npos) continue;
            candidates.push_back(entry.name);
        }
    }
    // 候选快照在锁外收集，再走统一的按类 hook 路径，
    // 避免在持锁时做嵌套加锁。
    return HookVirtualForClasses(candidates, slot_index, detour, rejected);
}

}  // namespace anomaly
