#pragma once

// macOS 平行实现，对应 include/memory.hpp + src/platform/windows/memory.cpp。
//
// 符号与 Windows 版逐一对齐（同样的 ue5mem 命名空间、结构体字段和函数签名），
// 因为 runtime / services / game 层的调用点不改一行就要能切到本平台。为此这里
// 必须自带三处 Windows 概念，且只在这一层承担：
//
// 1) DWORD 等宽别名与 PAGE_*/MEM_* 数值常量沿用 Windows 的定义。Profile、配置和
//    已有日志里出现的是这些数字，改成 mach 的 vm_prot 会让所有存量数据失去含义。
// 2) ModuleInfo 的路径仍是 std::wstring。macOS 原生是 UTF-8，但调用点用
//    std::wstring_view 比较模块名，签名换掉就要改所有调用方；所以 wchar_t 在
//    macOS 是 4 字节，承载 UTF-32 码点，由 ToWidePath/ToNarrowPath 显式转换。
// 3) ProtectionName/StateName/TypeName 继续输出 Windows 词汇（"rw"、"commit"），
//    日志和 UI 的既有渲染逻辑因此无需按平台分支。
//
// 与 Windows 的语义差异只在实现里（mach_vm_* + dyld），且集中在 memory.cpp 顶部
// 说明，不扩散到调用方。

#include "pattern.hpp"

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace ue5mem {

using DWORD = std::uint32_t;

// 沿用 Windows 的位值：这些数会写进 Profile、配置与诊断日志。
inline constexpr DWORD PAGE_NOACCESS = 0x01;
inline constexpr DWORD PAGE_READONLY = 0x02;
inline constexpr DWORD PAGE_READWRITE = 0x04;
inline constexpr DWORD PAGE_WRITECOPY = 0x08;
inline constexpr DWORD PAGE_EXECUTE = 0x10;
inline constexpr DWORD PAGE_EXECUTE_READ = 0x20;
inline constexpr DWORD PAGE_EXECUTE_READWRITE = 0x40;
inline constexpr DWORD PAGE_EXECUTE_WRITECOPY = 0x80;
inline constexpr DWORD PAGE_GUARD = 0x100;
inline constexpr DWORD PAGE_NOCACHE = 0x200;
inline constexpr DWORD PAGE_WRITECOMBINE = 0x400;

inline constexpr DWORD MEM_COMMIT = 0x1000;
inline constexpr DWORD MEM_RESERVE = 0x2000;
inline constexpr DWORD MEM_DECOMMIT = 0x4000;
inline constexpr DWORD MEM_RELEASE = 0x8000;
inline constexpr DWORD MEM_FREE = 0x10000;
inline constexpr DWORD MEM_PRIVATE = 0x20000;
inline constexpr DWORD MEM_MAPPED = 0x40000;
inline constexpr DWORD MEM_RESET = 0x80000;
inline constexpr DWORD MEM_IMAGE = 0x1000000;

inline constexpr DWORD GENERIC_READ = 0x80000000;
inline constexpr DWORD GENERIC_WRITE = 0x40000000;
inline constexpr DWORD GENERIC_EXECUTE = 0x20000000;
inline constexpr DWORD GENERIC_ALL = 0x10000000;

struct ModuleInfo {
    // 仍是 std::wstring：容器类型决定签名兼容，内容按 UTF-32 存放。
    std::wstring name;
    std::wstring path;
    std::uintptr_t base{};
    std::size_t size{};
};

struct SectionInfo {
    std::string name;
    std::uintptr_t base{};
    std::size_t virtual_size{};
    // Mach-O 的 section flags（S_* 位）。Windows 的 Characteristics 在 macOS 上
    // 没有对应概念，保留原始 flags 比伪造一套 PE 语义更可靠。
    DWORD characteristics{};
};

struct RegionInfo {
    std::uintptr_t base{};
    std::size_t size{};
    DWORD state{};
    DWORD protection{};
    DWORD type{};
};

std::vector<ModuleInfo> EnumerateModules();
std::optional<ModuleInfo> FindModule(std::wstring_view name);
std::vector<SectionInfo> EnumerateSections(const ModuleInfo& module);
std::vector<RegionInfo> EnumerateRegions(const ModuleInfo& module);
std::vector<std::uintptr_t> ScanSection(
    const ModuleInfo& module,
    std::string_view section_name,
    const Pattern& pattern,
    std::size_t limit);
std::vector<std::uintptr_t> ScanSection(
    const SectionInfo& section,
    const Pattern& pattern,
    std::size_t limit);
std::vector<std::vector<std::uintptr_t>> ScanSectionBatch(
    const SectionInfo& section,
    std::span<const Pattern> patterns,
    std::size_t limit);
std::optional<std::uintptr_t> ResolveRipRelative(
    std::uintptr_t instruction,
    std::size_t displacement_offset,
    std::size_t instruction_size,
    std::ptrdiff_t addend);
std::optional<std::vector<std::uint8_t>> ReadMemory(std::uintptr_t address, std::size_t size);
bool ReadMemoryInto(std::uintptr_t address, void* destination, std::size_t size);
bool WriteMemory(std::uintptr_t address, const void* source, std::size_t size);
bool PatchMemory(std::uintptr_t address, const void* source, std::size_t size);
bool ProtectMemory(std::uintptr_t address, std::size_t size, DWORD protection, DWORD& previous);
void* AllocateMemory(std::size_t size, DWORD protection = PAGE_READWRITE);
bool FreeMemory(void* address);
std::optional<std::uintptr_t> ResolvePointerChain(
    std::uintptr_t base,
    const std::ptrdiff_t* offsets,
    std::size_t count);

std::string ProtectionName(DWORD protection);
std::string StateName(DWORD state);
std::string TypeName(DWORD type);

// 路径转换：macOS 原生 UTF-8，Windows 版 API 收的是宽字符。两个方向都在这一层
// 完成，调用方不必知道 wchar_t 的宽度差异。
std::wstring ToWidePath(std::string_view utf8);
std::string ToNarrowPath(std::wstring_view wide);

}  // namespace ue5mem