// macOS / arm64 的 HookBackend 实现，用来替代 minhook_backend.cpp。
//
// 【为什么要自己写 trampoline 而不直接用 Dobby】
//   Dobby 确实是 macOS 上更主流的 ARM64 inline hook 库，但它是新引入的第三方依赖。
//   AGENTS.md 禁止引入项目里没有的库，而本仓库当前只带 MinHook（Windows 专用）。
//   在「不新增依赖」和「SIP 环境可用」两个约束下，唯一可行的路线是用系统头文件
//   实现一份最小 trampoline，只覆盖本项目实际需要的语义：
//     · 入口指令级覆盖（arm64 固定 4 字节指令，改写天然原子）
//     · 通过 mach_vm_protect 切 RW→RX（SIP 不影响本进程对自己可写映射的改权限）
//     · 不依赖 PAC 签名：目标是 ad-hoc 签名的游戏，不是 arm64e 二进制
//
// 【与 MinHook 的语义对齐】
//   MinHook 的 Create 只准备（改字节、写跳板），Enable 才真正生效。
//   本实现保持同样的两段式，HookManager 的 Create → Enable 无需任何改动。
//
// 【为什么不用 thread_local / 函数内局部静态】
//   AGENTS.md 规定链接进 anomaly_core 的代码禁止这两者（Core 是手工映射的映像，
//   没有 loader 管理的 TLS 槽）。本文件只用文件作用域静态和显式互斥。

#include "anomaly/hook_manager.hpp"

#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <sys/mman.h>
#include <unistd.h>

#include <array>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <unordered_map>

namespace anomaly {
namespace {

// ── ARM64 指令常量 ────────────────────────────────────────────────
constexpr std::uint32_t kInstrNop = 0xD503201F;
// br x16：x16 是 IP0，ABI 允许被调用者随意破坏的暂存寄存器，
// 也是编译器/链接器为长跳转保留的寄存器，目标函数不会假设它跨调用保持。
constexpr std::uint32_t kInstrBrX16 = 0xD61F0200;
// ldr x16, #8 ; br x16：跳过紧随其后的 8 字节绝对地址跳过去。
constexpr std::uint32_t kInstrLdrX16Pc8 = 0x58000050;
// bti c：分支目标标识，供未来启用 BTI 的 CPU/内核识别合法间接跳转入口。
constexpr std::uint32_t kInstrBtiC = 0xD503245F;

// 覆盖写入目标入口的字节数。16 字节 = 2 条指令 + 1 个绝对地址，
// 整块一次写入，避免其它线程看到半条跳板。
constexpr std::size_t kPatchSize = 16;
// 中转区/gateway 与跳板/trampoline 的映射容量。
constexpr std::size_t kGatewayCapacity = 128;
constexpr std::size_t kTrampolineCapacity = 256;
// 跳板里最多搬迁多少字节的原指令（含被覆盖区域及必要时补齐完整指令）。
constexpr std::size_t kMaxRelocatedBytes = 32;

// ── 映射与权限 ────────────────────────────────────────────────────

// 分配一块本进程内的可执行/可写匿名映射。
// exec=false 时给 RW，写完再切 RX；exec=true 时直接 RX。
void* AllocateMapping(std::size_t size, bool executable) {
    const std::size_t page = static_cast<std::size_t>(getpagesize());
    const std::size_t rounded = (size + page - 1) / page * page;
    const int protection = executable ? (PROT_READ | PROT_EXEC) : (PROT_READ | PROT_WRITE);
    void* memory = mmap(nullptr, rounded, protection, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    return memory == MAP_FAILED ? nullptr : memory;
}

void ReleaseMapping(void* address, std::size_t size) noexcept {
    if (address == nullptr) return;
    munmap(address, (size + static_cast<std::size_t>(getpagesize()) - 1) /
                        static_cast<std::size_t>(getpagesize()) *
                        static_cast<std::size_t>(getpagesize()));
}

// 改本进程一段映射的权限。SIP 只限制对**其它**进程和系统映像的修改；
// 本进程自己 mmap 出来的匿名页可自由改权限，不需要 task_for_pid。
bool ProtectMemory(void* address, std::size_t size, int protection) noexcept {
    const std::uintptr_t page = static_cast<std::uintptr_t>(getpagesize());
    const std::uintptr_t begin = reinterpret_cast<std::uintptr_t>(address) & ~(page - 1);
    const std::uintptr_t end =
        (reinterpret_cast<std::uintptr_t>(address) + size + page - 1) & ~(page - 1);
    return mach_vm_protect(
               mach_task_self(), static_cast<mach_vm_address_t>(begin),
               static_cast<mach_vm_size_t>(end - begin), FALSE,
               static_cast<vm_prot_t>(protection)) == KERN_SUCCESS;
}

// 把一段已映射的代码页变成可写。
// 【为什么必须带 VM_PROT_COPY】dylib 的 __TEXT 是文件映射，直接加 WRITE 会
// 被内核拒绝（KERN_PROTECTION_FAILURE）。带 COPY 表示「先做私有化拷贝，
// 再在这份私有副本上改」，这样不会污染磁盘上的文件、也不影响其它进程。
// 私有化成功后原页变成匿名副本，再切回 RX 即可安全执行。
bool MakeCodeWritable(void* address, std::size_t size) noexcept {
    const std::uintptr_t page = static_cast<std::uintptr_t>(getpagesize());
    const std::uintptr_t begin = reinterpret_cast<std::uintptr_t>(address) & ~(page - 1);
    const std::uintptr_t end =
        (reinterpret_cast<std::uintptr_t>(address) + size + page - 1) & ~(page - 1);
    return mach_vm_protect(
               mach_task_self(), static_cast<mach_vm_address_t>(begin),
               static_cast<mach_vm_size_t>(end - begin), FALSE,
               VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) == KERN_SUCCESS;
}

// 写代码必须先切 RW→写→切回 RX（W^X）。作用域结束自动还原成 RX，
// 这样即使中途某条路径失败，也不会把目标函数所在页留在可写状态。
class ScopedWritableCode final {
public:
    ScopedWritableCode(void* address, std::size_t size) noexcept
        : address_(address), size_(size), writable_(MakeCodeWritable(address, size)) {}
    ~ScopedWritableCode() {
        if (writable_) static_cast<void>(ProtectMemory(address_, size_, PROT_READ | PROT_EXEC));
    }
    ScopedWritableCode(const ScopedWritableCode&) = delete;
    ScopedWritableCode& operator=(const ScopedWritableCode&) = delete;

    [[nodiscard]] bool writable() const noexcept { return writable_; }

private:
    void* address_{};
    std::size_t size_{};
    bool writable_{};
};

// 目标地址必须完全落在一段带 VM_PROT_EXECUTE 的映射里。
// 否则读写会直接触发 EXC_BAD_ACCESS —— 那会弄崩游戏进程。
bool IsExecutableRange(const void* address, std::size_t size) noexcept {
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
    if ((info.protection & VM_PROT_EXECUTE) == 0) return false;
    const auto begin = reinterpret_cast<std::uintptr_t>(address);
    const auto region_begin = static_cast<std::uintptr_t>(region);
    return begin >= region_begin && begin + size <= region_begin + region_size;
}

// 查询一段地址所在映射的「最大可设权限」。
// 【为什么必须先查】macOS 主可执行映像的 __TEXT 段 maxprot 固定为 0x5（RX），
// 内核不允许把它抬到可写；直接 mach_vm_protect 加 WRITE 不会返回错误码，
// 而是让**调用线程**当场 Bus error（实测 kr 返回 2 后进程即崩）。
// 所以必须先用 maxprot 判断能不能私有化，宁可 Create 返回 false，
// 也不能把游戏弄崩。dylib 的 __TEXT 由 dyld 载入时放宽到 maxprot=0x7，可写。
bool IsPatchable(const void* address, std::size_t size) noexcept {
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

// ── 指令搬迁 ──────────────────────────────────────────────────────
//
// 跳板要执行被覆盖的原指令，然后跳回 target + kPatchSize。
// 难点在于原指令里如果有 PC 相对寻址（adrp / adr / b / bl / ldr 字面量），
// 搬到新地址后算出来的目标就错了。本项目只覆盖「函数入口」这一种场景，
// 所以按入口序言的常见形态做定向处理，遇到不能安全搬迁的形态明确失败 ——
// hook 不上是可控的，写出会崩的跳板不是。

enum class RelocateStatus {
    Ok,
    // 入口不是受支持的形态（例如一上来就是 PC 相对分支）。
    UnsupportedInstruction,
};

// 解析 adrp 的立即数：immhi(23:5) | immlo(30:29)，结果以 4KB 页为单位。
std::int64_t DecodeAdrpOffset(std::uint32_t instruction) noexcept {
    const std::int64_t immlo = (instruction >> 29) & 0x3;
    const std::int64_t immhi = (instruction >> 5) & 0x7FFFF;
    const std::int64_t pages = (immhi << 2) | immlo;
    // 21 位有符号，符号扩展后左移 12 位才是字节偏移。
    const std::int64_t signed_pages = (pages << 43) >> 43;
    return signed_pages << 12;
}

std::uint32_t EncodeAdrp(std::uint32_t reg, std::int64_t page_offset) noexcept {
    const std::uint32_t rd = reg & 0x1F;
    const std::int64_t pages = page_offset >> 12;
    const std::uint32_t immlo = static_cast<std::uint32_t>(pages & 0x3);
    const std::uint32_t immhi = static_cast<std::uint32_t>((pages >> 2) & 0x7FFFF);
    return 0x90000000u | (immlo << 29) | (immhi << 5) | rd;
}

// adrp 掩码：0x9F000000 比较 op 位。
bool IsAdrp(std::uint32_t instruction) noexcept {
    return (instruction & 0x9F000000u) == 0x90000000u;
}

// 所有以 1xx 开头、操作数含 imm26 的无条件分支（b/bl）。
bool IsBranchImmediate26(std::uint32_t instruction) noexcept {
    return (instruction & 0xFC000000u) == 0x14000000u;
}

// 有条件分支/比较分支/cbz/tbz 等，全部是 PC 相对，搬迁后必须就地保留原语义，
// 在本场景里一律不搬迁（它们极少出现在函数最开头）。
bool IsPcRelativeOther(std::uint32_t instruction) noexcept {
    // b.cond: 0101010_0
    if ((instruction & 0xFF000010u) == 0x54000000u) return true;
    // cbz/cbnz: x1x1010_0
    if ((instruction & 0x7E000000u) == 0x34000000u) return true;
    // tbz/tbnz: x011011_0
    if ((instruction & 0x7E000000u) == 0x36000000u) return true;
    // adr: x0010000_0
    if ((instruction & 0x9F000000u) == 0x10000000u) return true;
    // ldr 字面量: x0110001_x / x0111000_x
    if ((instruction & 0x3B000000u) == 0x18000000u) return true;
    return false;
}

struct RelocatedCode {
    std::array<std::uint32_t, kMaxRelocatedBytes / 4> words{};
    std::size_t count{};
};

// 把 target 开头 kPatchSize 字节内的完整指令搬到跳板，重定位 adrp。
// relocated_base 是这些指令在跳板里的**实际**起始地址：adrp 的新立即数
// 必须按它重算，所以这个函数必须在 mmap 之后、拿到真实地址才能调用。
// 返回搬迁好的指令序列；status 表示这一步是否可安全完成。
RelocatedCode RelocateEntry(
    const std::uint8_t* target, const std::array<std::uint8_t, kPatchSize>& saved,
    std::uint64_t relocated_base, RelocateStatus& status) noexcept {
    RelocatedCode code;
    const auto original_address = reinterpret_cast<std::uint64_t>(target);
    std::size_t offset = 0;

    // 只搬迁覆盖区内的指令；覆盖区边界一定与指令边界对齐（kPatchSize=16 是 4 的倍数）。
    while (offset < kPatchSize) {
        std::uint32_t instruction = 0;
        std::memcpy(&instruction, saved.data() + offset, sizeof(instruction));

        if (IsBranchImmediate26(instruction) || IsPcRelativeOther(instruction)) {
            // 分支类指令在函数入口出现时，搬迁会改变目标。
            // 这不是我们应该「猜」的情况，直接拒绝，让上层拿不到 original。
            status = RelocateStatus::UnsupportedInstruction;
            return code;
        }
        if (IsAdrp(instruction)) {
            // adrp 的原值是「原地址的页 + 偏移」，搬到跳板后必须重算，
            // 否则它指向的页会整体错位，后续 ldr 会读到无效地址。
            const std::int64_t page_offset = DecodeAdrpOffset(instruction);
            const std::uint64_t page_target =
                (original_address & ~std::uint64_t{0xFFF}) + static_cast<std::uint64_t>(page_offset);
            const std::uint64_t new_address = relocated_base + offset;
            const std::int64_t new_page_offset =
                static_cast<std::int64_t>(page_target - (new_address & ~std::uint64_t{0xFFF}));
            const std::uint32_t rd = instruction & 0x1F;
            code.words[code.count++] = EncodeAdrp(rd, new_page_offset);
            offset += 4;
            continue;
        }
        code.words[code.count++] = instruction;
        offset += 4;
    }
    status = RelocateStatus::Ok;
    return code;
}

struct HookEntry {
    void* target{};
    void* detour{};
    void* original{};
    // 我们分配的 gateway（RX），目标入口的 16 字节远跳板跳到它。
    void* gateway{};
    std::array<std::uint8_t, kPatchSize> saved{};
    bool created{};
    bool enabled{};
};

class Arm64HookBackend final : public HookBackend {
public:
    Arm64HookBackend() = default;
    ~Arm64HookBackend() override { Uninitialize(); }

    bool Initialize() noexcept override {
        std::scoped_lock lock(mutex_);
        initialized_ = true;
        return true;
    }

    void Uninitialize() noexcept override {
        std::scoped_lock lock(mutex_);
        for (auto& [target, entry] : hooks_) {
            if (entry.enabled) static_cast<void>(DisableEntry(entry));
        }
        for (auto& [target, entry] : hooks_) ReleaseEntry(entry);
        hooks_.clear();
        initialized_ = false;
    }

    bool Create(void* target, void* detour, void** original) noexcept override {
        if (target == nullptr || detour == nullptr || original == nullptr) return false;
        *original = nullptr;
        std::scoped_lock lock(mutex_);
        if (!initialized_ || hooks_.contains(target)) return false;
        if (!IsExecutableRange(target, kPatchSize)) return false;
        // 主可执行映像的 __TEXT 不可私有化（maxprot=0x5），对它加写权限会让
        // 调用线程当场 Bus error。先确认可写再往下走，失败只是返回 false。
        if (!IsPatchable(target, kPatchSize)) return false;

        HookEntry entry;
        entry.target = target;
        entry.detour = detour;
        std::memcpy(entry.saved.data(), target, kPatchSize);

        entry.gateway = BuildGateway(detour);
        if (entry.gateway == nullptr) return false;

        entry.original = BuildTrampoline(target, entry.saved);
        if (entry.original == nullptr) {
            ReleaseMapping(entry.gateway, kGatewayCapacity);
            return false;
        }

        entry.created = true;
        hooks_.emplace(target, entry);
        *original = entry.original;
        return true;
    }

    bool Enable(void* target) noexcept override {
        std::scoped_lock lock(mutex_);
        const auto found = hooks_.find(target);
        if (found == hooks_.end() || !found->second.created) return false;
        return EnableEntry(found->second);
    }

    bool Disable(void* target) noexcept override {
        std::scoped_lock lock(mutex_);
        const auto found = hooks_.find(target);
        if (found == hooks_.end()) return false;
        return DisableEntry(found->second);
    }

    bool Remove(void* target) noexcept override {
        std::scoped_lock lock(mutex_);
        const auto found = hooks_.find(target);
        if (found == hooks_.end()) return false;
        if (found->second.enabled && !DisableEntry(found->second)) return false;
        ReleaseEntry(found->second);
        hooks_.erase(found);
        return true;
    }

private:
    // gateway：bti c ; ldr x16,#8 ; br x16 ; <detour 绝对地址>
    // bti c 让这块新映射在启用 BTI 的 CPU 上也是一个合法间接跳转目标。
    static void* BuildGateway(void* detour) {
        void* gateway = AllocateMapping(kGatewayCapacity, false);
        if (gateway == nullptr) return nullptr;
        const std::array<std::uint32_t, 3> code{kInstrBtiC, kInstrLdrX16Pc8, kInstrBrX16};
        const std::uint64_t destination = reinterpret_cast<std::uint64_t>(detour);
        {
            ScopedWritableCode guard(gateway, kGatewayCapacity);
            if (!guard.writable()) {
                ReleaseMapping(gateway, kGatewayCapacity);
                return nullptr;
            }
            auto* bytes = static_cast<std::uint8_t*>(gateway);
            std::memcpy(bytes, code.data(), sizeof(code));
            std::memcpy(bytes + sizeof(code), &destination, sizeof(destination));
        }
        return gateway;
    }

    // 跳板：[搬过来的原指令][ldr x16,#8 ; br x16 ; <target+kPatchSize>]
    // detour 的写法是「调 original(...) 之后再决定是否转调」，所以跳板必须
    // 先补完被覆盖的原指令、再回到原函数继续执行，否则缺掉的序言会让栈帧错乱。
    static void* BuildTrampoline(
        const void* target, const std::array<std::uint8_t, kPatchSize>& saved) {
        // 必须先拿到跳板的真实地址，adrp 重定位要按它算新的页偏移。
        void* trampoline = AllocateMapping(kTrampolineCapacity, false);
        if (trampoline == nullptr) return nullptr;

        RelocateStatus status = RelocateStatus::UnsupportedInstruction;
        const RelocatedCode relocated = RelocateEntry(
            static_cast<const std::uint8_t*>(target), saved,
            reinterpret_cast<std::uint64_t>(trampoline), status);
        if (status != RelocateStatus::Ok || relocated.count == 0) {
            ReleaseMapping(trampoline, kTrampolineCapacity);
            return nullptr;
        }

        // 布局：原指令 + ldr/br/地址槽。地址槽必须 8 字节对齐，
        // 因为 ldr x16,#8 是按 PC 起算的固定偏移取 64 位绝对地址。
        const std::size_t instruction_bytes = relocated.count * 4;
        const std::size_t jump_offset = (instruction_bytes + 7) / 8 * 8;
        const std::size_t address_offset = jump_offset + 8;
        const std::size_t total = address_offset + 8;
        if (total > kTrampolineCapacity) {
            ReleaseMapping(trampoline, kTrampolineCapacity);
            return nullptr;
        }

        const std::uint64_t resume = reinterpret_cast<std::uint64_t>(
            static_cast<std::uint8_t*>(const_cast<void*>(target)) + kPatchSize);
        {
            ScopedWritableCode guard(trampoline, kTrampolineCapacity);
            if (!guard.writable()) {
                ReleaseMapping(trampoline, kTrampolineCapacity);
                return nullptr;
            }
            auto* bytes = static_cast<std::uint8_t*>(trampoline);
            std::memcpy(bytes, relocated.words.data(), instruction_bytes);
            // 对齐填充用 NOP，避免落到未初始化的零字节上（0x00000000 不是合法指令）。
            for (std::size_t pad = instruction_bytes; pad < jump_offset; pad += 4) {
                const std::uint32_t nop = kInstrNop;
                std::memcpy(bytes + pad, &nop, sizeof(nop));
            }
            const std::array<std::uint32_t, 2> jump{kInstrLdrX16Pc8, kInstrBrX16};
            std::memcpy(bytes + jump_offset, jump.data(), sizeof(jump));
            std::memcpy(bytes + address_offset, &resume, sizeof(resume));
        }
        return trampoline;
    }

    // 把目标入口改写成「ldr x16,#8 ; br x16 ; <gateway 绝对地址>」。
    // 用寄存器间接跳转而不是 b，因为 dylib 与主映像的距离可能超出
    // arm64 b 指令的 ±128MB 射程（实测本机 dylib 距主映像数百 MB）。
    bool EnableEntry(HookEntry& entry) noexcept {
        if (entry.enabled) return true;
        std::array<std::uint8_t, kPatchSize> patch{};
        const std::uint64_t destination = reinterpret_cast<std::uint64_t>(entry.gateway);
        std::memcpy(patch.data(), &kInstrLdrX16Pc8, sizeof(std::uint32_t));
        std::memcpy(patch.data() + 4, &kInstrBrX16, sizeof(std::uint32_t));
        std::memcpy(patch.data() + 8, &destination, sizeof(destination));

        {
            ScopedWritableCode guard(entry.target, kPatchSize);
            if (!guard.writable()) return false;
            std::memcpy(entry.target, patch.data(), kPatchSize);
        }
        // 改完代码必须清 I-cache，否则 CPU 可能继续执行旧指令。
        __builtin___clear_cache(
            static_cast<char*>(entry.target), static_cast<char*>(entry.target) + kPatchSize);
        entry.enabled = true;
        return true;
    }

    bool DisableEntry(HookEntry& entry) noexcept {
        if (!entry.enabled) return true;
        {
            ScopedWritableCode guard(entry.target, kPatchSize);
            if (!guard.writable()) return false;
            std::memcpy(entry.target, entry.saved.data(), kPatchSize);
        }
        __builtin___clear_cache(
            static_cast<char*>(entry.target), static_cast<char*>(entry.target) + kPatchSize);
        entry.enabled = false;
        return true;
    }

    static void ReleaseEntry(HookEntry& entry) noexcept {
        ReleaseMapping(entry.gateway, kGatewayCapacity);
        ReleaseMapping(entry.original, kTrampolineCapacity);
        entry.gateway = nullptr;
        entry.original = nullptr;
        entry.created = false;
    }

    std::mutex mutex_;
    std::unordered_map<void*, HookEntry> hooks_;
    bool initialized_{};
};

}  // namespace

std::unique_ptr<HookBackend> CreateMacOSArm64HookBackend() {
    return std::make_unique<Arm64HookBackend>();
}

}  // namespace anomaly