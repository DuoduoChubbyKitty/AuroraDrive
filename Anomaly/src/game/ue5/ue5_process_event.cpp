#include "anomaly/ue5_process_event.hpp"
#include "anomaly/ue5_object_lookup.hpp"
#include "anomaly/ue5_ftext.hpp"
#include "anomaly/ue5_assets.hpp"
#include "anomaly/ue5_pak.hpp"

#include "anomaly/win32_compat.hpp"

#include <algorithm>
#include <array>
#include <cstdint>
#include <string>

namespace anomaly {
namespace {

template <std::size_t Size>
bool MatchesBytes(
    const SymbolMemory& memory,
    const std::uintptr_t address,
    const std::array<std::uint8_t, Size>& expected) noexcept {
    std::array<std::uint8_t, Size> observed{};
    return memory.Read(address, observed.data(), observed.size()) && observed == expected;
}

bool FeatureRequires(
    const BuildProfile& profile,
    const std::string_view feature,
    const std::string_view symbol) {
    const auto found = profile.features.find(std::string(feature));
    return found != profile.features.end() &&
        std::find(found->second.begin(), found->second.end(), std::string(symbol)) !=
            found->second.end();
}

bool HasMatchingUnwindEntry(
    const ue5mem::ModuleInfo& module,
    const ResolvedSymbol& symbol) noexcept {
#if defined(_WIN32)
    DWORD64 image_base{};
    const auto* const unwind = RtlLookupFunctionEntry(
        static_cast<DWORD64>(symbol.address), &image_base, nullptr);
    return unwind != nullptr && image_base == static_cast<DWORD64>(module.base) &&
        unwind->BeginAddress == symbol.rva;
#else
    // RtlLookupFunctionEntry 依赖 PE 的 .pdata/x64 unwind 信息，macOS 的等价物是
    // Mach-O 的 __unwind_info（二级页索引 + 紧凑编码，与 PE 完全不同），平台层
    // 目前没有暴露它。
    //
    // 这里退化为"地址必须落在模块内、且已由符号解析器收敛为唯一候选"这一较弱但
    // 仍然有意义的契约：真正挡住误判的是调用方此前的唯一候选 + section 约束。
    // 缺失的是"该地址确实是函数起点、而不是某个函数的中间位置"这一层校验。
    return symbol.address >= module.base && symbol.address - module.base < module.size;
#endif
}

FeatureValidationResult ValidateProcessEventAbi(
    const BuildProfile& profile,
    const std::string_view feature,
    const ProfileResolutionSnapshot& snapshot,
    const SymbolMemory& memory) {
    if (feature != kUe5ProcessEventFeature ||
        !FeatureRequires(profile, feature, kUe5ProcessEventSymbol)) {
        return {false, "profile does not declare the UE5 ProcessEvent capability"};
    }

    const auto* const process_event = snapshot.FindSymbol(kUe5ProcessEventSymbol);
    if (process_event == nullptr || !process_event->Available()) {
        return {false, "ProcessEvent symbol is unavailable"};
    }
    const auto module = memory.FindModule(process_event->module);
    if (!module) return {false, "profile module is unavailable"};
    if (!HasMatchingUnwindEntry(*module, *process_event)) {
        return {false, "ProcessEvent has no matching unwind entry"};
    }

#if defined(_WIN32)
    constexpr auto kPrologue = std::to_array<std::uint8_t>({
        0x40, 0x55, 0x56, 0x57, 0x41, 0x54, 0x41, 0x55,
        0x41, 0x56, 0x41, 0x57, 0x48, 0x81, 0xEC, 0x00,
        0x01, 0x00, 0x00, 0x48, 0x8D, 0x6C, 0x24, 0x30,
        0x48, 0x89, 0x9D, 0x28, 0x01, 0x00, 0x00});
    constexpr auto kArgumentSetup = std::to_array<std::uint8_t>({
        0x48, 0x33, 0xC5, 0x48, 0x89, 0x85, 0xC0, 0x00,
        0x00, 0x00, 0x8B, 0x41, 0x08, 0x4D, 0x8B, 0xF0,
        0xC1, 0xE8, 0x1E, 0x48, 0x8B, 0xFA, 0xF6, 0xD0,
        0x4C, 0x8B, 0xF9, 0xA8, 0x01});
    constexpr auto kOutParmSetup = std::to_array<std::uint8_t>({
        0x48, 0x8B, 0x4F, 0x50, 0x48, 0x8D, 0x95, 0x90,
        0x00, 0x00, 0x00, 0x48, 0x85, 0xC9, 0x74, 0x56,
        0x90, 0x48, 0x8B, 0x41, 0x38, 0x84, 0xC0, 0x79,
        0x4D, 0x48, 0x0F, 0xBA, 0xE0, 0x08, 0x73, 0x3D,
        0x8B, 0x04, 0x24, 0x48, 0x83, 0xEC, 0x30, 0x4C,
        0x8D, 0x44, 0x24, 0x30, 0x41, 0x8B, 0x00, 0x48,
        0x63, 0x41, 0x44, 0x49, 0x83, 0xC0, 0x0F, 0x49,
        0x83, 0xE0, 0xF0, 0x49, 0x03, 0xC6, 0x49, 0x89,
        0x40, 0x08, 0x49, 0x89, 0x08, 0x48, 0x8B, 0x02,
        0x48, 0x85, 0xC0, 0x74, 0x0D, 0x4C, 0x89, 0x40,
        0x10, 0x48, 0x8B, 0x12, 0x48, 0x83, 0xC2, 0x10,
        0xEB, 0x03, 0x4C, 0x89, 0x02, 0x48, 0x8B, 0x49,
        0x18, 0x48, 0x85, 0xC9, 0x75, 0xAB, 0x48, 0x8B,
        0x02, 0x48, 0x85, 0xC0, 0x74, 0x04, 0x48, 0x89,
        0x70, 0x10, 0x4D, 0x85, 0xE4, 0x75, 0x50});
    if (!MatchesBytes(memory, process_event->address, kPrologue) ||
        !MatchesBytes(memory, process_event->address + 0x26U, kArgumentSetup) ||
        !MatchesBytes(memory, process_event->address + 0x20FU, kOutParmSetup)) {
        return {false, "ProcessEvent ABI instruction contract changed"};
    }
#else
    // Apple Silicon arm64 契约。这里只用"绝对不变"的指令词：不出现 bl/b/cbz/tbz
    // 的立即数（相对位移随链接布局变化），也不出现 adrp/文字池引用（随页布局变化）。
    //
    // 三段分开校验，理由与 x64 分支一致——第一段只覆盖函数入口，而入口字节在
    // Profile 的 signature 里本来就已经匹配过一遍，单独用它对"这是函数入口"提供
    // 不了新证据。实测这段 32 字节的 prologue 在 554 MB 二进制里有 8 处命中
    // （其中包含 vorbis/silk 音频解码函数），所以后续两段才是真正的区分来源：
    //   +0x038 参数搬运（this/function/parms 落位 + UFunction.flags 读取）
    //   +0x284 调用准备（ParmsSize 装载 + parms 缓冲 + UFunction::Invoke 调用点）
    // 三段都命中时全库唯一命中 0x10121592C；+0x284 与 x64 的 kOutParmSetup 语义
    // 对应（都是出参缓冲/调用准备），不是为凑数照搬 Windows 的偏移。
    constexpr auto kPrologue = std::to_array<std::uint8_t>({
        0xFC, 0x6F, 0xBA, 0xA9, 0xFA, 0x67, 0x01, 0xA9,
        0xF8, 0x5F, 0x02, 0xA9, 0xF6, 0x57, 0x03, 0xA9,
        0xF4, 0x4F, 0x04, 0xA9, 0xFD, 0x7B, 0x05, 0xA9,
        0xFD, 0x43, 0x01, 0x91, 0xFF, 0x03, 0x03, 0xD1});
    constexpr auto kArgumentSetup = std::to_array<std::uint8_t>({
        0xF3, 0x03, 0x02, 0xAA, 0xF4, 0x03, 0x01, 0xAA,
        0xF5, 0x03, 0x00, 0xAA, 0x28, 0xC4, 0x42, 0x39});
    constexpr auto kInvokeSetup = std::to_array<std::uint8_t>({
        0x88, 0x72, 0x41, 0x79, 0x69, 0x02, 0x08, 0x8B,
        0xEA, 0xFF, 0x9F, 0x52, 0x1F, 0x01, 0x0A, 0x6B,
        0xE3, 0x03, 0x89, 0x9A, 0xA2, 0x23, 0x04, 0xD1,
        0xE0, 0x03, 0x14, 0xAA, 0xE1, 0x03, 0x15, 0xAA});
    constexpr std::uintptr_t kArgumentSetupOffset = 0x38U;
    constexpr std::uintptr_t kInvokeSetupOffset = 0x284U;
    if (!MatchesBytes(memory, process_event->address, kPrologue) ||
        !MatchesBytes(
            memory, process_event->address + kArgumentSetupOffset, kArgumentSetup) ||
        !MatchesBytes(
            memory, process_event->address + kInvokeSetupOffset, kInvokeSetup)) {
        return {false, "ProcessEvent ABI instruction contract changed"};
    }
#endif
    return {true, {}};
}

FeatureValidationResult ValidateActorProcessEventAbi(
    const BuildProfile& profile,
    const std::string_view feature,
    const ProfileResolutionSnapshot& snapshot,
    const SymbolMemory& memory) {
    if (feature != kUe5ActorProcessEventFeature ||
        !FeatureRequires(profile, feature, kUe5ActorProcessEventSymbol)) {
        return {false, "profile does not declare the UE5 AActor ProcessEvent capability"};
    }

    const auto* const actor_process_event =
        snapshot.FindSymbol(kUe5ActorProcessEventSymbol);
    if (actor_process_event == nullptr || !actor_process_event->Available()) {
        return {false, "AActor ProcessEvent symbol is unavailable"};
    }
    const auto* const process_event = snapshot.FindSymbol(kUe5ProcessEventSymbol);
    if (process_event == nullptr || !process_event->Available()) {
        return {false, "ProcessEvent symbol is unavailable"};
    }
    const auto module = memory.FindModule(actor_process_event->module);
    if (!module) return {false, "profile module is unavailable"};
    if (!HasMatchingUnwindEntry(*module, *actor_process_event)) {
        return {false, "AActor ProcessEvent has no matching unwind entry"};
    }

#if defined(_WIN32)
    constexpr auto kEntry = std::to_array<std::uint8_t>({
        0x48, 0x89, 0x5C, 0x24, 0x10, 0x48, 0x89, 0x6C,
        0x24, 0x18, 0x57, 0x48, 0x83, 0xEC, 0x20, 0xF7,
        0x82, 0xB0, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00,
        0x00, 0x49, 0x8B, 0xE8, 0x48, 0x8B, 0xDA, 0x48,
        0x8B, 0xF9, 0x75, 0x06, 0x83, 0x7A, 0x68, 0x00,
        0x74, 0x4D});
    constexpr auto kBaseDispatch = std::to_array<std::uint8_t>({
        0x4C, 0x8B, 0xC5, 0x48, 0x8B, 0xD3, 0x48, 0x8B, 0xCF, 0xE8});
    constexpr std::uintptr_t kBaseDispatchOffset = 0x64U;
    constexpr std::uintptr_t kBaseCallOffset = 0x6DU;
    if (!MatchesBytes(memory, actor_process_event->address, kEntry) ||
        !MatchesBytes(
            memory, actor_process_event->address + kBaseDispatchOffset,
            kBaseDispatch)) {
        return {false, "AActor ProcessEvent ABI instruction contract changed"};
    }

    std::int32_t displacement{};
    if (!memory.Read(
            actor_process_event->address + kBaseCallOffset + 1U,
            &displacement, sizeof(displacement))) {
        return {false, "AActor ProcessEvent dispatch target is unreadable"};
    }
    const auto dispatch_target = static_cast<std::uintptr_t>(
        static_cast<std::intptr_t>(actor_process_event->address + kBaseCallOffset + 5U) +
        static_cast<std::intptr_t>(displacement));
    if (dispatch_target != process_event->address) {
        return {false, "AActor ProcessEvent no longer dispatches to ProcessEvent"};
    }
#else
    // Apple Silicon arm64 契约，规则同 ValidateProcessEventAbi：只取不含相对
    // 位移、不含 adrp/文字池的指令词。
    //
    // 入口 20 字节含 stp/add/ldrb 与 [+0xb1] 的 UFunction.flags 读取；尾段 12
    // 字节是"恢复被调用者保存寄存器"的收尾。尾段的 b（+0x11C）是尾调用到
    // UObject::ProcessEvent，位移随链接布局变化所以只比较它前面的固定词，再单独
    // 解码 b 的 imm26 校验目标地址——这与 x64 分支校验 call 目标等价，且更强：
    // 它同时证明该函数确实把 ProcessEvent 转发给基类实现。
    constexpr auto kEntry = std::to_array<std::uint8_t>({
        0xF6, 0x57, 0xBD, 0xA9, 0xF4, 0x4F, 0x01, 0xA9,
        0xFD, 0x7B, 0x02, 0xA9, 0xFD, 0x83, 0x00, 0x91,
        0x28, 0xC4, 0x42, 0x39});
    constexpr auto kBaseDispatch = std::to_array<std::uint8_t>({
        0xFD, 0x7B, 0x42, 0xA9, 0xF4, 0x4F, 0x41, 0xA9,
        0xF6, 0x57, 0xC3, 0xA8});
    constexpr std::uintptr_t kBaseDispatchOffset = 0x110U;
    constexpr std::uintptr_t kTailBranchOffset = 0x11CU;
    if (!MatchesBytes(memory, actor_process_event->address, kEntry) ||
        !MatchesBytes(
            memory, actor_process_event->address + kBaseDispatchOffset,
            kBaseDispatch)) {
        return {false, "AActor ProcessEvent ABI instruction contract changed"};
    }

    std::uint32_t branch{};
    if (!memory.Read(
            actor_process_event->address + kTailBranchOffset,
            &branch, sizeof(branch))) {
        return {false, "AActor ProcessEvent dispatch target is unreadable"};
    }
    // A64 B/BL：操作码 0b000101/0b100101 + 26 位有符号字偏移。
    if ((branch & 0xFC000000U) != 0x14000000U) {
        return {false, "AActor ProcessEvent dispatch is not a tail branch"};
    }
    std::int32_t branch_words = static_cast<std::int32_t>(branch & 0x03FFFFFFU);
    if (branch_words >= 0x02000000) branch_words -= 0x04000000;
    const auto dispatch_target = static_cast<std::uintptr_t>(
        static_cast<std::intptr_t>(
            actor_process_event->address + kTailBranchOffset) +
        static_cast<std::intptr_t>(branch_words) * 4);
    if (dispatch_target != process_event->address) {
        return {false, "AActor ProcessEvent no longer dispatches to ProcessEvent"};
    }
#endif
    return {true, {}};
}

}  // namespace

FeatureLayoutValidatorRegistry Ue5FeatureLayoutValidators() {
    FeatureLayoutValidatorRegistry validators;
    RegisterUe5ObjectLookupValidator(validators);
    RegisterUe5FTextValidator(validators);
    RegisterUe5AssetsValidator(validators);
    RegisterUe5PakValidator(validators);
    validators.Register(std::string(kUe5ProcessEventAbiValidator), ValidateProcessEventAbi);
    validators.Register(
        std::string(kUe5ActorProcessEventAbiValidator),
        ValidateActorProcessEventAbi);
    return validators;
}

Ue5ProcessEventInvoker CreateUe5ProcessEventInvoker(
    const BuildProfile& profile,
    const ProfileResolutionSnapshot& resolution,
    const SymbolMemory& memory) {
    if (!ValidateProcessEventAbi(
            profile, kUe5ProcessEventFeature, resolution, memory).valid) {
        return {};
    }
    const auto* const process_event = resolution.FindSymbol(kUe5ProcessEventSymbol);
    if (process_event == nullptr || !process_event->Available()) return {};

    using ProcessEventFn = void(__fastcall*)(void*, void*, void*);
    const auto invoke = reinterpret_cast<ProcessEventFn>(process_event->address);
    return [invoke](
               const std::uintptr_t object,
               const std::uintptr_t function,
               void* const parameters,
               const std::size_t parameter_size) {
        if (object == 0 || function == 0 ||
            (parameter_size != 0 && parameters == nullptr)) {
            return false;
        }
        invoke(
            reinterpret_cast<void*>(object), reinterpret_cast<void*>(function), parameters);
        return true;
    };
}

}  // namespace anomaly
