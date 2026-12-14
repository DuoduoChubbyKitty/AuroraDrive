#pragma once

// 按类名 hook 虚函数：把「类名 + 虚函数序号」翻译成真实的 vtable 槽地址并改写。
//
// 【为什么需要这一层】macOS 主可执行映像的 __TEXT 不可写（maxprot=0x5），
// inline hook 对主映像函数不可用；但 UE 虚函数的 vtable 在 __DATA_CONST
// （maxprot=0x3）可以改写。裸用 VTableHook 仍有两个坑，谁用谁踩：
//
//   坑 1：基准不一致。vtable 表（.local/rtti/vtable_table.txt、ClassVTableIndex）
//         的键是 _ZTV 符号地址；但对象首字读到的是 _ZTV+16。
//         实测：FindClassName(对象vptr) 返回 null，必须换算基准。
//   坑 2：序号语义不清。_ZTV+0 是 offset-to-top、+8 是 typeinfo，
//         从 +16 起才是虚函数，且前两个虚函数位固定是析构 D1/D0。
//         本层把「第 N 个虚函数」定义成「_ZTV + 16 + N*8」，
//         即 N=0 是析构 D1、N=1 是析构 D0、N=2 是第一个普通虚函数。
//         注意：这里的 N 是**槽序号**，不是 C++ 源码里的虚函数声明次序。
//
// 【本层不解决的事】同名重载的多个虚函数在 vtable 里各占一个槽，序号无法
// 区分「哪个重载」——调用方必须自己确认槽位。符号名（如 FromSlot 能反查到的
// thunk 名）只用于诊断，不作为选择依据。

#include "anomaly/ue5_rtti.hpp"
#include "anomaly/vtable_hook.hpp"

#include <cstddef>
#include <cstdint>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace anomaly {

// 一个已解析的虚函数槽。
struct VirtualSlot {
    std::string class_name;
    // 槽序号：0=析构D1、1=析构D0、2=第一个普通虚函数。
    std::size_t slot_index{};
    // 槽的运行时绝对地址（已加 slide）。
    void* address{};
    // 槽里当前的值（运行时绝对地址），可用于校验 hook 是否生效。
    void* current_target{};
};

class ClassHookAdapter final {
public:
    // vtable 表与 slide 都来自调用方：
    //   · 表来自 Profile/配置（AGENTS.md 禁止把游戏地址硬编码进代码）
    //   · slide 用 _dyld_get_image_vmaddr_slide(0)
    ClassHookAdapter(const ClassVTableTable& table, std::uintptr_t slide);

    // 类名 -> 该类的 vtable（已是运行时绝对地址，即 _ZTV 符号地址 + slide）。
    // 未命中返回 nullptr。同名类不会重复出现（表加载阶段已拒绝撞键），
    // 所以这里的查找是确定的。
    [[nodiscard]] const void* FindClassVTable(std::string_view class_name) const;

    // 类名 + 槽序号 -> 槽地址。自动处理「_ZTV + 16 + N*8」的基准换算。
    // 失败（未知类、越界、槽地址不在可写段）返回 std::nullopt。
    // 这是可用于改写前的完整检查；只做静态地址换算请用 ComputeSlotAddress。
    [[nodiscard]] std::optional<VirtualSlot> ResolveSlot(
        std::string_view class_name, std::size_t slot_index) const;

    // 只做地址算术，不检查可写性、也不读内存。
    // 用于静态分析/离线核对「这个类第 N 个虚函数应该在哪」：
    // 传入 slide=0 的表可算出文件里的静态 vmaddr；传真实 slide 可算出运行地址。
    // 仍然做越界校验（slot_index 超过该类 vtable 上界时返回 std::nullopt）。
    [[nodiscard]] std::optional<std::uintptr_t> ComputeSlotAddress(
        std::string_view class_name, std::size_t slot_index) const;

    // 按类名 hook 一个虚函数。成功时 *original 收到槽里原来的函数指针，
    // 之后用 VTableHook::Unhook(槽地址) 还原。
    // 返回的槽地址由 out_slot 带回，调用方保存它用于精确还原。
    bool HookVirtual(
        std::string_view class_name, std::size_t slot_index,
        void* detour, void** original, void** out_slot = nullptr);

    // 按类名批量 hook：对 names 里每个类都 hook 同一个槽序号。
    // 返回成功 hook 的数量。任一失败不影响其它类（部分成功是允许的，
    // 因为不是所有类都真有这个槽）。失败的类名记入 rejected。
    std::size_t HookVirtualForClasses(
        const std::vector<std::string>& class_names, std::size_t slot_index,
        void* detour, std::vector<std::string>* rejected = nullptr);

    // 按类名前缀批量 hook（例如 "AHT" + 某槽位）。
    // 用于「hook 所有 AHT*Character 的受击函数」这类需求：
    // 类名以 prefix 开头且包含 contains 的都会尝试。
    std::size_t HookVirtualByPrefix(
        std::string_view prefix, std::string_view contains, std::size_t slot_index,
        void* detour, std::vector<std::string>* rejected = nullptr);

    // 只做能力检查，不写入。返回该槽是否可被改写
    // （即是否落在 maxprot 含 WRITE 的映射里，__DATA_CONST 满足）。
    [[nodiscard]] bool IsSlotWritable(std::string_view class_name, std::size_t slot_index) const;

    [[nodiscard]] std::size_t ClassCount() const noexcept { return entries_.size(); }
    [[nodiscard]] std::size_t HookCount() const noexcept { return hooks_.Count(); }
    std::size_t UnhookAll() noexcept { return hooks_.UnhookAll(); }

    // 诊断：类名 -> 槽里的函数地址。不写任何东西。
    // 用于确认「这个槽是不是我以为的那个函数」——同名重载只能靠它人工核对。
    [[nodiscard]] std::optional<std::uintptr_t> SlotTarget(
        std::string_view class_name, std::size_t slot_index) const;

private:
    // 未知上界。表里最后一个类的 vtable 之后没有别的条目可作界，
    // 此时接受任意合理索引，但仍受「地址必须可写」约束。
    static constexpr std::uintptr_t kUnboundedVTable = static_cast<std::uintptr_t>(-1);

    struct ResolvedClass {
        std::string name;
        // 运行时 _ZTV 绝对地址。
        std::uintptr_t vtable{};
        // 该 vtable 的上界（不含）：排序后下一个类的 _ZTV 地址，最后一个类用
        // kUnboundedVTable 表示未知。用于拒绝越界槽索引 —— 只检查「地址可写」
        // 是不够的，因为一个过大的索引会算到相邻映射里（实测 999999 会命中
        // __DATA 的可写页），那样就是往无关内存写指针。
        std::uintptr_t vtable_limit{kUnboundedVTable};
    };

    // _ZTV 里 offset-to-top 与 typeinfo 占两个槽，虚函数从 +16 开始。
    // 这个常量是 Itanium ABI 的结构事实，不是游戏相关的兼容数据，
    // 所以放在代码里而不是 Profile。
    static constexpr std::uintptr_t kVTableHeaderSize = 2 * sizeof(void*);

    // 按类名排序，供按名查找。
    mutable std::recursive_mutex mutex_;
    std::vector<ResolvedClass> entries_;
    // 按 vtable 地址排序的视图，只有该视图知道「下一个类的起点」。
    // 存的是 entries_ 的下标，避免复制字符串。
    std::vector<std::size_t> by_address_;
    VTableHook hooks_;
};

}  // namespace anomaly
