// macOS / arm64 的 dlopen 注入跳板构造器。纯函数：只造字节，不碰任何进程。
//
// 【跳板从哪来】就是 W9 在 `.local/w9/stub_arm64.s` 里写完并用真机跑通的那一份，
// 逐行搬过来，没有重新设计。W9 §4.4 的实测结论：560 字节帧、sp 逐字节保留、
// 0/28 通用寄存器 + 0/32 向量寄存器偏差。改这里的任何一条指令，都要重跑那份
// 自劫持自检，而不是只跑本文件的单元测试。
//
// 【为什么用文件作用域 __asm__ 而不是单独的 .s 文件】
//   根 CMakeLists.txt 的 `project(... LANGUAGES C CXX)` 没有启用 ASM，加 .s 需要改
//   根构建图，超出本模块的文件边界。文件作用域 __asm__ 让汇编**可读、可 review**，
//   且仍然由汇编器计算 `adr` 位移——比手抄 384 字节机器码可靠得多。实测该块在
//   `__TEXT,__text` 段内零重定位，即整块复制到任意地址都不失效，这正是 W9 §3.1
//   要求的「position-independent，用 adr 不用 adrp+add」。
//
// 【为什么符号是 .private_extern】
//   Core 的导出白名单只有 4 个 C ABI 符号（cmake/anomaly_core_exports.txt）。
//   跳板的起止/数据标签只在本译文单元内用，不能污染 dylib 符号表。
//
// 【为什么不用 thread_local / 函数内静态局部变量】
//   AGENTS.md：链接进 Core 的代码是手工映射映像，不能带 loader 管理的静态 TLS，
//   也不能有函数级动态初始化的局部静态。本文件没有任何静态状态。

#include "anomaly/inject_trampoline.hpp"

#include <mach/machine.h>
#include <mach-o/loader.h>

#include <cstring>

#if defined(__arm64__)
#include <libkern/OSCacheControl.h>
#endif

namespace anomaly {
namespace {

bool Fail(std::string& error, const char* reason) {
    error = reason;
    return false;
}

#if defined(__arm64__)

// 数据槽的字节数，只用于静态断言和 StoreSlot 的步长。
constexpr std::size_t kDataSlotCount = 7;
constexpr std::size_t kDataSlotBytes = 8;
constexpr std::size_t kDataBlockBytes = kDataSlotCount * kDataSlotBytes;

// 数据槽下标，顺序必须与下面汇编里 `Lstubdata` 的 7 个 .quad 一致。
enum SlotIndex : std::size_t {
    kSlotFn = 0,      // dlopen 在目标进程里的地址
    kSlotArg0 = 1,    // dlopen 的第 1 个参数：路径指针
    kSlotArg1 = 2,    // dlopen 的第 2 个参数：mode
    kSlotArg2 = 3,    // 未用（保留，跳板仍会把它装进 x2）
    kSlotArg3 = 4,    // 未用（保留，跳板仍会把它装进 x3）
    kSlotState = 5,   // 结果区指针
    kSlotResume = 6,  // 返回地址：被劫持线程原来的 pc
};

// W9 §3.2 的跳板，逐行原样。符号改名成 AnomalyInjectTrampoline* 以免与将来
// 其它注入模块的桩重名；除了名字和 `Lstubdata` 标签，指令序列一字未动。
//
// 进入方式：改写一个被挂起线程的 pc。它做五件事：
//   1. 保存所有它可能破坏的寄存器（x0-x17、x30、nzcv、q0-q7、q16-q31）
//   2. 从可写数据槽取参数（没有任何绝对地址烤进代码）
//   3. blr 到 dlopen
//   4. 精确恢复每一个保存过的寄存器
//   5. 从数据槽取回原 pc 并 br 回去
//
// REGISTER SAVE SET (AAPCS64)
//   自由：x19-x28、x29(fp)、v8-v15 低 64 位 —— 被调用者会保留，不用存
//   必须存：x0-x17、x30(lr)、nzcv、v0-v7、v16-v31
//   x18 是 Darwin 平台寄存器：本桩从不写它，所以不留槽，也不能拿来当暂存。
//
// 唯一要牺牲的寄存器
//   arm64 的 `ret` 不从栈上弹返回地址，目标必须来自寄存器，所以恰好要牺牲一个。
//   用 x16(IP0)：AAPCS64 把它定为链接器暂存寄存器；而在本桩唯一被使用的
//   `svc #0x80` 边界上，x16 装的是系统调用号，内核已经消费掉了。
//
// 栈
//   FRAME 是 16 的倍数，且本桩从不重新对齐 sp：它把载体线程的 sp 原样保留。
//   sp 未对齐时报 status=1，而不是在 dlopen 深处炸掉、让原因不可见。
//
// PAC
//   本桩从不伪造也不签 lr。带 `pacibsp` 序言的被调用者会在自己的帧里给我们这个
//   未签名的 lr 签名，再用自己的 `retab` 返回到 `blr` 的下一条指令。本桩从不经过
//   `retaa`/`retab` 返回，所以永远不会造出一个签过名的指针。
__asm__(
    "    .text\n"
    "    .p2align 2\n"
    "    .private_extern _AnomalyInjectTrampolineBegin\n"
    "    .globl _AnomalyInjectTrampolineBegin\n"
    "_AnomalyInjectTrampolineBegin:\n"
    "    bti  c\n"
    "    sub  sp, sp, #560\n"
    "\n"
    "    // ── 1. save ────────────────────────────────────────────────\n"
    "    stp  x0,  x1,  [sp, #0]\n"
    "    stp  x2,  x3,  [sp, #16]\n"
    "    stp  x4,  x5,  [sp, #32]\n"
    "    stp  x6,  x7,  [sp, #48]\n"
    "    stp  x8,  x9,  [sp, #64]\n"
    "    stp  x10, x11, [sp, #80]\n"
    "    stp  x12, x13, [sp, #96]\n"
    "    stp  x14, x15, [sp, #112]\n"
    "    stp  x16, x17, [sp, #128]\n"
    "    stp  x18, x30, [sp, #144]\n"
    "    mrs  x16, nzcv\n"
    "    str  x16, [sp, #160]\n"
    "    stp  q0,  q1,  [sp, #176]\n"
    "    stp  q2,  q3,  [sp, #208]\n"
    "    stp  q4,  q5,  [sp, #240]\n"
    "    stp  q6,  q7,  [sp, #272]\n"
    "    stp  q16, q17, [sp, #304]\n"
    "    stp  q18, q19, [sp, #336]\n"
    "    stp  q20, q21, [sp, #368]\n"
    "    stp  q22, q23, [sp, #400]\n"
    "    stp  q24, q25, [sp, #432]\n"
    "    stp  q26, q27, [sp, #464]\n"
    "    stp  q28, q29, [sp, #496]\n"
    "    stp  q30, q31, [sp, #528]\n"
    "\n"
    "    // ── 2. arguments from the patched slots ────────────────────\n"
    "    // adr，不是 adrp+add：adrp 把「页增量」和「页内偏移」分开编码，页内偏移\n"
    "    // 在汇编期就定死了，把整块复制到页内偏移不同的地址会静默错位\n"
    "    // （W9 实测：x9 读成 0，接着 str 在 0x10 触发 Data Abort）。\n"
    "    adr  x16, Lstubdata\n"
    "    ldr  x9, [x16, #40]\n"
    "    mov  x10, sp\n"
    "    str  x10, [x9, #16]\n"
    "\n"
    "    // sp 只校验、不修复：未对齐会变成可见的 status，而不是被调用者里的崩溃。\n"
    "    mov  x11, sp\n"
    "    and  x11, x11, #15\n"
    "    cbnz x11, Lskip_align\n"
    "\n"
    "    ldr  x8, [x16, #0]\n"
    "    cbz  x8, Lskip_null\n"
    "\n"
    "    // ── 3. call ────────────────────────────────────────────────\n"
    "    ldp  x0, x1, [x16, #8]\n"
    "    ldp  x2, x3, [x16, #24]\n"
    "    blr  x8\n"
    "\n"
    "    // ── 4. publish the outcome ─────────────────────────────────\n"
    "    // 结果区指针必须重新装：x9 是调用者保存寄存器，整个调用期间被 dlopen 占用。\n"
    "    adr  x16, Lstubdata\n"
    "    ldr  x9, [x16, #40]\n"
    "    str  x0, [x9, #0]\n"
    "    mov  x10, #0x4E45\n"
    "    str  x10, [x9, #24]\n"
    "    b    Lrestore\n"
    "\n"
    "Lskip_align:\n"
    "    mov  x10, #1\n"
    "    str  x10, [x9, #8]\n"
    "    mov  x10, #0x4E45\n"
    "    str  x10, [x9, #24]\n"
    "    b    Lrestore\n"
    "\n"
    "Lskip_null:\n"
    "    mov  x10, #2\n"
    "    str  x10, [x9, #8]\n"
    "    mov  x10, #0x4E45\n"
    "    str  x10, [x9, #24]\n"
    "    b    Lrestore\n"
    "\n"
    "Lrestore:\n"
    "    // ── 5. exact restore ───────────────────────────────────────\n"
    "    ldp  q30, q31, [sp, #528]\n"
    "    ldp  q28, q29, [sp, #496]\n"
    "    ldp  q26, q27, [sp, #464]\n"
    "    ldp  q24, q25, [sp, #432]\n"
    "    ldp  q22, q23, [sp, #400]\n"
    "    ldp  q20, q21, [sp, #368]\n"
    "    ldp  q18, q19, [sp, #336]\n"
    "    ldp  q16, q17, [sp, #304]\n"
    "    ldp  q6,  q7,  [sp, #272]\n"
    "    ldp  q4,  q5,  [sp, #240]\n"
    "    ldp  q2,  q3,  [sp, #208]\n"
    "    ldp  q0,  q1,  [sp, #176]\n"
    "    ldr  x10, [sp, #160]\n"
    "    msr  nzcv, x10\n"
    "    ldp  x18, x30, [sp, #144]\n"
    "    ldp  x0,  x1,  [sp, #0]\n"
    "    ldp  x2,  x3,  [sp, #16]\n"
    "    ldp  x4,  x5,  [sp, #32]\n"
    "    ldp  x6,  x7,  [sp, #48]\n"
    "    ldp  x8,  x9,  [sp, #64]\n"
    "    ldp  x10, x11, [sp, #80]\n"
    "    ldp  x12, x13, [sp, #96]\n"
    "    ldp  x14, x15, [sp, #112]\n"
    "    ldr  x17, [sp, #136]\n"
    "\n"
    "    // x16 是分支目标，最后才装，此时其它寄存器都已回到载体值。\n"
    "    // 它是 arm64 跳板唯一无法恢复的寄存器。\n"
    "    add  sp, sp, #560\n"
    "    adr  x16, Lstubdata\n"
    "    ldr  x16, [x16, #48]\n"
    "    br   x16\n"
    "\n"
    "    .p2align 3\n"
    // Lstubdata 是**本地**标签：三条 `adr` 都指向它，必须在汇编期就解析成
    // 同一条指令内的位移。换成全局符号就解析不了、只剩重定位，而 `adr` 没有
    // 对应重定位类型，汇编器会直接报 unknown fixup kind。下面再用
    // _AnomalyInjectTrampolineData 给同一地址起一个全局别名，供 C++ 侧算偏移。
    "Lstubdata:\n"
    "    .private_extern _AnomalyInjectTrampolineData\n"
    "    .globl _AnomalyInjectTrampolineData\n"
    "_AnomalyInjectTrampolineData:\n"
    "    .quad 0\n"
    "    .quad 0\n"
    "    .quad 0\n"
    "    .quad 0\n"
    "    .quad 0\n"
    "    .quad 0\n"
    "    .quad 0\n"
    "    .private_extern _AnomalyInjectTrampolineEnd\n"
    "    .globl _AnomalyInjectTrampolineEnd\n"
    "_AnomalyInjectTrampolineEnd:\n"
    "    .subsections_via_symbols\n");

extern "C" {
extern const std::uint8_t AnomalyInjectTrampolineBegin[];
extern const std::uint8_t AnomalyInjectTrampolineData[];
extern const std::uint8_t AnomalyInjectTrampolineEnd[];
}

// 用整数地址相减，不用指针相减：这两个符号在 C++ 眼里是各自独立的数组对象，
// 对它们做指针相减严格来说是 UB，编译器有权做假设。转成 uintptr_t 再减是定义良好的。
std::size_t CodeSize() noexcept {
    return reinterpret_cast<std::uintptr_t>(AnomalyInjectTrampolineEnd) -
           reinterpret_cast<std::uintptr_t>(AnomalyInjectTrampolineBegin);
}

std::size_t DataOffset() noexcept {
    return reinterpret_cast<std::uintptr_t>(AnomalyInjectTrampolineData) -
           reinterpret_cast<std::uintptr_t>(AnomalyInjectTrampolineBegin);
}

// 编译期断掉「汇编布局」与「本文件槽下标假设」脱节的可能：
// 数据块必须是 7 个 8 字节槽，且必须正好落在代码块尾部。
static_assert(kDataBlockBytes == 56, "trampoline data block must be 7 x 8 bytes");

// 把一个 64 位值写进 storage 的某个数据槽。
void StoreSlot(std::uint8_t* base, std::size_t data_offset, SlotIndex slot,
               std::uint64_t value) noexcept {
    std::uint8_t* destination =
        base + data_offset + static_cast<std::size_t>(slot) * kDataSlotBytes;
    std::memcpy(destination, &value, sizeof(value));
}

#endif  // __arm64__

}  // namespace

bool IsArm64eSubtype(std::uint32_t cpu_subtype) noexcept {
    // 与 SDK `CPU_SUBTYPE_HAS_ARM64E` 同样的判定：先剥掉 cpusubtype 高 8 位的
    // 特性标志（CPU_SUBTYPE_MASK = 0xff000000），再比基础子类型。
    // 注意本机 `hw.cpusubtype = 2` 就是 CPU_SUBTYPE_ARM64E，所以这个值只能来自
    // **目标镜像的 Mach-O 头**，不能用本机 sysctl 代替。
    const std::uint32_t base = cpu_subtype & ~static_cast<std::uint32_t>(CPU_SUBTYPE_MASK);
    if (base == static_cast<std::uint32_t>(CPU_SUBTYPE_ARM64E)) return true;
#if defined(CPU_SUBTYPE_ARM64E_X1)
    if (base == static_cast<std::uint32_t>(CPU_SUBTYPE_ARM64E_X1)) return true;
#endif
    return false;
}

bool ReadMachHeaderCpuSubtype(const void* header, std::size_t header_size,
                              std::uint32_t& out_subtype) noexcept {
    if (header == nullptr || header_size < sizeof(mach_header_64)) return false;
    mach_header_64 parsed{};
    std::memcpy(&parsed, header, sizeof(parsed));
    if (parsed.magic != MH_MAGIC_64) return false;
    if (parsed.cputype != CPU_TYPE_ARM64) return false;
    out_subtype = static_cast<std::uint32_t>(parsed.cpusubtype);
    return true;
}

const std::uint8_t* InjectTrampolineTemplate(std::size_t& size_out) noexcept {
#if defined(__arm64__)
    size_out = CodeSize();
    return AnomalyInjectTrampolineBegin;
#else
    size_out = 0;
    return nullptr;
#endif
}

void FlushInjectTrampolineCache(const void* code, std::size_t code_size) noexcept {
    if (code == nullptr || code_size == 0) return;
#if defined(__arm64__)
    // sys_icache_invalidate 是「本进程」的：它只对当前进程地址空间里的这段代码
    // 生效。跨进程场景见头文件说明，这里不假装能替目标进程刷新。
    sys_icache_invalidate(const_cast<void*>(code), code_size);
#else
    static_cast<void>(code);
    static_cast<void>(code_size);
#endif
}

bool BuildDlopenTrampoline(const BuildDlopenParams& params, void* storage,
                           std::size_t storage_size, TrampolineLayout& layout,
                           std::string& error) {
    error.clear();
    layout = TrampolineLayout{};

#if !defined(__arm64__)
    // 显式守卫第一层：编译目标必须是 arm64。跳板里的 `ret`/`br` 语义、寄存器
    // 保存集合、16 字节帧都是 arm64 的；换个架构编出来的字节没有意义。
    static_cast<void>(params);
    static_cast<void>(storage);
    static_cast<void>(storage_size);
    return Fail(error,
                "inject trampoline: this build is not arm64; the trampoline encoding is arm64-only");
#else
    // 守卫第二层：arm64e 必须被拒绝，不能靠「目标应该不是 arm64e」的假设。
    // arm64e 的系统调用桩尾是 `retab`（d65f0fff），会用 PAC 校验返回地址；
    // 我们伪造的 pc/lr 没有合法签名，必然在返回到桩时 fault。
    if (params.target_is_arm64e) {
        return Fail(error,
                    "inject trampoline: target image is arm64e; its syscall stubs end in "
                    "retab (d65f0fff) and authenticating our unsigned pc/lr will fault");
    }

    if (params.dlopen_address == 0) {
        return Fail(error,
                    "inject trampoline: dlopen_address is 0; the target-resolved dlopen "
                    "address must be patched into the call slot before the page is executable");
    }
    if (params.resume_address == 0) {
        return Fail(error,
                    "inject trampoline: resume_address is 0; the trampoline would branch to "
                    "address 0 after restoring registers");
    }
    if (params.dlopen_path.empty()) {
        return Fail(error, "inject trampoline: dlopen_path is empty");
    }
    if (params.dlopen_path.size() >= kInjectTrampolinePageSize) {
        return Fail(error,
                    "inject trampoline: dlopen_path does not fit one 16 KiB page with its "
                    "terminating NUL");
    }
    if (params.dlopen_path.find('\0') != std::string::npos) {
        return Fail(error,
                    "inject trampoline: dlopen_path contains an embedded NUL; the target would "
                    "dlopen a truncated path");
    }
    if (storage == nullptr) {
        return Fail(error, "inject trampoline: storage is null");
    }
    if (storage_size < kInjectTrampolineTotalSize) {
        return Fail(error,
                    "inject trampoline: storage is smaller than the 3 x 16 KiB page layout");
    }

    // 有效基址：给了目标地址就用它（此时 storage 只是本地暂存缓冲，对齐无所谓），
    // 否则表示就地构建执行，基址就是 storage 本身。
    const std::uint64_t target_base =
        params.target_base_address != 0
            ? params.target_base_address
            : static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(storage));
    if ((target_base % kInjectTrampolinePageSize) != 0) {
        return Fail(error,
                    "inject trampoline: trampoline base is not 16 KiB aligned; Stage 2 must "
                    "protect the code page separately from the data pages");
    }

    auto* bytes = static_cast<std::uint8_t*>(storage);
    std::memset(bytes, 0, kInjectTrampolineTotalSize);

    const std::size_t code_size = CodeSize();
    const std::size_t data_offset = DataOffset();
    if (code_size == 0 || data_offset + kDataBlockBytes != code_size) {
        return Fail(error,
                    "inject trampoline: assembled blob layout is inconsistent (data slots are "
                    "not at the tail of the code block)");
    }

    std::memcpy(bytes + kInjectTrampolineCodeOffset, AnomalyInjectTrampolineBegin, code_size);

    const std::size_t path_offset = kInjectTrampolinePathOffset;
    std::memcpy(bytes + path_offset, params.dlopen_path.c_str(), params.dlopen_path.size() + 1);

    const std::uint64_t path_address = target_base + path_offset;
    const std::uint64_t state_address = target_base + kInjectTrampolineResultOffset;

    StoreSlot(bytes, data_offset, kSlotFn, params.dlopen_address);
    StoreSlot(bytes, data_offset, kSlotArg0, path_address);
    StoreSlot(bytes, data_offset, kSlotArg1,
              static_cast<std::uint64_t>(static_cast<std::uint32_t>(params.dlopen_mode)));
    StoreSlot(bytes, data_offset, kSlotArg2, 0);
    StoreSlot(bytes, data_offset, kSlotArg3, 0);
    StoreSlot(bytes, data_offset, kSlotState, state_address);
    StoreSlot(bytes, data_offset, kSlotResume, params.resume_address);

    // 写完全部字节后刷一次 i-cache。跨进程时这次刷新只作用于本进程的暂存缓冲，
    // 对目标无效（W6 §10.6 记为 UNKNOWN）；本函数保证的是「本进程构建并执行」
    // 这条路径的缓存一致性。
    FlushInjectTrampolineCache(bytes + kInjectTrampolineCodeOffset, code_size);

    layout.code = kInjectTrampolineCodeOffset;
    layout.path = path_offset;
    layout.result = kInjectTrampolineResultOffset;
    layout.code_size = code_size;
    return true;
#endif
}

}  // namespace anomaly
