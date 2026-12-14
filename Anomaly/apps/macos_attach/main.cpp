// anomaly-attach：预检、等待游戏进程、通过特权代理装载并读回目标镜像列表。
#include "anomaly/launcher/inject_macos.hpp"
#include "privilege_agent_client.hpp"

#include <libproc.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <signal.h>

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <limits>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

namespace {

struct Options final {
    std::uint32_t pid{};
    std::uint32_t wait_seconds{90};
    std::filesystem::path dylib_path;
    bool check_only{};
    bool help{};
    bool valid{true};
};

void Usage() {
    std::printf(
        "usage: anomaly-attach --pid <pid> [--dylib <path>] [--wait-seconds <seconds>] [--check]\n"
        "       anomaly-attach --help\n"
        "\n"
        "  --pid <pid>    游戏进程；不存在时等待白名单游戏进程出现\n"
        "  --dylib <path> 要注入的 dylib，默认取本工具旁边的 bin/Anomaly/Anomaly.Core.dylib\n"
        "  --wait-seconds 等待上限，默认 90 秒；0 表示不等待\n"
        "  --check        只读检查目标架构和 dylib，不连接特权代理\n");
}

std::uint64_t ParseU64(const char* text, bool& valid) {
    valid = false;
    if (text == nullptr || *text == '\0' || *text == '-') return 0;
    errno = 0;
    char* end{};
    const unsigned long long value = std::strtoull(text, &end, 0);
    if (errno == ERANGE || end == text || *end != '\0') return 0;
    valid = true;
    return value;
}

// 默认 dylib 与本工具同属一个构建树：build-macos/anomaly-attach 旁边就是
// build-macos/bin/Anomaly/Anomaly.Core.dylib。部署到别处时用 --dylib 显式指定。
std::filesystem::path DefaultCorePath() {
    std::uint32_t size = 4096;
    std::string buffer(size, '\0');
    if (_NSGetExecutablePath(buffer.data(), &size) != 0) return {};
    buffer.resize(std::strlen(buffer.c_str()));
    std::error_code ec;
    const auto executable = std::filesystem::weakly_canonical(buffer, ec);
    if (ec) return {};
    return executable.parent_path() / "bin" / "Anomaly" / "Anomaly.Core.dylib";
}

Options Parse(int argc, char** argv) {
    Options options;
    for (int index = 1; index < argc; ++index) {
        const std::string_view argument = argv[index];
        const auto next = [&argc, &argv, &index]() -> const char* {
            return index + 1 < argc ? argv[++index] : nullptr;
        };
        if (argument == "--pid") {
            bool valid{};
            const auto value = ParseU64(next(), valid);
            if (!valid || value == 0 ||
                value > static_cast<std::uint64_t>(std::numeric_limits<int>::max())) {
                std::printf("[x] --pid requires a positive process id\n");
                options.valid = false;
            } else {
                options.pid = static_cast<std::uint32_t>(value);
            }
        } else if (argument == "--wait-seconds") {
            bool valid{};
            const auto value = ParseU64(next(), valid);
            if (!valid || value > static_cast<std::uint64_t>(std::numeric_limits<int>::max())) {
                std::printf("[x] --wait-seconds requires a nonnegative number of seconds\n");
                options.valid = false;
            } else {
                options.wait_seconds = static_cast<std::uint32_t>(value);
            }
        } else if (argument == "--dylib") {
            const char* value = next();
            if (value == nullptr || *value == '\0') {
                std::printf("[x] --dylib requires a path\n");
                options.valid = false;
            } else {
                options.dylib_path = value;
            }
        } else if (argument == "--check") {
            options.check_only = true;
        } else if (argument == "--help" || argument == "-h") {
            options.help = true;
        } else {
            std::printf("[x] unknown argument: %s\n", std::string(argument).c_str());
            options.valid = false;
        }
    }
    if (!options.valid) return options;
    if (options.help) return options;
    if (options.pid == 0) {
        std::printf("[x] --pid is required\n");
        options.valid = false;
        return options;
    }
    if (options.dylib_path.empty()) options.dylib_path = DefaultCorePath();
    if (options.dylib_path.empty()) {
        std::printf("[x] cannot resolve the default dylib path; pass --dylib\n");
        options.valid = false;
    }
    return options;
}

const char* ErrorName(anomaly::launcher::macos::DylibInjectError error) {
    using anomaly::launcher::macos::DylibInjectError;
    switch (error) {
        case DylibInjectError::None: return "none";
        case DylibInjectError::InvalidOptions: return "invalid-options";
        case DylibInjectError::TargetUnavailable: return "target-unavailable";
        case DylibInjectError::BackupUnavailable: return "backup-unavailable";
        case DylibInjectError::BackupMismatch: return "backup-mismatch";
        case DylibInjectError::NotMachO: return "not-macho";
        case DylibInjectError::FatBinaryUnsupported: return "fat-binary-unsupported";
        case DylibInjectError::Arm64eUnsupported: return "arm64e-unsupported";
        case DylibInjectError::UnsupportedArchitecture: return "unsupported-architecture";
        case DylibInjectError::NoLoadCommandRoom: return "no-load-command-room";
        case DylibInjectError::PatchFailure: return "patch-failure";
        case DylibInjectError::Unsigned: return "unsigned";
        case DylibInjectError::SignFailure: return "sign-failure";
        case DylibInjectError::PermissionDenied: return "permission-denied";
        case DylibInjectError::AlreadyInjected: return "already-injected";
        case DylibInjectError::NotInstalled: return "not-installed";
        case DylibInjectError::StateCorrupt: return "state-corrupt";
        case DylibInjectError::ToolFailure: return "tool-failure";
    }
    return "unknown";
}

// 取目标进程的可执行文件路径。只读，不碰目标状态。
std::filesystem::path TargetExecutablePath(std::uint32_t pid, std::string& error) {
    char path[PROC_PIDPATHINFO_MAXSIZE]{};
    if (proc_pidpath(static_cast<int>(pid), path, sizeof(path)) <= 0) {
        error = "proc_pidpath failed for pid " + std::to_string(pid) + ": " +
                std::strerror(errno);
        return {};
    }
    return std::filesystem::path(path);
}

// 与代理的目标白名单一致，只接受两个游戏 bundle 的确切可执行文件后缀。
bool AllowedGamePath(const std::filesystem::path& path) {
    const std::string_view value = path.native();
    for (const std::string_view suffix : {"/异环.app/Contents/MacOS/异环",
                                          "/异环_nosandbox.app/Contents/MacOS/异环"}) {
        if (value.size() >= suffix.size() &&
            value.substr(value.size() - suffix.size()) == suffix) return true;
    }
    return false;
}

bool WaitForTarget(std::uint32_t& pid, std::filesystem::path& path,
                   std::uint32_t wait_seconds, std::string& error) {
    path = TargetExecutablePath(pid, error);
    if (!path.empty()) return true;
    // 存在但无法读路径的 PID 不能当作“尚未启动”，更不能替换成另一个目标。
    if (::kill(static_cast<pid_t>(pid), 0) == 0 || errno != ESRCH || wait_seconds == 0) return false;
    std::printf("[wait] pid=%u absent; polling whitelisted game processes for up to %us\n",
                pid, wait_seconds);
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(wait_seconds);
    for (;;) {
        const int required = proc_listpids(PROC_ALL_PIDS, 0, nullptr, 0);
        if (required <= 0) {
            error = "proc_listpids failed: " + std::string(std::strerror(errno));
            return false;
        }
        std::vector<pid_t> pids(static_cast<std::size_t>(required) / sizeof(pid_t) + 64);
        const int received = proc_listpids(PROC_ALL_PIDS, 0, pids.data(),
                                          static_cast<int>(pids.size() * sizeof(pid_t)));
        if (received <= 0) {
            error = "proc_listpids failed: " + std::string(std::strerror(errno));
            return false;
        }
        std::uint32_t candidate{};
        for (std::size_t index = 0; index < static_cast<std::size_t>(received) / sizeof(pid_t); ++index) {
            if (pids[index] <= 0) continue;
            std::string ignored;
            const auto executable = TargetExecutablePath(static_cast<std::uint32_t>(pids[index]), ignored);
            if (!AllowedGamePath(executable)) continue;
            if (candidate != 0) {
                error = "multiple whitelisted game processes found; pass an existing --pid";
                return false;
            }
            candidate = static_cast<std::uint32_t>(pids[index]);
            path = executable;
        }
        if (candidate != 0) {
            pid = candidate;
            return true;
        }
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) {
            error = "timed out waiting for a whitelisted game process after " +
                    std::to_string(wait_seconds) + "s";
            return false;
        }
        std::this_thread::sleep_for(std::min(deadline - now,
            std::chrono::steady_clock::duration(std::chrono::milliseconds(100))));
    }
}

bool ReadTarget(std::uint32_t pid, std::uint64_t address, void* buffer,
                std::size_t size, std::string& error) {
    std::size_t received{};
    if (!anomaly::platform::macos::AgentReadMemory(pid, address, buffer, size, received)) {
        error = anomaly::platform::macos::AgentLastError();
        return false;
    }
    if (received != size) {
        error = "short agent READ: expected " + std::to_string(size) +
                " bytes, received " + std::to_string(received);
        return false;
    }
    return true;
}

constexpr std::size_t kDyldInfoSize = offsetof(dyld_all_image_infos, infoArrayChangeTimestamp) +
                                      sizeof(std::uint64_t);
constexpr std::size_t kMaxAgentRead = 4 * 1024 * 1024;

bool ImagePathMatches(std::uint32_t pid, std::uint64_t address, const std::string& expected,
                      bool& matches, std::string& error) {
    matches = false;
    for (std::size_t offset = 0; offset <= expected.size();) {
        char bytes[128]{};
        // 其他镜像的短路径可能紧邻未映射页，不跨 4 KiB 边界读取。
        const auto size = std::min({sizeof(bytes), expected.size() + 1 - offset,
                                   static_cast<std::size_t>(4096 - ((address + offset) & 4095))});
        if (!ReadTarget(pid, address + offset, bytes, size, error)) return false;
        if (std::memcmp(bytes, expected.c_str() + offset, size) != 0) return true;
        offset += size;
    }
    matches = true;
    return true;
}

bool VerifyCoreImage(std::uint32_t pid, const std::string& core_path,
                     std::uint64_t& load_address, std::string& error) {
    // AgentTaskForPid 不传递 task port；task_info 只能查询客户端自身。
    // 当前 macOS 将 dyld 的 all_image_infos 放在 shared cache 中。本次只支持
    // 与客户端使用相同 UUID、相同映射基址的 cache，先验证目标结构的自指针和
    // cache 身份，再使用其镜像列表；不同布局明确失败，不能把本地列表当成目标。
    task_dyld_info_data_t local_task{};
    mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_DYLD_INFO, reinterpret_cast<task_info_t>(&local_task),
                  &count) != KERN_SUCCESS || local_task.all_image_info_addr == 0 ||
        local_task.all_image_info_size < kDyldInfoSize) {
        error = "cannot obtain this arm64 client's dyld metadata";
        return false;
    }
    const auto* local = reinterpret_cast<const dyld_all_image_infos*>(local_task.all_image_info_addr);
    if (local->version < 15 || local->sharedCacheBaseAddress == 0 ||
        local_task.all_image_info_addr < local->sharedCacheBaseAddress) {
        error = "this macOS dyld layout is unsupported by the agent READ-only verifier";
        return false;
    }
    const auto infos_address = local_task.all_image_info_addr;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
    do {
        dyld_all_image_infos before{};
        if (!ReadTarget(pid, infos_address, &before, kDyldInfoSize, error)) {
            error = "cannot read target dyld metadata at the shared-cache address: " + error;
            return false;
        }
        if (before.version < 15 ||
            reinterpret_cast<std::uint64_t>(before.dyldAllImageInfosAddress) != infos_address ||
            before.sharedCacheBaseAddress != local->sharedCacheBaseAddress ||
            std::memcmp(before.sharedCacheUUID, local->sharedCacheUUID, sizeof(before.sharedCacheUUID)) != 0 ||
            before.infoArrayCount > kMaxAgentRead / sizeof(dyld_image_info)) {
            error = "target dyld metadata/cache UUID/base differs; the current agent protocol "
                    "does not expose target TASK_DYLD_INFO";
            return false;
        }
        if (before.infoArray != nullptr) {
            std::vector<dyld_image_info> images(before.infoArrayCount);
            if (!images.empty() && !ReadTarget(pid, reinterpret_cast<std::uint64_t>(before.infoArray),
                images.data(), images.size() * sizeof(dyld_image_info), error)) return false;
            std::uint64_t found{};
            for (const auto& image : images) {
                if (image.imageFilePath == nullptr) continue;
                bool matches{};
                if (!ImagePathMatches(pid, reinterpret_cast<std::uint64_t>(image.imageFilePath),
                                      core_path, matches, error)) return false;
                if (matches) {
                    found = reinterpret_cast<std::uint64_t>(image.imageLoadAddress);
                    break;
                }
            }
            dyld_all_image_infos after{};
            if (!ReadTarget(pid, infos_address, &after, kDyldInfoSize, error)) return false;
            if (before.infoArray == after.infoArray && before.infoArrayCount == after.infoArrayCount &&
                before.infoArrayChangeTimestamp == after.infoArrayChangeTimestamp) {
                if (found == 0) {
                    error = "Core is absent from the target's stable dyld image list: " + core_path;
                    return false;
                }
                load_address = found;
                return true;
            }
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
    } while (std::chrono::steady_clock::now() < deadline);
    error = "target dyld image list remained busy for 5s; Core could not be verified";
    return false;
}

}  // namespace

int main(int argc, char** argv) {
    std::setvbuf(stdout, nullptr, _IOLBF, 0);
    const Options options = Parse(argc, argv);
    if (options.help) {
        Usage();
        return 0;
    }
    if (!options.valid) {
        Usage();
        return 2;
    }

    std::printf("[1/4 preflight] requested pid=%u dylib=%s\n", options.pid, options.dylib_path.c_str());

    // ── 预检 1：dylib 必须存在且是文件 ──
    std::error_code ec;
    if (!std::filesystem::is_regular_file(options.dylib_path, ec) || ec) {
        std::printf("[x] dylib not found: %s\n", options.dylib_path.c_str());
        return 3;
    }
    const auto core_path = std::filesystem::canonical(options.dylib_path, ec).string();
    if (ec || core_path.size() >= sizeof(anomaly::platform::macos::AagRequest::path)) {
        std::printf("[x] cannot send canonical dylib path (wire limit 511 bytes): %s\n",
                    ec ? ec.message().c_str() : core_path.c_str());
        return 3;
    }

    std::printf("[2/4 wait] resolving target process (timeout=%us)\n", options.wait_seconds);
    std::uint32_t pid = options.pid;
    std::string path_error;
    std::filesystem::path target_path;
    if (!WaitForTarget(pid, target_path, options.wait_seconds, path_error)) {
        std::printf("[x] %s\n", path_error.c_str());
        return 3;
    }
    std::printf("[preflight] target pid=%u executable=%s\n", pid, target_path.c_str());
    if (!AllowedGamePath(target_path)) {
        std::printf("[x] target executable is outside the game bundle whitelist\n");
        return 4;
    }
    // RunDlopen 的 trampoline 不处理 arm64e；在任何特权请求之前拒绝。
    const auto arch = anomaly::launcher::macos::ProbeTargetArchitecture(target_path);
    std::printf("target arch: fat=%d arm64=%d arm64e=%d\n", arch.is_fat_binary ? 1 : 0,
                arch.is_arm64 ? 1 : 0, arch.is_arm64e ? 1 : 0);
    if (arch.error != anomaly::launcher::macos::DylibInjectError::None) {
        std::printf("[x] target rejected by preflight: error=%s message=%s\n",
                    ErrorName(arch.error), arch.message.c_str());
        return 4;
    }

    if (options.check_only) {
        std::printf("[ok] static preflight passed; no agent request sent\n");
        return 0;
    }

    std::printf("[3/4 RunDlopen] pid=%u dylib=%s\n", pid, core_path.c_str());
    std::uint64_t handle{};
    std::string error;
    if (!anomaly::platform::macos::AgentRunDlopen(pid, core_path, handle, error) || handle == 0) {
        std::printf("[x] RunDlopen failed: %s\n", error.empty() ? "agent returned a null handle" : error.c_str());
        return 6;
    }
    std::printf("[4/4 verify] agent handle=0x%llx; reading target dyld image list\n",
                static_cast<unsigned long long>(handle));
    std::uint64_t load_address{};
    if (!VerifyCoreImage(pid, core_path, load_address, error)) {
        std::printf("[x] Core image verification failed: %s\n", error.c_str());
        return 7;
    }
    std::printf("[ok] Core is in target dyld image list at 0x%llx; startup runs asynchronously\n",
                static_cast<unsigned long long>(load_address));
    return 0;
}
