#pragma once

// macOS 上的 vtable 槽 hook（针对主映像里的 UE 虚函数）。
//
// 使用场景：主可执行映像的 __TEXT 不可写（maxprot=0x5），无法做 inline hook；
// 但 UE 虚函数的 vtable 在 __DATA_CONST（maxprot=0x3）可以改写。
// 把某个槽指向 detour 即可截获该类的全部虚调用。
//
// 与 HookManager 的分工：HookManager 面向「函数入口地址」，语义包含跳板、
// owner 分组、callback scope 和批量 enable/disable；本类只做「把 vtable 的
// 某个槽换成 detour / 换回来」这一件事，不做跳板、不管理 owner。
// 需要取消 hook 时调 Unhook 或让对象析构。

#include <cstddef>
#include <memory>

namespace anomaly {

class VTableHook final {
public:
    VTableHook();
    ~VTableHook();

    VTableHook(const VTableHook&) = delete;
    VTableHook& operator=(const VTableHook&) = delete;
    VTableHook(VTableHook&&) noexcept;
    VTableHook& operator=(VTableHook&&) noexcept;

    // 由对象实例定位：读对象首字的 vtable 指针，再取第 slot_index 个槽。
    // 这是最常用的入口——调用方手里通常只有 UE 对象指针。
    // 成功时 *original 收到槽里原来的函数指针，调用方用它转调原实现。
    bool Hook(void* instance, std::size_t slot_index, void* detour, void** original);

    // 由 vtable 起始地址定位。适用于已知类 vtable 但暂时拿不到实例的场景，
    // 或者要 hook 一个类所有实例共用的槽。
    bool HookTable(void* table, std::size_t slot_index, void* detour, void** original);

    // 按槽地址还原。slot 是 Hook 返回给调用方的槽地址吗？不是——Hook 只回
    // original；这里接收的是 ResolveSlot 的结果，便于调用方批量精确还原。
    bool Unhook(void* slot) noexcept;
    std::size_t UnhookAll() noexcept;
    [[nodiscard]] std::size_t Count() const noexcept;

    // 计算槽地址但不写任何东西，用于调用方先做能力检查。
    [[nodiscard]] static void* ResolveSlot(void* instance, std::size_t slot_index);

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

}  // namespace anomaly
