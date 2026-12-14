#include "anomaly/ue5_object_lookup.hpp"

#if defined(_WIN32)
#include <Windows.h>
#endif

#include <algorithm>
#include <array>
#include <cstdint>
#include <limits>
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

bool Contains(
    const ue5mem::ModuleInfo& module,
    const std::uintptr_t address,
    const std::size_t size) noexcept {
    return address >= module.base && size <= module.size &&
        address - module.base <= module.size - size;
}

#if defined(_WIN32)
// PE 的 runtime function 表（pdata）在 Mach-O 里没有等价物：macOS 用 __unwind_info
// 压缩格式，条目语义与 BeginAddress 对齐规则都不同，不能按 PE 的判断直接套用。
// 因此 Windows 用 RtlLookupFunctionEntry，非 Windows 走下方的退化分支。
bool HasMatchingUnwindEntry(
    const ue5mem::ModuleInfo& module,
    const std::uintptr_t address) noexcept {
    if (!Contains(module, address, 1U)) return false;
    DWORD64 image_base{};
    const auto* const unwind = RtlLookupFunctionEntry(
        static_cast<DWORD64>(address), &image_base, nullptr);
    return unwind != nullptr && image_base == static_cast<DWORD64>(module.base) &&
        unwind->BeginAddress == address - module.base;
}
#else
bool HasMatchingUnwindEntry(
    const ue5mem::ModuleInfo& module,
    const std::uintptr_t address) noexcept {
    // RtlLookupFunctionEntry 依赖 PE 的 .pdata/x64 unwind 信息；Mach-O 的等价物是
    // __unwind_info（二级页索引 + 紧凑编码，与 PE 完全不同），平台层目前没有暴露它。
    //
    // 这里退化为"地址必须落在模块内、且已由符号解析器收敛为唯一候选"这一较弱但
    // 仍然有意义的契约：真正挡住误判的是调用方此前的唯一候选 + section 约束。
    // 缺失的是"该地址确实是函数起点、而不是某个函数的中间位置"这一层校验；
    // 该层由下方 arm64 分支的三段函数体字节校验补充承担。
    return Contains(module, address, 1U);
}
#endif

FeatureValidationResult ValidateStaticFindObjectAbi(
    const BuildProfile& profile,
    const std::string_view feature,
    const ProfileResolutionSnapshot& snapshot,
    const SymbolMemory& memory) {
    if (feature != kUe5ObjectFindFeature ||
        !FeatureRequires(profile, feature, kUe5StaticFindObjectSymbol)) {
        return {false, "profile does not declare the UE5 object-find capability"};
    }

    const auto* const wrapper = snapshot.FindSymbol(kUe5StaticFindObjectSymbol);
    if (wrapper == nullptr || !wrapper->Available()) {
        return {false, "StaticFindObject symbol is unavailable"};
    }
    const auto module = memory.FindModule(wrapper->module);
    if (!module) return {false, "profile module is unavailable"};
    if (!HasMatchingUnwindEntry(*module, wrapper->address)) {
        return {false, "StaticFindObject wrapper has no matching unwind entry"};
    }

#if defined(_WIN32)
    constexpr auto kWrapperEntry = std::to_array<std::uint8_t>({
        0x48, 0x89, 0x5C, 0x24, 0x08, 0x48, 0x89, 0x6C,
        0x24, 0x10, 0x48, 0x89, 0x74, 0x24, 0x18, 0x57,
        0x48, 0x83, 0xEC, 0x30, 0x48, 0x8B, 0xE9, 0x41,
        0x0F, 0xB6, 0xD9, 0x33, 0xC9, 0x49, 0x8B, 0xF8,
        0x48, 0x8B, 0xF2});
    constexpr std::uintptr_t kImplementationCallOffset = 0x4CU;
    if (!MatchesBytes(memory, wrapper->address, kWrapperEntry)) {
        return {false, "StaticFindObject wrapper instruction contract changed"};
    }

    std::uint8_t opcode{};
    std::int32_t displacement{};
    if (!memory.Read(
            wrapper->address + kImplementationCallOffset, &opcode, sizeof(opcode)) ||
        opcode != 0xE8U ||
        !memory.Read(
            wrapper->address + kImplementationCallOffset + 1U,
            &displacement,
            sizeof(displacement))) {
        return {false, "StaticFindObject implementation call is unreadable"};
    }
    const auto call_end = wrapper->address + kImplementationCallOffset + 5U;
    std::uintptr_t target{};
    if (displacement < 0) {
        const auto magnitude = static_cast<std::uint64_t>(-
            static_cast<std::int64_t>(displacement));
        if (magnitude >= call_end) {
            return {false, "StaticFindObject implementation target overflows"};
        }
        target = call_end - static_cast<std::uintptr_t>(magnitude);
    } else if (static_cast<std::uint64_t>(displacement) >
        (std::numeric_limits<std::uintptr_t>::max)() - call_end) {
        return {false, "StaticFindObject implementation target overflows"};
    } else {
        target = call_end + static_cast<std::uintptr_t>(displacement);
    }
    if (!Contains(*module, target, 45U) || !HasMatchingUnwindEntry(*module, target)) {
        return {false, "StaticFindObject implementation has no matching unwind entry"};
    }

    constexpr auto kImplementationEntry = std::to_array<std::uint8_t>({
        0x48, 0x89, 0x5C, 0x24, 0x18, 0x55, 0x56, 0x57,
        0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41, 0x57,
        0x48, 0x81, 0xEC, 0x80, 0x04, 0x00, 0x00, 0x48,
        0x8B, 0x05});
    constexpr auto kImplementationStackCookie = std::to_array<std::uint8_t>({
        0x48, 0x33, 0xC4, 0x48, 0x89, 0x84, 0x24, 0x70,
        0x04, 0x00, 0x00, 0x48, 0x83, 0xFA, 0xFF});
    if (!MatchesBytes(memory, target, kImplementationEntry) ||
        !MatchesBytes(memory, target + 0x1EU, kImplementationStackCookie)) {
        return {false, "StaticFindObject implementation contract changed"};
    }
    return {true, {}};
#else
    // Apple Silicon arm64 契约。这里与 Windows 的形态根本不同：
    // Windows 的 StaticFindObject 是一个薄 wrapper，+0x4C 处 `E8 rel32` 跳到实现；
    // arm64 上 0x10123BF10 是一个 428 字节的完整函数体（内部自己调
    // ResolveName2R / StaticFindObjectFastInternal），没有"转调实现"这一层。
    // 因此这里不做调用点解析，改为在同一函数体内分三段校验，只用"绝对不变"的
    // 指令词：不出现 bl/b/cbz/tbz 的立即数（相对位移随链接布局变化），也不出现
    // adrp/文字池引用（随页布局变化）。
    //
    // 三段分开校验的理由与 Windows 分支一致——第一段只覆盖函数入口，而入口字节在
    // Profile 的 signature 里本来就已经匹配过一遍，单独用它对"这是函数入口"提供
    // 不了新证据。后续两段来自函数体中部，才能把"签名扫到了别处"区分开：
    //   +0x138 实参搬运（UClass/UObject/FName 落位 + bOnlyFindFirst 收敛）
    //   +0x16C 寄存器恢复与 ret（函数体末尾的收尾）
    constexpr auto kEntry = std::to_array<std::uint8_t>({
        0xF8, 0x5F, 0xBC, 0xA9, 0xF6, 0x57, 0x01, 0xA9,
        0xF4, 0x4F, 0x02, 0xA9, 0xFD, 0x7B, 0x03, 0xA9,
        0xFD, 0xC3, 0x00, 0x91, 0xFF, 0xC3, 0x10, 0xD1,
        0xF3, 0x03, 0x03, 0xAA});
    constexpr std::uintptr_t kArgumentSetupOffset = 0x138U;
    constexpr auto kArgumentSetup = std::to_array<std::uint8_t>({
        0xE6, 0x03, 0x00, 0xAA, 0xBF, 0x06, 0x00, 0xB1,
        0xE4, 0x17, 0x9F, 0x1A, 0xE0, 0x03, 0x14, 0xAA,
        0xE1, 0x03, 0x17, 0xAA, 0xE2, 0x03, 0x16, 0xAA,
        0xE3, 0x03, 0x13, 0xAA});
    constexpr std::uintptr_t kEpilogueOffset = 0x16CU;
    constexpr auto kEpilogue = std::to_array<std::uint8_t>({
        0xFF, 0xC3, 0x10, 0x91, 0xFD, 0x7B, 0x43, 0xA9,
        0xF4, 0x4F, 0x42, 0xA9, 0xF6, 0x57, 0x41, 0xA9});
    if (!MatchesBytes(memory, wrapper->address, kEntry) ||
        !MatchesBytes(memory, wrapper->address + kArgumentSetupOffset, kArgumentSetup) ||
        !MatchesBytes(memory, wrapper->address + kEpilogueOffset, kEpilogue)) {
        return {false, "StaticFindObject arm64 instruction contract changed"};
    }
    return {true, {}};
#endif
}

}  // namespace

void RegisterUe5ObjectLookupValidator(FeatureLayoutValidatorRegistry& validators) {
    validators.Register(
        std::string(kUe5StaticFindObjectAbiValidator),
        ValidateStaticFindObjectAbi);
}

Ue5ObjectLookup CreateUe5ObjectLookup(
    const BuildProfile& profile,
    const ProfileResolutionSnapshot& resolution,
    const SymbolMemory& memory) {
    if (!ValidateStaticFindObjectAbi(
            profile, kUe5ObjectFindFeature, resolution, memory).valid) {
        return {};
    }
    const auto* const symbol = resolution.FindSymbol(kUe5StaticFindObjectSymbol);
    if (symbol == nullptr || !symbol->Available()) return {};

    // __fastcall 是 MSVC 的 x86 调用约定关键字，x64 上被忽略、macOS 上不存在。
    // 非 Windows 分支不写调用约定即平台默认（各自 ABI 的标准参数传递）。
    // TCHAR 宽度同理：Windows 是 2 字节 wchar_t，macOS 是 char16_t（也是 2 字节），
    // 而 macOS 的 wchar_t 是 4 字节，不能直接当 TCHAR 传。
#if defined(_WIN32)
    using StaticFindObjectFn = void*(__fastcall*)(void*, void*, const wchar_t*, bool);
#else
    using StaticFindObjectFn = void*(*)(void*, void*, const char16_t*, bool);
#endif
    const auto find_object = reinterpret_cast<StaticFindObjectFn>(symbol->address);
    return [find_object](const wchar_t* const full_path) -> std::uintptr_t {
        if (full_path == nullptr) return 0;
#if defined(_WIN32)
        return reinterpret_cast<std::uintptr_t>(
            find_object(nullptr, nullptr, full_path, false));
#else
        // 非 Windows 的 wchar_t 是 UTF-32，引擎要的是 UTF-16。
        std::u16string narrow_path;
        for (const wchar_t* cursor = full_path; *cursor != L'\0'; ++cursor) {
            const auto code_point = static_cast<std::uint32_t>(*cursor);
            if (code_point > 0x10FFFFU || (code_point >= 0xD800U && code_point <= 0xDFFFU)) return 0;
            if (code_point <= 0xFFFFU) {
                narrow_path.push_back(static_cast<char16_t>(code_point));
            } else {
                const auto offset = code_point - 0x10000U;
                narrow_path.push_back(static_cast<char16_t>(0xD800U + (offset >> 10U)));
                narrow_path.push_back(static_cast<char16_t>(0xDC00U + (offset & 0x3FFU)));
            }
        }
        return reinterpret_cast<std::uintptr_t>(
            find_object(nullptr, nullptr, narrow_path.c_str(), false));
#endif
    };
}

}  // namespace anomaly
