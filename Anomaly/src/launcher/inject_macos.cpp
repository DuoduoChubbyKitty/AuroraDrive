// macOS LC_LOAD_DYLIB 注入管理：install / uninstall / status。
//
// 本文只做文件与签名层面的编排，不碰进程内存、不用 task_for_pid——跨进程
// 方案在本机会触发系统授权弹窗，是用户的硬性禁令。真正进入游戏的 dylib
// 由队友的 hook 模块负责，这里是它之外的"接线"部分。

#include "anomaly/launcher/inject_macos.hpp"

#include <array>
#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <fstream>
#include <limits>
#include <optional>
#include <sstream>
#include <string_view>
#include <utility>
#include <vector>

#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

namespace anomaly::launcher::macos {
namespace {

constexpr std::string_view kStateFileName = "dylib_inject.state";
constexpr std::uint32_t kMachOMagic64 = 0xFEEDFACFu;
constexpr std::uint32_t kMachOMagic64Swap = 0xCFFAEDFEu;
constexpr std::uint32_t kCpuTypeArm64 = 0x0100000Cu;
constexpr std::uint32_t kCpuSubtypeMask = 0x00FFFFFFu;
constexpr std::uint32_t kCpuSubtypeArm64e = 0x00000002u;
constexpr std::uint32_t kLoadCommandLoadDylib = 0x0Cu;
constexpr std::uint32_t kLoadCommandSegment64 = 0x19u;
constexpr std::size_t kMachOHeaderSize = 32u;
constexpr std::size_t kDylibCommandFixedSize = 24u;

// FAT/arm64e 预检复用公开的 TargetArchInfo（见 inject_macos.hpp）：install 在
// 动任何字节之前必须过这一关；status 用它把"连预检都过不去"的两类目标讲清楚。
struct ParsedMachO final {
    std::uint32_t file_type{};
    std::uint32_t load_command_count{};
    std::uint32_t load_command_bytes{};
    std::int64_t room{-1};
    std::vector<std::string> load_dylib_paths;
};

// 小端读取辅助：输入是已读入的命令字节，越界由调用方负责（resize 之后）。
std::uint32_t ReadU32(const std::vector<unsigned char>& data, std::size_t offset) noexcept {
    return static_cast<std::uint32_t>(data[offset]) |
           (static_cast<std::uint32_t>(data[offset + 1]) << 8) |
           (static_cast<std::uint32_t>(data[offset + 2]) << 16) |
           (static_cast<std::uint32_t>(data[offset + 3]) << 24);
}

std::uint64_t ReadU64(const std::vector<unsigned char>& data, std::size_t offset) noexcept {
    std::uint64_t value = 0;
    for (std::size_t byte = 0; byte < 8; ++byte) {
        value |= static_cast<std::uint64_t>(data[offset + byte]) << (byte * 8);
    }
    return value;
}

bool ParseMachO(const std::filesystem::path& path, ParsedMachO& out, std::string& error) noexcept {
    std::ifstream file(path, std::ios::binary);
    if (!file) {
        error = "cannot open Mach-O: " + path.string();
        return false;
    }
    std::array<unsigned char, 32> header{};
    file.read(reinterpret_cast<char*>(header.data()), header.size());
    if (file.gcount() != static_cast<std::streamsize>(header.size())) {
        error = "file too small for a 64-bit Mach-O header: " + path.string();
        return false;
    }
    auto read_u32 = [&header](std::size_t offset) noexcept -> std::uint32_t {
        return static_cast<std::uint32_t>(header[offset]) |
               (static_cast<std::uint32_t>(header[offset + 1]) << 8) |
               (static_cast<std::uint32_t>(header[offset + 2]) << 16) |
               (static_cast<std::uint32_t>(header[offset + 3]) << 24);
    };
    if (read_u32(0) != kMachOMagic64) {
        error = "not a 64-bit little-endian Mach-O (need the game's own binary): " + path.string();
        return false;
    }
    out.file_type = read_u32(12);
    out.load_command_count = read_u32(16);
    out.load_command_bytes = read_u32(20);

    // 只读扫描 load command：ncmds/sizeofcmds 完全来自未经信任的二进制，
    // 每一步都要卡在文件范围内，否则一条损坏的命令就能让本进程越界读。
    std::uint64_t offset = kMachOHeaderSize;
    std::optional<std::uint64_t> first_section_offset;
    const std::uint64_t commands_end =
        static_cast<std::uint64_t>(kMachOHeaderSize) + out.load_command_bytes;
    std::vector<unsigned char> buffer;
    for (std::uint32_t index = 0; index < out.load_command_count; ++index) {
        if (offset + 8 > commands_end || commands_end > std::numeric_limits<std::size_t>::max()) {
            error = "load command table overruns sizeofcmds: " + path.string();
            return false;
        }
        buffer.resize(8);
        file.seekg(static_cast<std::streamoff>(offset), std::ios::beg);
        file.read(reinterpret_cast<char*>(buffer.data()), 8);
        if (file.gcount() != 8) {
            error = "truncated load command: " + path.string();
            return false;
        }
        auto command_u32 = [&buffer](std::size_t at) noexcept -> std::uint32_t {
            return static_cast<std::uint32_t>(buffer[at]) |
                   (static_cast<std::uint32_t>(buffer[at + 1]) << 8) |
                   (static_cast<std::uint32_t>(buffer[at + 2]) << 16) |
                   (static_cast<std::uint32_t>(buffer[at + 3]) << 24);
        };
        const std::uint32_t command = command_u32(0);
        const std::uint32_t command_size = command_u32(4);
        if (command_size < 8 || offset + command_size > commands_end) {
            error = "invalid load command size: " + path.string();
            return false;
        }
        if (command == kLoadCommandSegment64) {
            if (command_size < 72) {
                error = "invalid LC_SEGMENT_64 size: " + path.string();
                return false;
            }
            buffer.resize(command_size);
            file.seekg(static_cast<std::streamoff>(offset), std::ios::beg);
            file.read(reinterpret_cast<char*>(buffer.data()), command_size);
            if (file.gcount() != static_cast<std::streamsize>(command_size)) {
                error = "truncated LC_SEGMENT_64: " + path.string();
                return false;
            }
            const std::uint64_t file_offset = ReadU64(buffer, 40);
            const std::uint32_t section_count = ReadU32(buffer, 64);
            if (file_offset > 0) {
                if (!first_section_offset || file_offset < *first_section_offset) {
                    first_section_offset = file_offset;
                }
            }
            // section_64 从 72 字节起、每条 80 字节；offset 字段在 +48。
            if (static_cast<std::uint64_t>(72) + static_cast<std::uint64_t>(section_count) * 80 >
                command_size) {
                error = "section table overruns LC_SEGMENT_64: " + path.string();
                return false;
            }
            for (std::uint32_t section = 0; section < section_count; ++section) {
                const std::size_t at = 72 + static_cast<std::size_t>(section) * 80 + 48;
                const std::uint32_t section_offset = ReadU32(buffer, at);
                if (section_offset > 0 &&
                    (!first_section_offset || section_offset < *first_section_offset)) {
                    first_section_offset = section_offset;
                }
            }
        } else if (command == kLoadCommandLoadDylib) {
            if (command_size < kDylibCommandFixedSize) {
                error = "invalid LC_LOAD_DYLIB size: " + path.string();
                return false;
            }
            buffer.resize(command_size);
            file.seekg(static_cast<std::streamoff>(offset), std::ios::beg);
            file.read(reinterpret_cast<char*>(buffer.data()), command_size);
            if (file.gcount() != static_cast<std::streamsize>(command_size)) {
                error = "truncated LC_LOAD_DYLIB: " + path.string();
                return false;
            }
            const std::uint32_t name_offset = ReadU32(buffer, 8);
            if (name_offset >= command_size) {
                error = "LC_LOAD_DYLIB name offset out of range: " + path.string();
                return false;
            }
            // 路径以 NUL 结尾，但也要容忍没有结尾的损坏命令：截到命令末尾即可。
            const char* begin = reinterpret_cast<const char*>(buffer.data() + name_offset);
            const char* limit = reinterpret_cast<const char*>(buffer.data() + command_size);
            const char* end = begin;
            while (end != limit && *end != '\0') ++end;
            out.load_dylib_paths.emplace_back(begin, end);
        }
        offset += command_size;
    }
    if (first_section_offset) {
        out.room = static_cast<std::int64_t>(*first_section_offset) -
                   static_cast<std::int64_t>(commands_end);
    }
    return true;
}

// 只读架构预检：在 patcher 动任何字节之前判定目标是否属于本路径支持的范围。
//
// 为什么必须在最前面：patcher 按"一个 mach_header_64 + 一张紧随其后的命令表"
// 改写 ncmds/sizeofcmds 并向空洞里写 LC。FAT 文件的每个 slice 各有自己的头，
// 按 thin 去改会把命令写到错误位置，产出一个能签名但跑不起来的二进制。
// arm64e 的指针认证会让函数指针/栈帧语义与 arm64 不同，本路径没有任何 arm64e
// 实测，宁可拒绝也不写坏别人的游戏。
TargetArchInfo InspectTargetArchitecture(const std::filesystem::path& path) noexcept {
    TargetArchInfo facts;
    std::ifstream file(path, std::ios::binary);
    if (!file) {
        facts.error = DylibInjectError::TargetUnavailable;
        facts.message = "cannot open Mach-O: " + path.string();
        return facts;
    }
    std::array<unsigned char, 32> header{};
    file.read(reinterpret_cast<char*>(header.data()), header.size());
    if (file.gcount() < 4) {
        facts.error = DylibInjectError::NotMachO;
        facts.message = "file too small for a Mach-O header: " + path.string();
        return facts;
    }
    // FAT magic 在磁盘上是 big-endian（CA FE BA BE / CA FE BA BF），按原始字节
    // 比较，避免把"小端读出来的 0xBEBAFECA"误当成另一个魔数。
    const bool fat_magic = header[0] == 0xCA && header[1] == 0xFE && header[2] == 0xBA &&
                           (header[3] == 0xBE || header[3] == 0xBF);
    if (fat_magic) {
        facts.is_fat_binary = true;
        facts.error = DylibInjectError::FatBinaryUnsupported;
        facts.message =
            "target is a FAT (universal) binary; this patcher only handles thin Mach-O: " +
            path.string();
        return facts;
    }
    if (file.gcount() != static_cast<std::streamsize>(header.size())) {
        facts.error = DylibInjectError::NotMachO;
        facts.message = "file too small for a 64-bit Mach-O header: " + path.string();
        return facts;
    }
    auto read_u32 = [&header](std::size_t offset) noexcept -> std::uint32_t {
        return static_cast<std::uint32_t>(header[offset]) |
               (static_cast<std::uint32_t>(header[offset + 1]) << 8) |
               (static_cast<std::uint32_t>(header[offset + 2]) << 16) |
               (static_cast<std::uint32_t>(header[offset + 3]) << 24);
    };
    if (read_u32(0) != kMachOMagic64) {
        facts.error = DylibInjectError::NotMachO;
        facts.message = read_u32(0) == kMachOMagic64Swap
                            ? "big-endian Mach-O is not supported: " + path.string()
                            : "not a 64-bit little-endian Mach-O: " + path.string();
        return facts;
    }
    const std::uint32_t cpu_type = read_u32(4);
    const std::uint32_t cpu_subtype = read_u32(8) & kCpuSubtypeMask;
    if (cpu_type != kCpuTypeArm64) {
        facts.error = DylibInjectError::UnsupportedArchitecture;
        facts.message = "target CPU type " + std::to_string(cpu_type) +
                        " is not arm64; this path is only verified on arm64: " + path.string();
        return facts;
    }
    facts.is_arm64 = true;
    if (cpu_subtype == kCpuSubtypeArm64e) {
        facts.is_arm64e = true;
        facts.error = DylibInjectError::Arm64eUnsupported;
        facts.message = "target is arm64e; pointer authentication is not handled by this path: " +
                        path.string();
    }
    return facts;
}

DylibInjectResult Fail(DylibInjectError error, std::string message, int exit_code = 0) noexcept {
    DylibInjectResult result;
    result.error = error;
    result.message = std::move(message);
    result.exit_code = exit_code;
    return result;
}

std::string QuoteForShell(std::string_view value) {
    // 所有外部路径都经这里再拼进 shell 命令；不做转义就等于给路径里的空格
    // 和引号一次命令注入机会（路径可能来自配置文件，属于不可信输入）。
    std::string quoted;
    quoted.reserve(value.size() + 2);
    quoted.push_back('\'');
    for (const char character : value) {
        if (character == '\'') {
            quoted += "'\\''";
        } else {
            quoted.push_back(character);
        }
    }
    quoted.push_back('\'');
    return quoted;
}

struct ProcessResult final {
    int exit_code{-1};
    std::string output;
};

// 统一的外部命令执行器。所有失败路径都带"哪条命令、对哪个文件、为什么"，
// 因为这类操作一旦静默失败，下一步就可能在错误的二进制上继续签名。
ProcessResult RunCommand(const std::vector<std::string>& arguments) noexcept {
    ProcessResult result;
    std::string command;
    for (const auto& argument : arguments) {
        if (!command.empty()) command.push_back(' ');
        command += QuoteForShell(argument);
    }
    command += " 2>&1";
    std::array<char, 512> buffer{};
    FILE* pipe = ::popen(command.c_str(), "r");
    if (!pipe) {
        result.output = "popen failed for: " + command;
        return result;
    }
    while (const std::size_t count = ::fread(buffer.data(), 1, buffer.size(), pipe)) {
        result.output.append(buffer.data(), count);
    }
    const int status = ::pclose(pipe);
    if (WIFEXITED(status)) {
        result.exit_code = WEXITSTATUS(status);
    } else if (WIFSIGNALED(status)) {
        result.output += "\nprocess killed by signal " + std::to_string(WTERMSIG(status));
    }
    if (result.exit_code != 0 && result.output.empty()) {
        result.output = "command exited " + std::to_string(result.exit_code) + ": " + command;
    }
    return result;
}

bool FileExists(const std::filesystem::path& path) noexcept {
    std::error_code ec;
    return std::filesystem::exists(path, ec) && !ec;
}

std::string ComputeSha256(const std::filesystem::path& path) noexcept {
    // 用系统自带工具而不是引入 OpenSSL/CommonCrypto：github 上这个构建树
    // 是 MSVC 工程，加一个 Darwin 框架只会让 macOS 单文件编译更难复现。
    const auto result = RunCommand({"/usr/bin/shasum", "-a", "256", path.string()});
    if (result.exit_code != 0) return {};
    std::istringstream stream(result.output);
    std::string digest;
    stream >> digest;
    return digest.size() == 64 ? digest : std::string{};
}

DylibInjectResult ReadSignature(const std::filesystem::path& target,
                                const std::filesystem::path& tool,
                                CodeSignatureInfo& info) noexcept {
    const auto result = RunCommand({tool.string(), "-dvvv", target.string()});
    if (result.exit_code != 0) {
        return Fail(DylibInjectError::Unsigned,
                    "codesign cannot read signature of " + target.string() + ": " + result.output,
                    result.exit_code);
    }
    std::istringstream stream(result.output);
    std::string line;
    while (std::getline(stream, line)) {
        const auto assign = [&line](std::string_view key) -> std::string {
            if (line.compare(0, key.size(), key) != 0) return {};
            const auto position = line.find('=');
            return position == std::string::npos ? std::string{}
                                                 : line.substr(position + 1);
        };
        if (std::string value = assign("CDHash="); !value.empty()) info.cd_hash = std::move(value);
        if (std::string value = assign("Identifier="); !value.empty()) {
            info.identifier = std::move(value);
        }
        if (std::string value = assign("Signature="); !value.empty()) {
            info.ad_hoc = value == "adhoc";
        }
    }
    if (info.cd_hash.empty()) {
        return Fail(DylibInjectError::Unsigned,
                    "no CDHash in codesign output for " + target.string(), result.exit_code);
    }
    return {};
}

std::filesystem::path StatePath(const DylibInjectOptions& options) noexcept {
    const auto& directory = options.state_directory.empty() ? DefaultStateDirectory()
                                                            : options.state_directory;
    return directory / kStateFileName;
}

DylibInjectResult LoadState(const DylibInjectOptions& options, DylibInjectState& state,
                            bool& present) noexcept {
    present = false;
    const auto path = StatePath(options);
    std::ifstream file(path);
    if (!file) return {};
    std::string line;
    while (std::getline(file, line)) {
        const auto separator = line.find('=');
        if (separator == std::string::npos) continue;
        const std::string key = line.substr(0, separator);
        const std::string value = line.substr(separator + 1);
        if (key == "dylib_path") state.dylib_path = value;
        else if (key == "installed_macho_sha256") state.installed_macho_sha256 = value;
        else if (key == "installed_cd_hash") state.installed_cd_hash = value;
        else if (key == "original_macho_sha256") state.original_macho_sha256 = value;
        else if (key == "original_cd_hash") state.original_cd_hash = value;
        else if (key == "installed_unix_seconds") {
            try {
                state.installed_unix_seconds = std::stoll(value);
            } catch (const std::exception&) {
                return Fail(DylibInjectError::StateCorrupt,
                            "corrupt installed_unix_seconds in " + path.string());
            }
        }
    }
    present = true;
    return {};
}

DylibInjectResult SaveState(const DylibInjectOptions& options, const DylibInjectState& state) noexcept {
    const auto directory = options.state_directory.empty() ? DefaultStateDirectory()
                                                           : options.state_directory;
    std::error_code ec;
    std::filesystem::create_directories(directory, ec);
    if (ec) {
        return Fail(DylibInjectError::InvalidOptions,
                    "cannot create state directory " + directory.string() + ": " + ec.message());
    }
    const auto path = StatePath(options);
    // 先写临时文件再原子替换：中途崩溃不会留下半个状态，避免下次 status
    // 把"签过名但没记 CDHash"误判成"签名没变"。
    const auto temporary = path.string() + ".tmp";
    std::ofstream file(temporary, std::ios::trunc);
    if (!file) {
        return Fail(DylibInjectError::InvalidOptions, "cannot write state file " + temporary);
    }
    file << "dylib_path=" << state.dylib_path << '\n'
         << "installed_macho_sha256=" << state.installed_macho_sha256 << '\n'
         << "installed_cd_hash=" << state.installed_cd_hash << '\n'
         << "original_macho_sha256=" << state.original_macho_sha256 << '\n'
         << "original_cd_hash=" << state.original_cd_hash << '\n'
         << "installed_unix_seconds=" << state.installed_unix_seconds << '\n';
    file.close();
    if (!file) return Fail(DylibInjectError::InvalidOptions, "failed to flush " + temporary);
    std::filesystem::rename(temporary, path, ec);
    if (ec) {
        return Fail(DylibInjectError::InvalidOptions,
                    "cannot install state file " + path.string() + ": " + ec.message());
    }
    return {};
}

DylibInjectResult RemoveState(const DylibInjectOptions& options) noexcept {
    const auto path = StatePath(options);
    std::error_code ec;
    if (std::filesystem::exists(path, ec) && !std::filesystem::remove(path, ec) && ec) {
        return Fail(DylibInjectError::InvalidOptions,
                    "cannot remove state file " + path.string() + ": " + ec.message());
    }
    return {};
}

bool IsPathInside(const std::filesystem::path& child, const std::filesystem::path& parent) noexcept {
    const auto normalized_child = child.lexically_normal();
    const auto normalized_parent = parent.lexically_normal();
    auto child_it = normalized_child.begin();
    for (auto parent_it = normalized_parent.begin(); parent_it != normalized_parent.end();
         ++parent_it, ++child_it) {
        if (child_it == normalized_child.end() || *child_it != *parent_it) return false;
    }
    return true;
}

// require_patcher：install 需要 patcher 改写 LC；uninstall 只从备份逐字节
// 还原，不需要 patcher——把 patcher 缺失当成"不能卸载"会让用户卡在注入态。
DylibInjectResult ValidateCommon(const DylibInjectOptions& options,
                                 bool require_patcher) noexcept {
    if (options.target_executable.empty() || options.dylib_path.empty() ||
        options.backup_executable.empty() || options.codesign_tool.empty() ||
        (require_patcher && options.patcher_script.empty())) {
        return Fail(DylibInjectError::InvalidOptions,
                    require_patcher
                        ? "target, dylib, backup, patcher and codesign paths are all required"
                        : "target, dylib, backup and codesign paths are all required");
    }
    if (!FileExists(options.target_executable)) {
        return Fail(DylibInjectError::TargetUnavailable,
                    "game binary not found: " + options.target_executable.string());
    }
    if (!FileExists(options.backup_executable)) {
        // install 前的硬前提：没有备份就不允许改游戏文件。这不是过度防御，
        // 而是这次任务的明确验收项。
        return Fail(DylibInjectError::BackupUnavailable,
                    "original backup missing: " + options.backup_executable.string() +
                        "; refusing to touch the game binary");
    }
    if (require_patcher && !FileExists(options.patcher_script)) {
        return Fail(DylibInjectError::ToolFailure,
                    "patcher not found: " + options.patcher_script.string());
    }
    if (!FileExists(options.codesign_tool)) {
        return Fail(DylibInjectError::ToolFailure,
                    "codesign not found: " + options.codesign_tool.string());
    }
    // bundle 签名会封存 Contents/ 下的每个文件。备份若放在里面，那次签名
    // 会因为没有覆盖备份而失败（实测 "a sealed resource is missing or
    // invalid"），之后的还原也就不可靠。备份必须在 bundle 之外。
    if (!options.bundle_path.empty() &&
        IsPathInside(options.backup_executable, options.bundle_path)) {
        return Fail(DylibInjectError::InvalidOptions,
                    "backup must live outside the .app bundle: " +
                        options.backup_executable.string() + " is inside " +
                        options.bundle_path.string());
    }
    return {};
}

DylibInjectResult RequireEntitlements(const DylibInjectOptions& options) noexcept {
    if (options.entitlements_path.empty() || !FileExists(options.entitlements_path)) {
        return Fail(DylibInjectError::InvalidOptions,
                    "entitlements file must be supplied by the caller and exist: " +
                        options.entitlements_path.string());
    }
    return {};
}

DylibInjectResult SignOne(const std::filesystem::path& tool, const DylibInjectOptions& options,
                          const std::filesystem::path& target) noexcept {
    const auto result = RunCommand({tool.string(), "--force", "--sign", "-", "--entitlements",
                                    options.entitlements_path.string(), target.string()});
    if (result.exit_code != 0) {
        return Fail(DylibInjectError::SignFailure,
                    "codesign failed for " + target.string() + ": " + result.output,
                    result.exit_code);
    }
    return {};
}

// 注入后重签：主二进制变了，bundle 的签名记录必须跟着更新，否则 bundle 层
// 仍指向旧 CDHash。实测 SIGKILL "Code Signature Invalid" 正是漏签 bundle 造成的。
DylibInjectResult SignAfterBinaryChange(const DylibInjectOptions& options) noexcept {
    if (const auto result = RequireEntitlements(options); !result.Ok()) return result;
    if (const auto result = SignOne(options.codesign_tool, options, options.target_executable);
        !result.Ok()) {
        return result;
    }
    if (options.bundle_path.empty()) return {};
    return SignOne(options.codesign_tool, options, options.bundle_path);
}

// 只签 bundle：用于"主二进制必须保持与备份逐字节相同"的还原路径。
// 实测只签 bundle 不会改动内部二进制的字节与 CDHash，因此不会把刚还原的
// 文件重新写一遍——那样 CDHash 就回不到注入前的值了。
DylibInjectResult SignBundleOnly(const DylibInjectOptions& options) noexcept {
    if (options.bundle_path.empty()) return {};
    if (const auto result = RequireEntitlements(options); !result.Ok()) return result;
    return SignOne(options.codesign_tool, options, options.bundle_path);
}

// 把目标文件恢复成备份的逐字节副本，并只补签 bundle。
//
// 【为什么需要它】install 一旦让 patcher 动了目标文件，后续任何一步（LC 复核、
// 读备份签名、重签、落状态）失败都会留下一个"改过但没记状态"的二进制。下次
// status 会把这种状态判成不一致，用户也会拿到一个签不上/跑不起来的游戏。
// 失败即还原是这条路径唯一安全的收尾方式。
//
// 只签 bundle、不签主二进制：还原路径要求主二进制与备份逐字节相同（CDHash
// 才能回到注入前的值），对主二进制再跑一次 codesign 会改写文件。
DylibInjectResult RestoreFromBackup(const DylibInjectOptions& options,
                                    std::string& rollback_detail) noexcept {
    const auto backup_hash = ComputeSha256(options.backup_executable);
    const auto current_hash = ComputeSha256(options.target_executable);
    // 目标本来就和备份一致（patcher 在写之前就失败了）：不需要覆盖，也不需要
    // 补签 bundle。无谓的重签同样会动 bundle 的 CodeResources，能省则省。
    if (!backup_hash.empty() && current_hash == backup_hash) {
        rollback_detail = "target already matches backup; nothing to roll back";
        return {};
    }

    std::error_code ec;
    std::filesystem::copy_file(options.backup_executable, options.target_executable,
                               std::filesystem::copy_options::overwrite_existing, ec);
    if (ec) {
        rollback_detail = "rollback failed: cannot copy backup " +
                          options.backup_executable.string() + " over " +
                          options.target_executable.string() + ": " + ec.message();
        return Fail(DylibInjectError::BackupUnavailable, rollback_detail);
    }
    const auto restored_hash = ComputeSha256(options.target_executable);
    if (backup_hash.empty() || restored_hash != backup_hash) {
        rollback_detail = "rollback failed: restored binary does not match backup (expected " +
                          (backup_hash.empty() ? std::string("<unreadable>") : backup_hash) +
                          ", got " +
                          (restored_hash.empty() ? std::string("<unreadable>") : restored_hash) +
                          ")";
        return Fail(DylibInjectError::BackupMismatch, rollback_detail);
    }
    if (const auto result = SignBundleOnly(options); !result.Ok()) {
        rollback_detail =
            "rollback restored the binary but re-signing the bundle failed: " + result.message;
        return result;
    }
    rollback_detail = "rolled back to backup (" + backup_hash + ")";
    return {};
}

}  // namespace

std::filesystem::path DefaultStateDirectory() noexcept {
    const char* home = ::getenv("HOME");
    if (!home || !*home) return {};
    return std::filesystem::path(home) / "Library" / "Application Support" / "AuroraDrive";
}

std::int64_t LoadCommandRoomBytes(const std::filesystem::path& macho) noexcept {
    ParsedMachO parsed;
    std::string error;
    if (!ParseMachO(macho, parsed, error)) return -1;
    return parsed.room;
}

TargetArchInfo ProbeTargetArchitecture(const std::filesystem::path& macho) noexcept {
    return InspectTargetArchitecture(macho);
}

DylibInjectResult ReadCodeSignature(const std::filesystem::path& target,
                                    const std::filesystem::path& codesign_tool,
                                    CodeSignatureInfo& signature) noexcept {
    return ReadSignature(target, codesign_tool, signature);
}

DylibInstallStatus QueryDylibInstallStatus(const DylibInjectOptions& options) noexcept {
    DylibInstallStatus status;
    // 单独判备份本身：patcher/codesign 缺失不该让"备份是否就位"这个事实失真。
    status.backup_available = FileExists(options.backup_executable);

    // 架构事实先于解析给出：FAT/arm64e 是"连预检都过不去"的两类目标，
    // 调用方应能直接从 status 读出来，而不是从一句 parse error 里猜。
    const auto arch = InspectTargetArchitecture(options.target_executable);
    status.target_is_fat_binary = arch.is_fat_binary;
    status.target_is_arm64e = arch.is_arm64e;

    ParsedMachO parsed;
    std::string parse_error;
    if (arch.error != DylibInjectError::None) {
        status.findings.push_back(arch.message);
    } else if (ParseMachO(options.target_executable, parsed, parse_error)) {
        const auto expected = options.dylib_path.lexically_normal().string();
        for (const auto& entry : parsed.load_dylib_paths) {
            if (entry == expected) {
                status.dylib_registered = true;
                break;
            }
        }
    } else {
        status.findings.push_back(parse_error);
    }

    DylibInjectState state;
    bool state_present = false;
    if (const auto result = LoadState(options, state, state_present); !result.Ok()) {
        status.findings.push_back(result.message);
    }
    status.state_present = state_present;
    status.state_cd_hash = state.installed_cd_hash;
    status.state_macho_sha256 = state.installed_macho_sha256;

    CodeSignatureInfo signature;
    if (const auto result = ReadSignature(options.target_executable, options.codesign_tool,
                                          signature);
        result.Ok()) {
        status.current_cd_hash = signature.cd_hash;
    } else {
        status.findings.push_back(result.message);
    }
    status.current_macho_sha256 = ComputeSha256(options.target_executable);
    const auto backup_hash = ComputeSha256(options.backup_executable);
    status.binary_matches_backup = !backup_hash.empty() &&
                                   status.current_macho_sha256 == backup_hash;

    CodeSignatureInfo backup_signature;
    if (ReadSignature(options.backup_executable, options.codesign_tool, backup_signature).Ok()) {
        status.signature_changed_since_backup =
            !signature.cd_hash.empty() && signature.cd_hash != backup_signature.cd_hash;
    }
    status.signature_matches_state = state_present &&
                                     signature.cd_hash == state.installed_cd_hash;

    // TCC 失效的判据是"签名身份变了"，与状态文件是否齐全无关。状态丢了
    // 也不能掩盖这个事实，否则用户会以为权限还在，结果照样弹窗。
    status.tcc_invalidation_expected = status.signature_changed_since_backup;
    if (status.state_present && !status.signature_matches_state) {
        status.findings.emplace_back(
            "current CDHash differs from the recorded one; a new signature means macOS will "
            "ask for TCC permissions again");
    }
    if (status.dylib_registered && status.binary_matches_backup) {
        status.findings.emplace_back(
            "dylib is registered but the binary equals the backup; the state is inconsistent");
    }
    return status;
}

DylibInjectResult InstallDylib(const DylibInjectOptions& options) noexcept {
    if (const auto result = ValidateCommon(options, /*require_patcher=*/true); !result.Ok()) {
        return result;
    }
    if (!FileExists(options.dylib_path)) {
        return Fail(DylibInjectError::InvalidOptions,
                    "dylib not found: " + options.dylib_path.string());
    }
    if (options.entitlements_path.empty() || !FileExists(options.entitlements_path)) {
        return Fail(DylibInjectError::InvalidOptions,
                    "entitlements file must be supplied by the caller and exist: " +
                        options.entitlements_path.string());
    }

    // FAT/arm64e 预检必须发生在 patcher 之前：patcher 按 thin 布局改写，
    // 对 FAT 会写错 slice；对 arm64e 则没有验证过任何签名/指针语义。
    const auto arch = InspectTargetArchitecture(options.target_executable);
    if (arch.error != DylibInjectError::None) {
        return Fail(arch.error, arch.message);
    }

    ParsedMachO parsed;
    std::string parse_error;
    if (!ParseMachO(options.target_executable, parsed, parse_error)) {
        return Fail(DylibInjectError::NotMachO, parse_error);
    }
    // 只接受 MH_EXECUTE：把 LC_LOAD_DYLIB 插进 dylib / bundle 会破坏那个
    // 文件，而 patcher 本身只校验 magic，拦不住这种误指。
    constexpr std::uint32_t kMachOFileTypeExecute = 0x2u;
    if (parsed.file_type != kMachOFileTypeExecute) {
        return Fail(DylibInjectError::InvalidOptions,
                    "target is not a Mach-O executable (filetype=" +
                        std::to_string(parsed.file_type) + "): " +
                        options.target_executable.string());
    }
    const auto expected = options.dylib_path.lexically_normal().string();
    const bool already_registered =
        std::find(parsed.load_dylib_paths.begin(), parsed.load_dylib_paths.end(), expected) !=
        parsed.load_dylib_paths.end();

    // 如果二进制已被别人插过同一条 LC，这里不能再签名：CDHash 一变，TCC
    // 权限就要重来一遍。幂等的实质是"签名冻结"，不是"反复调用 codesign"。
    if (already_registered) {
        DylibInjectState state;
        bool state_present = false;
        if (const auto result = LoadState(options, state, state_present); !result.Ok()) {
            return result;
        }
        CodeSignatureInfo signature;
        if (const auto result = ReadSignature(options.target_executable, options.codesign_tool,
                                              signature);
            !result.Ok()) {
            return result;
        }
        if (state_present && signature.cd_hash == state.installed_cd_hash) {
            DylibInjectResult ok;
            ok.message = "dylib already registered and signature matches state; no re-sign";
            return ok;
        }
        // 有 LC 但没有可靠状态：可能是上一次手工注入留下的。告诉调用方现状，
        // 而不是盲目重签或改文件。
        return Fail(DylibInjectError::AlreadyInjected,
                    "dylib already registered but no matching state/CDHash; refusing to re-sign "
                    "because that would invalidate TCC permissions. Restore from backup first if "
                    "a fresh install is needed");
    }

    const std::int64_t needed = static_cast<std::int64_t>(
        (kDylibCommandFixedSize + expected.size() + 1 + 7) & ~std::size_t{7});
    if (parsed.room < 0) {
        return Fail(DylibInjectError::NotMachO,
                    "cannot locate load-command hole in " + options.target_executable.string());
    }
    if (parsed.room < needed) {
        return Fail(DylibInjectError::NoLoadCommandRoom,
                    "load-command hole too small for " + expected + ": need " +
                        std::to_string(needed) + ", have " + std::to_string(parsed.room));
    }

    // 复用已实测的 patcher：它把空洞、对齐、ncmds/sizeofcmds 与撤销都做对了。
    //
    // 从这里开始目标文件可能已经被改写（patcher 中途失败也会留下半改状态），
    // 所以之后任何失败都必须先还原再返回，不能把改过但没记状态的二进制留在盘上。
    const auto fail_with_rollback = [&options](DylibInjectResult failure) {
        std::string rollback_detail;
        const auto rollback = RestoreFromBackup(options, rollback_detail);
        failure.message += "; ";
        failure.message += rollback_detail;
        if (!rollback.Ok()) {
            failure.message += " (rollback did NOT complete; target may be inconsistent)";
        }
        return failure;
    };

    const auto patch = RunCommand({"/usr/bin/python3", options.patcher_script.string(),
                                   options.target_executable.string(), "add", expected});
    if (patch.exit_code != 0) {
        return fail_with_rollback(
            Fail(DylibInjectError::PatchFailure,
                 "patcher failed to add LC_LOAD_DYLIB to " + options.target_executable.string() +
                     ": " + patch.output,
                 patch.exit_code));
    }

    ParsedMachO after;
    if (!ParseMachO(options.target_executable, after, parse_error) ||
        std::find(after.load_dylib_paths.begin(), after.load_dylib_paths.end(), expected) ==
            after.load_dylib_paths.end()) {
        return fail_with_rollback(Fail(
            DylibInjectError::PatchFailure,
            "patcher reported success but the LC is absent; game binary may be corrupt: " +
                options.target_executable.string()));
    }

    DylibInjectState state;
    bool state_present = false;
    if (const auto result = LoadState(options, state, state_present); !result.Ok()) {
        return fail_with_rollback(result);
    }
    CodeSignatureInfo backup_signature;
    if (const auto result = ReadSignature(options.backup_executable, options.codesign_tool,
                                          backup_signature);
        !result.Ok()) {
        return fail_with_rollback(result);
    }
    state.original_cd_hash = backup_signature.cd_hash;
    state.original_macho_sha256 = ComputeSha256(options.backup_executable);

    // LC 确实变了一次，签名必须重来；这是整个流程里唯一允许重签的地方。
    if (const auto result = SignAfterBinaryChange(options); !result.Ok()) {
        return fail_with_rollback(result);
    }

    CodeSignatureInfo installed_signature;
    if (const auto result = ReadSignature(options.target_executable, options.codesign_tool,
                                          installed_signature);
        !result.Ok()) {
        return fail_with_rollback(result);
    }
    state.installed_cd_hash = installed_signature.cd_hash;
    state.installed_macho_sha256 = ComputeSha256(options.target_executable);
    state.dylib_path = expected;
    state.installed_unix_seconds = std::chrono::seconds(std::time(nullptr)).count();
    if (const auto result = SaveState(options, state); !result.Ok()) {
        return fail_with_rollback(result);
    }

    DylibInjectResult success;
    success.message = "installed LC_LOAD_DYLIB and signed once; CDHash=" +
                      installed_signature.cd_hash;
    return success;
}

DylibInjectResult UninstallDylib(const DylibInjectOptions& options) noexcept {
    // 还原只需要备份 + codesign：patcher 缺失不应阻止用户从注入态退出来。
    if (const auto result = ValidateCommon(options, /*require_patcher=*/false); !result.Ok()) {
        return result;
    }

    // 从备份按字节恢复，而不是 remove LC 后再签一次：重签结果虽然实测
    // 确定，但文件系统里真正要保证的是"和已知可运行的原始二进制相同"。
    const auto backup_hash = ComputeSha256(options.backup_executable);
    if (backup_hash.empty()) {
        return Fail(DylibInjectError::BackupUnavailable,
                    "cannot hash backup: " + options.backup_executable.string());
    }
    std::error_code ec;
    std::filesystem::copy_file(options.backup_executable, options.target_executable,
                               std::filesystem::copy_options::overwrite_existing, ec);
    if (ec) {
        return Fail(DylibInjectError::BackupUnavailable,
                    "cannot restore game binary from " + options.backup_executable.string() +
                        " to " + options.target_executable.string() + ": " + ec.message());
    }
    const auto restored_hash = ComputeSha256(options.target_executable);
    if (restored_hash != backup_hash) {
        return Fail(DylibInjectError::BackupMismatch,
                    "restored binary does not match backup; expected " + backup_hash +
                        ", got " + restored_hash);
    }
    // 只补签 bundle：主二进制必须保持与备份逐字节相同，而注入时的 bundle
    // 签名指向的 CDHash 已经不是现在这个，不补签会被判 Code Signature Invalid。
    if (const auto result = SignBundleOnly(options); !result.Ok()) return result;
    return RemoveState(options);
}

}  // namespace anomaly::launcher::macos