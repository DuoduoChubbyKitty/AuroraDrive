#pragma once

// macOS / arm64 的 dlopen 注入跳板：**只负责造字节，不碰任何进程**。
//
// 【这个模块解决什么】
//   Variant A（1-op `RunDlopen(pid, path)`）要把 Anomaly.Core.dylib 送进游戏进程。
//   游戏线程停在 `svc #0x80` 之后那一刻，寄存器里是内核刚写进去的系统调用结果，
//   栈上是 PAC 签名过的帧。直接令 `pc = dlopen` 会让 `dlopen` 用错栈，并在返回时
//   用 `dlopen` 的返回值覆盖 x0、用它的标志位覆盖 nzcv —— 被劫持线程随后那条
//   `b.cond` 就会走错分支。所以必须有跳板：保存现场 → 调 dlopen → 精确恢复 → 返回。
//   本模块是那个跳板的**构造器**。W9 已在 `.local/w9/` 用真机把同一份汇编写进
//   目标页跑通：560 字节帧、0/28 通用寄存器 + 0/32 向量寄存器偏差、sp 逐字节一致。
//
// 【为什么是纯函数】
//   跳板是「一段字节 + 若干可写数据槽」。把它做成 `(参数, 存储) -> 字节` 的纯函数，
//   就能在没有 root、没有 task port、不碰游戏的前提下，用单元测试逐条验证指令位移
//   和数据槽偏移。跨进程的枚举/挂起/改寄存器/改权限是 Stage 2 的事，本模块刻意不做。
//
// 【为什么不用 thread_local / 函数内静态局部变量】
//   仓库 AGENTS.md：链接进 Core 的代码是手工映射映像，不能带 loader 管理的静态 TLS，
//   也不能有函数级动态初始化的局部静态。本模块没有任何静态状态。
//
// 【Stage 2 必须遵守的三条载体线程约束（W12 实测，不实现但必须写进合同）】
//   本模块不挂起任何线程，但下面三条约束决定了「什么时候可以安全地调用 dlopen」，
//   Stage 2 若违反会得到可复现的死锁，而不是随机失败：
//
//   1. 永远不要「挂着一个线程，同时让另一个线程跑 loader 调用」。
//      按候选逐个处理：suspend → 读寄存器 → **立刻 resume**，再评下一个；
//      只有在确定载体之后，才为那一次 pc 改写短暂挂起，改完立即 resume。
//      理由：W12 实测 H3 是**真死锁**（10/10 复现）——冻结一个**持有** loader 锁的
//      线程，载体的 dlopen 就永远不返回（卡满 5 秒）；放持有者跑完则 ~968ms 返回
//      （10/10）。H1「载体持锁导致 dlopen 自锁」和 H2「从 dyld 内部重入破坏状态」
//      均已证伪（各 25/25 正常），所以死锁是**我们的挂起策略造成的**，不是 dyld。
//      Windows 侧同样如此：manual_map.cpp:1872-1886 在候选循环内部就
//      SuspendThread → 读 context → 分类 → ResumeThread，不保留第二次挂起。
//
//   2. 载体判定 = W9 的 pc 预筛（必要，不充分）**加上**一次有界的帧指针遍历，
//      只要栈上有任何 loader 帧就拒绝该线程。W12 对 holder/waiter/clean 三类
//      各测 3 次，3/3 判定正确。只用 pc 预筛会把「正持有 loader 锁的线程」选中。
//
//   3. 超时放弃只在**跳板仍处于 latch 状态**时才安全（完成戳为 0 且 entry_sp 为 0）：
//      此时把 pc 改回去并 resume。一旦跳板已经进入 dlopen，**不要**再改它的 pc——
//      那等于把正在执行的调用从中间撕开。W9 §4.3 已证明对阻塞线程的 pc 写入是
//      latch 语义，正好给这条判据提供了可观察的「尚未进入」判据。

#include <cstddef>
#include <cstdint>
#include <string>

namespace anomaly {

// 跳板区按 arm64 的 16 KiB 页规划（本机实测 `hw.pagesize = 16384`）。
// 三段布局，段间留整页，便于 Stage 2 只把代码页切成 R-X，数据页保持 RW：
//   [0x0000, 0x1000) 跳板代码（含尾部 7 个数据槽）
//   [0x1000, 0x2000) NUL 结尾的 UTF-8 动态库路径
//   [0x2000, 0x2020) 结果区：dlopen 返回值 / status / entry_sp / 完成戳
inline constexpr std::size_t kInjectTrampolinePageSize = 16u * 1024u;
inline constexpr std::size_t kInjectTrampolineCodeOffset = 0u;
inline constexpr std::size_t kInjectTrampolinePathOffset = kInjectTrampolinePageSize;
inline constexpr std::size_t kInjectTrampolineResultOffset = 2u * kInjectTrampolinePageSize;
inline constexpr std::size_t kInjectTrampolineTotalSize = 3u * kInjectTrampolinePageSize;

// dlopen 的 mode 参数。RTLD_NOW = 0x2（`dlfcn.h:306`），与 W9 原型一致：
// 立即解析全部符号，避免注入成功但首次调用时才因为缺符号崩在游戏线程里。
inline constexpr std::int32_t kInjectTrampolineDlopenMode = 0x2;

// ── 结果区字段偏移（相对结果区起点，共 32 字节）────────────────────
// 这几个偏移是**跳板里的常量**，必须与 `src/hook/macos/inject_trampoline.cpp`
// 的汇编 `.equ ST_*` 一致，改一处就要改另一处。
inline constexpr std::size_t kInjectTrampolineResultHandleOffset = 0u;   // ST_RESULT
inline constexpr std::size_t kInjectTrampolineResultStatusOffset = 8u;   // ST_STATUS
inline constexpr std::size_t kInjectTrampolineResultEntrySpOffset = 16u; // ST_ENTRY_SP
inline constexpr std::size_t kInjectTrampolineResultCompletedOffset = 24u;  // ST_COMPLETED
inline constexpr std::size_t kInjectTrampolineResultSpan = 32u;

// 跳板跑完时写进完成戳字段的魔数（"DONE"）。Stage 2 读到它才算拿到有效结果；
// 只读到 0 表示线程还没执行到跳板——W9 §4.3 实测：对**阻塞在系统调用里**的线程
// 写 pc 是 latch 的，必须等它阻塞的那个系统调用返回才真正执行。
inline constexpr std::uint64_t kInjectTrampolineCompletionStamp = 0x4E45u;

// status 字段取值。0 只表示「跳板跑完、dlopen 被调过」，**不表示 dlopen 成功**：
// dlopen 失败返回 NULL，成功与否看 handle 字段。
inline constexpr std::uint64_t kInjectTrampolineStatusOk = 0u;
inline constexpr std::uint64_t kInjectTrampolineStatusMisalignedStack = 1u;
inline constexpr std::uint64_t kInjectTrampolineStatusMissingCallTarget = 2u;

// 跳板在存储里的位置。三个偏移都是**相对 storage 起点**的偏移，
// 调用方按它们把路径和结果区填到对应页。
struct TrampolineLayout {
    // 跳板代码起点（= kInjectTrampolineCodeOffset）。保留成字段是为了让调用方
    // 不必把常量再抄一遍，将来页布局变化也不用改调用方。
    std::size_t code{};
    // 路径字符串起始偏移（= kInjectTrampolinePathOffset）。
    std::size_t path{};
    // 结果区起始偏移（= kInjectTrampolineResultOffset）。
    std::size_t result{};
    // 写进 storage 的跳板字节数（代码 + 尾部数据槽，实测 384）。
    // 也就是 Stage 2 需要写进目标进程、并刷 i-cache 的长度。
    std::size_t code_size{};
};

struct BuildDlopenParams {
    // dlopen 在**目标进程**里的运行时地址（已加 ASLR slide，W6 §10.3）。
    // 必须非 0：为 0 时返回 false 并说明原因。
    //
    // 【为什么不用 `bl`】跳板用 `blr x8` 经 64 位槽间接调用，槽里放这个地址。
    // `bl` 的 imm26 只能编码 ±128 MiB；实测本机 `dlopen`（libsystem_kernel
    // 0x18fb1c000）与跳板页（0x1022e5570）相距 2264 MiB，是射程的 17.7 倍，
    // 根本编不出来。这一点与 Windows 侧 `AnomalyRemoteHijackStateSlot` 同理：
    // target 侧地址一律走可写槽，不烤进指令位移。
    std::uint64_t dlopen_address{};

    // dlopen 的 mode，默认 RTLD_NOW。做成字段而不是写死进跳板，是为了将来若需要
    // RTLD_LAZY 只改调用点，不必重新验证指令序列。非 RTLD_NOW 由调用方自行负责。
    std::int32_t dlopen_mode{kInjectTrampolineDlopenMode};

    // 动态库路径（UTF-8）。空串、含 NUL、或长度 >= 16 KiB 时返回 false。
    std::string dlopen_path;

    // 跳板跑完后要返回的地址：被劫持线程**原来的 pc**（即 `svc #0x80` 之后那条
    // 指令）。必须非 0——为 0 时跳板会 `br 0` 直接崩，所以这里当契约校验。
    //
    // 【为什么由调用方给】这个值由 Stage 2 在选好载体线程、读到 `__pc` 之后才知道，
    // 且必须在把代码页切成 R-X **之前**写进槽里（页一旦 R-X 就写不进去了）。
    std::uint64_t resume_address{};

    // 这块 48 KiB 在**目标进程**里的起始地址。数据槽里放的是绝对指针
    // （路径地址、结果区地址），所以必须是目标侧地址，不能用本地缓冲区地址。
    // 传 0 表示「就地构建并就地执行」——此时取 storage 自身地址（自检用）。
    std::uint64_t target_base_address{};

    // 目标镜像是否 arm64e。**这是调用方从目标 Mach-O 头读出来的事实，不是猜的**：
    // 本机 `hw.cpusubtype = 2` 恰是 CPU_SUBTYPE_ARM64E，所以绝不能拿本机 sysctl
    // 判断目标，必须看目标镜像的 cpusubtype（用本头的 ReadMachHeaderCpuSubtype）。
    // 为 true 时构建失败：arm64e 的桩尾是 `retab`，我们按普通 `ret` 语义设计的
    // 恢复路径无法伪造合法签名。
    bool target_is_arm64e{};
};

// 把跳板字节 + 路径 + 数据槽写进调用方给的存储。
//
// 成功返回 true 并填好 layout；失败返回 false 并在 error 里写明是哪条前置条件不满足。
// 不抛异常；失败时 storage 内容不保证有效，调用方不应使用。
//
// 前置条件（任一不满足即失败）：
//   · 编译目标为 arm64（`#if defined(__arm64__)`，见实现文件）
//   · `target_is_arm64e == false`
//   · `dlopen_address != 0`、`resume_address != 0`
//   · 路径非空、不含 NUL、长度 < 16 KiB
//   · `storage != nullptr` 且 `storage_size >= kInjectTrampolineTotalSize`
//   · `storage` 按 16 KiB 对齐。理由不是 `adr` 寻址（`adr` 是 PC 相对，整块搬走
//     也不失效，这正是 W9 放弃 `adrp`+`add` 的原因）；而是三段布局要按页做权限：
//     代码页要单独切成 R-X，页粒度保护要求区基址本身页对齐。
//
// 【调用顺序不可颠倒】Stage 2 必须在本函数返回后、把代码页切成 R-X **之前**
// 完成写入与（跨进程时的）写入下发。页一旦 R-X 就写不进 `resume_address` 了。
bool BuildDlopenTrampoline(const BuildDlopenParams& params, void* storage,
                           std::size_t storage_size, TrampolineLayout& layout,
                           std::string& error);

// 把已构建好的跳板代码段刷出 i-cache（`sys_icache_invalidate`）。
//
// 【为什么单独暴露、又为什么不够】跨进程场景里 `sys_icache_invalidate` 只作用于
// **本进程**的地址。若 Stage 2 在 agent 里造字节、再写进目标进程，agent 侧刷新对
// 目标无效；目标首次执行该页是否需要额外刷新，W6 §10.6 记为 UNKNOWN，必须活进程
// 实测。所以本函数只服务「本进程内构建并执行」的路径（例如 Stage 2 自检），
// 不假装解决跨进程问题。
void FlushInjectTrampolineCache(const void* code, std::size_t code_size) noexcept;

// 跳板代码区的只读视图，供测试和 Stage 2 校验字节用。
// 返回 W9 原型的 `_AnomalyInjectTrampolineBegin .. _AnomalyInjectTrampolineEnd`，
// 即从 `bti c` 到 7 个数据槽结尾的完整 384 字节。仅 arm64 有内容；
// 其它架构返回 nullptr 且 size_out = 0。
const std::uint8_t* InjectTrampolineTemplate(std::size_t& size_out) noexcept;

// 判断一个 cpu_subtype 是否是 arm64e 家族（含 CPU_SUBTYPE_ARM64E_X1）。
// 用 SDK 自己的 CPU_SUBTYPE_HAS_ARM64E 语义，不自己另立一套位判断。
[[nodiscard]] bool IsArm64eSubtype(std::uint32_t cpu_subtype) noexcept;

// 从一段 Mach-O 64 位头读 cpu_subtype。成功（magic 正确且 cputype 为 arm64）返回
// true 并写 out_subtype；否则返回 false。
//
// 【为什么需要它】arm64e 守卫必须是「读目标镜像头」的运行时检查，而不是假设。
// 有了这个纯函数，Stage 2 把 mach_vm_read 来的目标头部字节传进来即可判定；
// 单元测试也能用合成头直接覆盖 arm64 / arm64e 两条分支，不需要 root。
[[nodiscard]] bool ReadMachHeaderCpuSubtype(const void* header, std::size_t header_size,
                                            std::uint32_t& out_subtype) noexcept;

}  // namespace anomaly
