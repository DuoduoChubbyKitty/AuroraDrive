#pragma once

// 用「改写主映像里某个类的虚表槽」来代替 inline hook（主映像 __TEXT 不可写）。
//
// 【为什么做成 HookBackend 而不是新写一套 hook 流程】
// GameTickHook 已经接受一个 std::unique_ptr<HookBackend>（game_tick_hook.hpp:35）。
// vtable 槽改写与 inline hook 的区别只在「改哪个地址的机器码/数据」，对上层而言
// 都是「target -> detour」，并且都需要 original 转调原实现。因此把槽改写实现成
// 一个 backend，就能原样复用 GameTickHook 的重试/backoff、Stop 排水、owner 分组
// 和 PluginScope 回调租约 —— 不需要在 nte_profile_runtime 里另写一条状态机。
//
// 【target 语义】对 VTableHook 而言 target 是「函数入口地址」。本 backend 把这个
// 地址当作查找依据：Create(target, ...) 只接受「槽里当前值 == target」的槽。这样
// 调用方仍然传「它以为要 hook 的函数地址」，而校验保证我们改的确实是那个函数所在
// 的槽，而不是一个算错位置的空槽。
//
// 【为什么要能覆盖多张类表】UE 的虚调用走对象自己那张 vtable。同一个虚函数被基类
// 声明、派生类继承时，派生类 _ZTV 里存的是基类那份实现的指针，但那是**另一张表的
// 另一个槽**：只改基类表，派生类实例的调用根本不经过它（macos-port §6.6 的
// OnDamaged「25 个类共用同一 slot」就是这个问题；本机实测 ProcessEvent 有 4356 张
// 类表的槽 77 指向 UObject::ProcessEvent、643 张指向 AActor::ProcessEvent，而活体
// player controller 的派生表并不在基类那两张里）。因此这里支持一次给多张候选类表：
// Create 逐表比对，只武装槽值确实等于 target 的那些表，其余原样跳过。
//
// 【为什么要校验 target 等于槽当前值】槽序号只能算地址，算错了不会崩，只会静默
// 指向另一个函数。参见 macos-port/windows-h-tradeoffs.md §20：raw _ZTV index 与
// adapter N 相差 2，写错一个数字就会 hook 到相邻虚函数。校验把这类错误变成
// 「Create 返回 false」，而不是「hook 装上了但行为不对」。多表模式下这条性质仍然
// 成立：锚点类表对不上就整体失败，其余表只是按同一个判据筛选。

#include "anomaly/hook_manager.hpp"
#include "anomaly/vtable_hook.hpp"

#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace anomaly {

// 槽位编号的两种口径。Profile 里存的必须是 kAdapterSlot（= ClassHookAdapter 的
// N），因为 ClassHookAdapter::ComputeSlotAddress 的定义是 _ZTV + 16 + N*8。
// kRawZtvIndex 只是给人看的另一种叫法（决策文档里的 "slot 100"）。
inline constexpr std::uintptr_t kVTableHeaderPointerCount = 2;

[[nodiscard]] constexpr std::uintptr_t AdapterSlotFromRawZtvIndex(
    std::uintptr_t raw_ztv_index) noexcept {
    // raw index 从 _ZTV 起点数；adapter N 从 +16（跳过 offset-to-top 与
    // typeinfo）数。两者恰好相差 2。
    return raw_ztv_index < kVTableHeaderPointerCount ? 0 : raw_ztv_index - kVTableHeaderPointerCount;
}

// 把一个类的某个虚表槽改写成 detour 的后端。
//
// 构造参数全部来自 Profile（AGENTS.md 禁止把虚表槽位硬编码进 .cpp）：
//   · class_vtable  —— 该类 __ZTV 的运行时绝对地址（已加 slide）
//   · adapter_slot  —— ClassHookAdapter 口径的槽序号（= raw _ZTV index - 2）
class VTableSlotBackend final : public HookBackend {
public:
    VTableSlotBackend(void* class_vtable, std::uintptr_t adapter_slot);
    // 一次覆盖多张类表的同一个槽序号。第 0 张是锚点：slot_value() 读的是它，
    // 调用方先用它确认槽号没算错，再交给 Create 按 target 武装其余表。
    VTableSlotBackend(std::vector<void*> class_vtables, std::uintptr_t adapter_slot);
    ~VTableSlotBackend() override;

    VTableSlotBackend(const VTableSlotBackend&) = delete;
    VTableSlotBackend& operator=(const VTableSlotBackend&) = delete;

    bool Initialize() noexcept override;
    void Uninitialize() noexcept override;
    bool Create(void* target, void* detour, void** original) noexcept override;
    bool Enable(void* target) noexcept override;
    bool Disable(void* target) noexcept override;
    bool Remove(void* target) noexcept override;

    // 诊断：槽地址与槽里当前的值。hook 失败时用来区分「槽算错」与「槽不可写」。
    // 多表模式下都只看锚点（第 0 张候选表）。
    [[nodiscard]] void* slot_address() const noexcept;
    [[nodiscard]] void* slot_value() const noexcept;
    // 诊断：候选类表数量，以及槽里确实存着 target 的数量（Create 之后可用）。
    [[nodiscard]] std::size_t candidate_table_count() const noexcept;
    [[nodiscard]] std::size_t armed_table_count() const noexcept;
    // 诊断：当前有多少张候选表的槽值等于 target（不写任何内存）。
    [[nodiscard]] std::size_t MatchingTableCount(void* target) const noexcept;

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

}  // namespace anomaly