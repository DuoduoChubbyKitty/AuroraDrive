// 异环 ESP 数据读取器（macOS，外部提权模式，不注入、不改游戏文件）
//
// 【为什么用外部提权而不是注入】
//   注入需要重签游戏二进制，每次游戏更新都要重做，而且修改了用户文件。
//   外部提权只做 mach_vm_read，不写任何东西到游戏进程，可以随时停掉。
//
// 【为什么要 sudo】
//   实测 task_for_pid 无特权返回 KERN_FAILURE(5)，sudo 后返回 0。
//   这是 macOS 的进程隔离，没有权限就读不到别人的内存。
//
// 用法：
//   sudo ./esp_read <pid>                       # 只打印到终端
//   sudo ./esp_read <pid> --json                # 写 /tmp/aurora_esp_frame.json
//   sudo ./esp_read <pid> --json out.json       # 写指定路径
//   sudo ./esp_read <pid> --json --viewport 1470x923
//
// 输出：每个实体一行，含类名与世界坐标（UE5 LWC 双精度）。
// JSON 里的 x/y/w/h 是**屏幕归一化坐标**（[0,1]，左上原点），不是像素。
// 视口纵横比默认沿用旧代码假设的 1470x923，可用 --viewport WxH 覆盖。
// 兼容别名：ESP_JSON_OUT=<path> 等价于 --json <path>（已不推荐使用）。

#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <libproc.h>

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <chrono>
#include <thread>

#include <cerrno>
#include <climits>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <algorithm>
#include <string>
#include <set>
#include <vector>

#include "esp_projection.h"
#include "esp_protocol.h"

namespace {

constexpr std::uint64_t kStaticBase = 0x100000000ULL;
constexpr std::uint64_t kTextSize = 0xfa4c000ULL;

// profile 里的符号定义（真机已验证）
struct SymbolPattern {
    const char* name;
    const char* pattern;   // 十六进制字节串，空格分隔
    std::uint64_t addend;
};

constexpr SymbolPattern kSymbols[] = {
    {"ue5.GObjects", "16 BB 08 B0 D6 82 2D 91 C9 26 40 B9 3F 01 08 6B "
                     "0D 01 00 54 09 3D 00 12 CA 0A 40 F9 08 FD 4D D3", 0x11760ca8ULL},
    {"ue5.GWorld", "68 AB 07 B0 08 C1 22 91", 0xf56cb78ULL},
    {"ue5.FNamePool", "C0 C6 08 B0 00 00 3E 91", 0x118d9510ULL},
};

// 没有字节签名的构建：直接用未剥离符号表里的 RVA（相对 __TEXT 的 0x100000000）。
// 1.6.1 的 nm 证据：
//   _GUObjectArray = 0x11348f560, _GWorld = 0x1134d42b0,
//   __ZL12NamePoolData = 0x113568100（FNamePool 对象；+0xd0=blocks 数组，与旧
//   esp_read 的 kNamePoolBlocksOffset=208 一致）。
// 运行时地址 = text_base（运行时 __TEXT 基址）+ RVA。
struct SymbolAddressProfile {
    const char* name;
    std::uint64_t gobjects_rva;
    std::uint64_t gworld_rva;
    std::uint64_t fnamepool_rva;
};

constexpr SymbolAddressProfile kSymbolAddressProfiles[] = {
    {"1.6.1", 0x1348f560ULL, 0x134d42b0ULL, 0x13568100ULL},
};

// 真机验证过的布局偏移（写错任何一项都会导致静默失效）
constexpr std::uint64_t kNamePoolBlocksOffset = 208;  // FNamePool blocks 数组起点
constexpr std::uint64_t kUStructPropertyLink = 112;   // UStruct -> 属性链头
constexpr std::uint64_t kFieldNext = 24;              // FField -> 下一个
constexpr std::uint64_t kFieldName = 32;              // FField -> FName 索引
constexpr std::uint64_t kPropertyOffsetInternal = 68; // FProperty -> 成员偏移
constexpr std::uint64_t kPropertyElementSize = 48;    // FProperty -> 元素字节数
constexpr std::uint64_t kUStructSuper = 64;           // UStruct -> 父类
constexpr std::uint64_t kObjectClass = 16;            // UObject -> UClass
constexpr std::uint64_t kObjectName = 24;             // UObject -> FName 索引
constexpr std::uint64_t kLevelActors = 160;           // ULevel -> Actors 数组
constexpr std::uint64_t kWorldPersistentLevel = 0x30;

mach_port_t g_task = MACH_PORT_NULL;
std::uint64_t g_name_pool = 0;

// 静默丢弃/读取失败计数：以前所有 continue 都不留痕迹，部分读取失败看起来
// 和「场景里本来就没东西」完全一样。这里只累计、结束时打印一次（不刷屏）。
struct ReadStats {
    std::uint64_t text_scan_read_failures = 0;
    std::uint64_t camera_candidates = 0;
    std::uint64_t camera_probe_failures = 0;
    std::uint64_t actor_pointer_unreadable = 0;
    std::uint64_t actor_class_unreadable = 0;
    std::uint64_t actor_class_name_unreadable = 0;
    std::uint64_t actor_location_unreadable = 0;
    std::uint64_t actor_location_nonfinite = 0;
    std::uint64_t entities_over_capacity = 0;
};
ReadStats g_stats;

bool ReadAt(std::uint64_t address, void* out, std::size_t size) {
    mach_vm_size_t got = 0;
    return mach_vm_read_overwrite(g_task, address, size,
                                  reinterpret_cast<mach_vm_address_t>(out), &got) == KERN_SUCCESS &&
           got == size;
}

std::vector<std::uint8_t> ParsePattern(const char* text) {
    std::vector<std::uint8_t> bytes;
    const char* cursor = text;
    unsigned int value = 0;
    while (std::sscanf(cursor, "%2x", &value) == 1) {
        bytes.push_back(static_cast<std::uint8_t>(value));
        cursor += 2;
        while (*cursor == ' ') ++cursor;
    }
    return bytes;
}

std::uint64_t ScanText(const std::vector<std::uint8_t>& needle, std::uint64_t text_base) {
    if (needle.empty()) return 0;
    const std::size_t nlen = needle.size();
    const std::size_t chunk = 8u << 20;
    std::vector<std::uint8_t> buffer(chunk + nlen);
    for (std::uint64_t offset = 0; offset + nlen < kTextSize; offset += chunk) {
        mach_vm_size_t want = chunk + nlen;
        if (offset + want > kTextSize) want = kTextSize - offset;
        mach_vm_size_t got = 0;
        if (mach_vm_read_overwrite(g_task, text_base + offset, want,
                                   reinterpret_cast<mach_vm_address_t>(buffer.data()),
                                   &got) != KERN_SUCCESS) {
            ++g_stats.text_scan_read_failures;
            continue;
        }
        for (std::size_t i = 0; i + nlen <= got; ++i) {
            if (std::memcmp(buffer.data() + i, needle.data(), nlen) == 0) {
                return text_base + offset + i;
            }
        }
    }
    return 0;
}

// FName 解析：FNamePool 的 blocks 数组里，每个 entry 是 2 字节 header + 变长字符串。
std::string ResolveName(std::uint32_t id) {
    if (g_name_pool == 0 || id == 0) return {};
    const std::uint32_t block_index = id >> 16;
    const std::uint32_t entry_index = id & 0xFFFF;
    std::uint64_t block = 0;
    if (!ReadAt(g_name_pool + kNamePoolBlocksOffset + std::uint64_t(block_index) * 8, &block, 8) ||
        block == 0) {
        return {};
    }
    const std::uint64_t entry = block + std::uint64_t(entry_index) * 2;
    std::uint16_t header = 0;
    if (!ReadAt(entry, &header, 2)) return {};
    const std::size_t length = header >> 6;
    const bool is_wide = (header & 1) != 0;
    if (length == 0 || length > 256) return {};
    if (!is_wide) {
        std::string text(length, '\0');
        if (!ReadAt(entry + 2, text.data(), length)) return {};
        return text;
    }
    std::vector<char16_t> wide(length);
    if (!ReadAt(entry + 2, wide.data(), length * 2)) return {};
    std::string text;
    text.reserve(length);
    for (char16_t code : wide) {
        text.push_back(code >= 32 && code < 127 ? static_cast<char>(code) : '?');
    }
    return text;
}

// 沿继承链查找属性的成员偏移；找不到返回 -1。
std::int32_t FindPropertyOffset(std::uint64_t object, const std::string& want) {
    std::uint64_t klass = 0;
    if (!ReadAt(object + kObjectClass, &klass, 8) || klass == 0) return -1;
    for (int depth = 0; depth < 20 && klass != 0; ++depth) {
        std::uint64_t field = 0;
        if (ReadAt(klass + kUStructPropertyLink, &field, 8) && field != 0) {
            std::vector<std::uint64_t> visited;
            while (field != 0) {
                if (std::find(visited.begin(), visited.end(), field) != visited.end()) break;
                visited.push_back(field);
                std::uint32_t name_index = 0;
                if (ReadAt(field + kFieldName, &name_index, 4) && ResolveName(name_index) == want) {
                    std::int32_t offset = 0;
                    if (ReadAt(field + kPropertyOffsetInternal, &offset, 4)) return offset;
                    return -1;
                }
                std::uint64_t next = 0;
                if (!ReadAt(field + kFieldNext, &next, 8) || next == 0) break;
                field = next;
            }
        }
        std::uint64_t parent = 0;
        if (!ReadAt(klass + kUStructSuper, &parent, 8)) break;
        klass = parent;
    }
    return -1;
}

bool ReadWorldLocation(std::uint64_t actor, double out[3]) {
    const std::int32_t root_offset = FindPropertyOffset(actor, "RootComponent");
    if (root_offset < 0) return false;
    std::uint64_t root = 0;
    if (!ReadAt(actor + root_offset, &root, 8) || root == 0) return false;
    const std::int32_t location_offset = FindPropertyOffset(root, "RelativeLocation");
    if (location_offset < 0) return false;
    // UE5 LWC：FVector 是 3×double（24 字节），不是 3×float。
    return ReadAt(root + location_offset, out, 24);
}

bool ReadActorClassName(std::uint64_t actor, std::string& class_name) {
    std::uint64_t klass = 0;
    if (!ReadAt(actor + kObjectClass, &klass, 8) || klass == 0) return false;
    std::uint32_t class_name_index = 0;
    if (!ReadAt(klass + kObjectName, &class_name_index, 4)) return false;
    class_name = ResolveName(class_name_index);
    return !class_name.empty();
}

// 从 APlayerCameraManager::CameraCachePrivate 读取当前 POV。
// UE5: FCameraCacheEntry { float TimeStamp; FMinimalViewInfo POV; }
//      FMinimalViewInfo = FVector Location (3×double), FRotator Rotation (3×double),
//      float FOV at +0x30。仓库内 Anomaly/.local/perf/allocbase.cpp:1250-1252
//      记录过本机实测布局：CameraCachePrivate + POV(16)，POV 内 Location@0、
//      Rotation@24（都是 3×double）、FOV@48。之前误写成 +8，读到的 rotation
//      是错位数据（1.6.1 实测 8634°）。
bool ReadCameraManagerPov(std::uint64_t manager, esp_tool::CameraPose& camera) {
    const std::int32_t cache_offset = FindPropertyOffset(manager, "CameraCachePrivate");
    if (cache_offset < 0) return false;
    constexpr std::uint64_t kPovOffset = 16;
    esp_tool::CameraPose loaded;
    if (!ReadAt(manager + cache_offset + kPovOffset, loaded.location, 24)) return false;
    if (!ReadAt(manager + cache_offset + kPovOffset + 24, loaded.rotation, 24)) return false;
    float fov = 90.0f;
    if (!ReadAt(manager + cache_offset + kPovOffset + 48, &fov, 4) ||
        !(fov > 20.0f && fov < 140.0f)) {
        fov = 90.0f;
    }
    for (int axis = 0; axis < 3; ++axis) {
        if (!std::isfinite(loaded.location[axis]) || !std::isfinite(loaded.rotation[axis])) {
            return false;
        }
    }
    // 错位读取时 rotation 会出现远超 FRotator 合理范围的值（实测 8634°）。
    // FRotator 的 Pitch 由引擎夹在 [-90,90]；Yaw/Roll 可能累积但不该达到数千度。
    if (std::fabs(loaded.rotation[0]) > 91.0 || std::fabs(loaded.rotation[1]) > 3600.0 ||
        std::fabs(loaded.rotation[2]) > 3600.0) {
        return false;
    }
    loaded.field_of_view_degrees = fov;
    loaded.valid = true;
    camera = loaded;
    return true;
}

// 选择真正用于 gameplay 的相机：PlayerController → PlayerCameraManager →
// CameraCachePrivate。旧代码扫到任意 "Camera" 类 Actor，1.6.1 上命中了远处的
// CineCameraActor，导致玩家附近 NPC 全部投影到屏幕外。
bool ReadPlayerCamera(std::uint64_t actors_ptr, std::uint32_t actor_count,
                      esp_tool::CameraPose& camera) {
    std::uint64_t controller = 0;
    std::string controller_class;
    std::uint64_t manager_actor = 0;
    for (std::uint32_t index = 0; index < actor_count; ++index) {
        std::uint64_t actor = 0;
        if (!ReadAt(actors_ptr + std::uint64_t(index) * 8, &actor, 8) || actor == 0) continue;
        std::string class_name;
        if (!ReadActorClassName(actor, class_name)) continue;
        if (controller == 0 && class_name.find("PlayerController") != std::string::npos &&
            class_name.find("Updater") == std::string::npos) {
            controller = actor;
            controller_class = class_name;
            ++g_stats.camera_candidates;
        }
        if (manager_actor == 0 && class_name.find("PlayerCameraManager") != std::string::npos) {
            manager_actor = actor;
        }
    }

    if (controller != 0) {
        const std::int32_t manager_offset = FindPropertyOffset(controller, "PlayerCameraManager");
        if (manager_offset >= 0) {
            std::uint64_t manager = 0;
            if (ReadAt(controller + manager_offset, &manager, 8) && manager != 0 &&
                ReadCameraManagerPov(manager, camera)) {
                std::printf("相机来源: PlayerController(%s) → PlayerCameraManager → CameraCachePrivate\n",
                            controller_class.c_str());
                return true;
            }
        }
        ++g_stats.camera_probe_failures;
    }
    if (manager_actor != 0 && ReadCameraManagerPov(manager_actor, camera)) {
        std::printf("相机来源: 关卡内 PlayerCameraManager Actor → CameraCachePrivate\n");
        return true;
    }
    if (manager_actor != 0) ++g_stats.camera_probe_failures;
    return false;
}

// ── CLI ──────────────────────────────────────────────────────────────────
// 视口宽高比默认沿用旧代码里写死的 1470×923 投影视口（只取宽高比）。
// 归一化坐标本身不依赖像素；如果实际游戏视口/全屏显示比例不同，用
// --viewport WxH 覆盖。浮层把 [0,1] 映射到主显示器的 CGDisplayBounds，
// 因此只有「游戏视口 = 主显示器全屏」时两者才严格对齐。
constexpr double kDefaultViewportAspect = 1470.0 / 923.0;

struct ReadOptions {
    int pid = 0;
    bool json_enabled = false;
    std::string json_path = esp_tool::kDefaultJsonPath;
    bool json_path_explicit = false;
    double viewport_aspect = kDefaultViewportAspect;
    // 空 = 用旧字节签名扫描（旧构建兼容）；非空 = 按该构建的符号表 RVA 定位。
    std::string symbol_profile;
};

void PrintUsage(const char* program) {
    std::printf(
        "用法: sudo %s <游戏pid> [--json [输出路径]] [--viewport WxH] [--symbol-profile 1.6.1]\n"
        "\n"
        "  --json [path]    写 JSON（默认 %s；给 - 后面的路径则用该路径）\n"
        "                   不带 --json 时可通过兼容别名 ESP_JSON_OUT=<path> 开启\n"
        "  --viewport WxH   投影纵横比（默认 1470x923，只影响 x/y 比例，不影响像素）\n"
        "  --symbol-profile 1.6.1  用该构建符号表地址替代旧字节签名（新客户端需要）\n"
        "  -h, --help       显示本帮助\n"
        "\n"
        "JSON 坐标是屏幕归一化 [0,1]（左上原点），不是像素。\n",
        program, esp_tool::kDefaultJsonPath);
}

bool ParseViewportAspect(const char* text, double& aspect) {
    char* end = nullptr;
    errno = 0;
    const double width = std::strtod(text, &end);
    if (end == text || errno != 0 || !std::isfinite(width) || !(width > 0.0)) return false;
    if (*end != 'x' && *end != 'X' && *end != ':') return false;
    const char* height_text = end + 1;
    const double height = std::strtod(height_text, &end);
    if (end == height_text || *end != '\0' || !std::isfinite(height) || !(height > 0.0)) return false;
    if (width < 1.0 || height < 1.0 || width > 100000.0 || height > 100000.0) return false;
    aspect = width / height;
    return std::isfinite(aspect) && aspect > 0.0;
}

bool ParsePid(const char* text, int& pid) {
    char* end = nullptr;
    errno = 0;
    const long value = std::strtol(text, &end, 10);
    if (end == text || *end != '\0' || errno != 0 || value <= 0 || value > INT_MAX) return false;
    pid = static_cast<int>(value);
    return true;
}

// ── JSON 输出（原子替换，避免 esp_publish 读到半个文件）──────────────────
bool WriteJsonAtomically(const std::string& path, const std::string& content, std::string& error) {
    const std::string temporary = path + ".tmp." + std::to_string(static_cast<long>(getpid()));
    const int fd = ::open(temporary.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        error = std::string("打开临时文件失败: ") + std::strerror(errno);
        return false;
    }
    std::size_t written = 0;
    bool ok = true;
    while (written < content.size()) {
        const ssize_t n = ::write(fd, content.data() + written, content.size() - written);
        if (n < 0) {
            if (errno == EINTR) continue;
            error = std::string("写入失败: ") + std::strerror(errno);
            ok = false;
            break;
        }
        if (n == 0) {
            error = "写入失败: write 返回 0";
            ok = false;
            break;
        }
        written += static_cast<std::size_t>(n);
    }
    if (ok && ::close(fd) != 0) {
        error = std::string("关闭失败: ") + std::strerror(errno);
        ok = false;
    } else if (!ok) {
        ::close(fd);
    }
    if (ok && ::rename(temporary.c_str(), path.c_str()) != 0) {
        error = std::string("rename 失败: ") + std::strerror(errno);
        ok = false;
    }
    if (!ok) ::unlink(temporary.c_str());
    return ok;
}

std::string BuildJson(const std::vector<esp_tool::WireEntity>& entities,
                      bool reflection_ready, bool camera_valid) {
    std::string out;
    out += "{\n  \"reflectionReady\": ";
    out += reflection_ready ? "true" : "false";
    out += ",\n  \"cameraValid\": ";
    out += camera_valid ? "true" : "false";
    out += ",\n  \"invalid\": ";
    out += camera_valid ? "false" : "true";
    out += ",\n  \"entities\": [\n";
    for (std::size_t i = 0; i < entities.size(); ++i) {
        const esp_tool::WireEntity& e = entities[i];
        char prefix[320];
        std::snprintf(prefix, sizeof(prefix),
                      "    {\"x\": %.6f, \"y\": %.6f, \"w\": %.6f, \"h\": %.6f, "
                      "\"r\": %u, \"g\": %u, \"b\": %u, \"a\": %u, \"category\": %u, \"label\": ",
                      e.x, e.y, e.w, e.h, static_cast<unsigned>(e.r), static_cast<unsigned>(e.g),
                      static_cast<unsigned>(e.b), static_cast<unsigned>(e.a),
                      static_cast<unsigned>(e.category));
        out += prefix;
        // 标签来自游戏内存：先保证是合法 UTF-8，再做 JSON 转义。
        out += esp_tool::JsonEscape(esp_tool::EncodeLabel(e.label));
        out += (i + 1 < entities.size()) ? "},\n" : "}\n";
    }
    out += "  ]\n}\n";
    return out;
}

}  // namespace

// 类别按协议语义给：以前所有目标都写 3（item），是错的。
std::uint8_t CategoryForClass(const std::string& class_name) {
    if (class_name.find("CreatePlayer") != std::string::npos) return 4;  // 自车/玩家
    if (class_name.find("Monster") != std::string::npos) return 5;       // 危险目标
    return 2;                                                           // 行人/NPC
}

int main(int argc, char** argv) {
    ReadOptions options;
    for (int i = 1; i < argc; ++i) {
        const std::string argument = argv[i];
        if (argument == "--help" || argument == "-h") {
            PrintUsage(argv[0]);
            return 0;
        }
        if (argument == "--json") {
            options.json_enabled = true;
            if (i + 1 < argc && argv[i + 1][0] != '-') {
                options.json_path = argv[++i];
                options.json_path_explicit = true;
            }
        } else if (argument.rfind("--json=", 0) == 0) {
            options.json_enabled = true;
            options.json_path = argument.substr(7);
            options.json_path_explicit = true;
        } else if (argument == "--viewport") {
            if (i + 1 >= argc || !ParseViewportAspect(argv[++i], options.viewport_aspect)) {
                std::fprintf(stderr, "--viewport 需要一个正的 WxH（例如 1470x923）\n");
                return 1;
            }
        } else if (argument.rfind("--viewport=", 0) == 0) {
            if (!ParseViewportAspect(argument.c_str() + 11, options.viewport_aspect)) {
                std::fprintf(stderr, "--viewport 需要一个正的 WxH（例如 1470x923）\n");
                return 1;
            }
        } else if (argument == "--symbol-profile") {
            if (i + 1 >= argc || argv[i + 1][0] == '-') {
                std::fprintf(stderr, "--symbol-profile 需要一个配置名（例如 1.6.1）\n");
                return 1;
            }
            options.symbol_profile = argv[++i];
        } else if (argument.rfind("--symbol-profile=", 0) == 0) {
            options.symbol_profile = argument.substr(17);
            if (options.symbol_profile.empty()) {
                std::fprintf(stderr, "--symbol-profile 需要一个配置名（例如 1.6.1）\n");
                return 1;
            }
        } else if (!argument.empty() && argument[0] == '-' && argument != "-") {
            std::fprintf(stderr, "未知选项: %s\n", argument.c_str());
            PrintUsage(argv[0]);
            return 1;
        } else if (options.pid == 0) {
            if (!ParsePid(argument.c_str(), options.pid)) {
                std::fprintf(stderr, "无效的 pid: %s\n", argument.c_str());
                return 1;
            }
        } else {
            std::fprintf(stderr, "多余的位置参数: %s\n", argument.c_str());
            PrintUsage(argv[0]);
            return 1;
        }
    }
    if (options.pid == 0) {
        PrintUsage(argv[0]);
        return 1;
    }
    if (options.json_enabled && options.json_path.empty()) {
        std::fprintf(stderr, "--json 的路径不能为空\n");
        return 1;
    }
    // 兼容旧别名：只在没有 --json 路径时生效；显式 --json <path> 优先。
    if (const char* legacy = std::getenv("ESP_JSON_OUT"); legacy != nullptr && *legacy != '\0') {
        if (!options.json_enabled) {
            options.json_enabled = true;
            options.json_path = legacy;
        } else if (!options.json_path_explicit) {
            options.json_path = legacy;
        }
    }

    const int pid = options.pid;
    if (task_for_pid(mach_task_self(), pid, &g_task) != KERN_SUCCESS) {
        std::fprintf(stderr,
                     "task_for_pid(%d) 失败。读不到别的进程内存通常是权限问题，"
                     "请用 sudo 运行。\n", pid);
        return 2;
    }

    // 定位主二进制基址：读 mach_header 的魔数确认，但不能取第一个命中的
    // mach_header —— 进程里有很多 dylib，它们的 Mach-O 头也以 0xfeedfacf 开头。
    // 旧实现取第一个，1.6.1 上命中了别的映像，导致符号 slide 全错。
    // 优先用 libproc 把区域文件路径与主可执行路径比对；若拿不到路径，回退到
    // 最大的 mach_header 区域（主 __TEXT 明显大于任何 dylib）。
    std::uint64_t text_base = 0;
    {
        char main_path[PROC_PIDPATHINFO_MAXSIZE] = {};
        const bool have_main_path = proc_pidpath(pid, main_path, sizeof(main_path)) > 0;
        std::uint64_t fallback_base = 0;
        mach_vm_size_t fallback_size = 0;
        mach_vm_address_t address = 0;
        while (true) {
            mach_vm_size_t size = 0;
            vm_region_basic_info_data_64_t info;
            mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
            mach_port_t object = MACH_PORT_NULL;
            if (mach_vm_region(g_task, &address, &size, VM_REGION_BASIC_INFO_64,
                               reinterpret_cast<vm_region_info_t>(&info), &count, &object) != KERN_SUCCESS) {
                break;
            }
            if (size == 0) break;
            std::uint32_t magic = 0;
            if (ReadAt(address, &magic, 4) && magic == 0xfeedfacf) {
                char region_path[PROC_PIDPATHINFO_MAXSIZE] = {};
                const int region_path_length =
                    proc_regionfilename(pid, address, region_path, sizeof(region_path));
                if (have_main_path && region_path_length > 0 &&
                    std::strcmp(region_path, main_path) == 0) {
                    text_base = address;
                    break;
                }
                if (size > fallback_size) {
                    fallback_size = size;
                    fallback_base = address;
                }
            }
            address += size;
        }
        if (text_base == 0 && fallback_base != 0) {
            text_base = fallback_base;
            std::fprintf(stderr,
                         "未能按主可执行路径匹配映像，回退到最大的 Mach-O 区域 "
                         "(0x%llx, %llu 字节)\n",
                         static_cast<unsigned long long>(text_base),
                         static_cast<unsigned long long>(fallback_size));
        }
    }
    if (text_base == 0) {
        std::fprintf(stderr, "未能定位游戏主二进制基址\n");
        return 3;
    }

    std::uint64_t gobjects = 0, gworld = 0, name_pool = 0;
    if (!options.symbol_profile.empty()) {
        const SymbolAddressProfile* selected = nullptr;
        for (const auto& profile : kSymbolAddressProfiles) {
            if (options.symbol_profile == profile.name) {
                selected = &profile;
                break;
            }
        }
        if (selected == nullptr) {
            std::fprintf(stderr, "未知的 --symbol-profile: %s（可用: ",
                         options.symbol_profile.c_str());
            for (const auto& profile : kSymbolAddressProfiles) {
                std::fprintf(stderr, "%s ", profile.name);
            }
            std::fprintf(stderr, "）\n");
            return 4;
        }
        if (text_base < kStaticBase) {
            std::fprintf(stderr, "无法从 text_base=0x%llx 计算 slide（低于静态基址）\n",
                         static_cast<unsigned long long>(text_base));
            return 4;
        }
        const std::uint64_t slide = text_base - kStaticBase;
        // RVA 是相对镜像首选基址 0x100000000 的偏移；运行时地址必须加
        // Mach-O 头地址（= 首选基址 + slide），不能只加 slide。
        gobjects = text_base + selected->gobjects_rva;
        gworld = text_base + selected->gworld_rva;
        name_pool = text_base + selected->fnamepool_rva;
        std::printf("符号配置: %s（slide=0x%llx GUObjectArray=0x%llx GWorld=0x%llx "
                    "FNamePool=0x%llx）\n",
                    selected->name,
                    static_cast<unsigned long long>(slide),
                    static_cast<unsigned long long>(gobjects),
                    static_cast<unsigned long long>(gworld),
                    static_cast<unsigned long long>(name_pool));
    } else {
        for (const auto& symbol : kSymbols) {
            const std::uint64_t hit = ScanText(ParsePattern(symbol.pattern), text_base);
            if (hit == 0) {
                std::fprintf(stderr, "符号 %s 未命中（游戏版本可能已变化）\n", symbol.name);
                return 4;
            }
            const std::uint64_t address = hit + symbol.addend;
            if (std::strcmp(symbol.name, "ue5.GObjects") == 0) gobjects = address;
            else if (std::strcmp(symbol.name, "ue5.GWorld") == 0) gworld = address;
            else if (std::strcmp(symbol.name, "ue5.FNamePool") == 0) name_pool = address;
        }
    }
    (void)gobjects;
    g_name_pool = name_pool;

    std::uint64_t world = 0;
    if (!ReadAt(gworld, &world, 8) || world == 0) {
        std::fprintf(stderr, "GWorld 为空：游戏世界尚未加载\n");
        return 5;
    }
    std::uint64_t level = 0;
    if (!ReadAt(world + kWorldPersistentLevel, &level, 8) || level == 0) {
        std::fprintf(stderr, "PersistentLevel 为空\n");
        return 6;
    }
    std::uint64_t actors_ptr = 0;
    std::uint32_t actor_count = 0;
    if (!ReadAt(level + kLevelActors, &actors_ptr, 8) ||
        !ReadAt(level + kLevelActors + 8, &actor_count, 4) ||
        actors_ptr == 0 || actor_count == 0 || actor_count > 100000) {
        std::fprintf(stderr, "Actors 数组读取失败\n");
        return 7;
    }

    std::uint32_t world_name_index = 0;
    ReadAt(world + kObjectName, &world_name_index, 4);
    std::printf("世界=%s  实体数=%u\n\n", ResolveName(world_name_index).c_str(), actor_count);

    // 相机位姿（投影必需）：PlayerController → PlayerCameraManager →
    // CameraCachePrivate。旧实现扫“任意 Camera 类 Actor”，会选中远处的
    // CineCameraActor，导致玩家周围 NPC 投到屏幕外。
    esp_tool::CameraPose camera;
    if (!ReadPlayerCamera(actors_ptr, actor_count, camera)) {
        std::fprintf(stderr,
                     "未能读取 gameplay 相机（PlayerController/PlayerCameraManager/"
                     "CameraCachePrivate）\n");
    }
    if (camera.valid) {
        std::printf("相机: pos(%.1f, %.1f, %.1f) rot(%.1f, %.1f, %.1f) fov=%.1f（水平）\n\n",
                    camera.location[0], camera.location[1], camera.location[2],
                    camera.rotation[0], camera.rotation[1], camera.rotation[2],
                    camera.field_of_view_degrees);
    } else {
        std::printf("相机: 未找到（无法投影）\n\n");
    }

    std::vector<esp_tool::WireEntity> published;
    // 保留原来的 ±200px（旧 1470×923 视口）屏幕外剔除余量，换算为归一化。
    constexpr double kCullMargin = 200.0 / 923.0;

    int emitted = 0;
    std::set<std::string> seen_locations;
    for (std::uint32_t index = 0; index < actor_count; ++index) {
        std::uint64_t actor = 0;
        if (!ReadAt(actors_ptr + std::uint64_t(index) * 8, &actor, 8) || actor == 0) {
            ++g_stats.actor_pointer_unreadable;
            continue;
        }
        std::uint64_t klass = 0;
        if (!ReadAt(actor + kObjectClass, &klass, 8) || klass == 0) {
            ++g_stats.actor_class_unreadable;
            continue;
        }
        std::uint32_t class_name_index = 0;
        if (!ReadAt(klass + kObjectName, &class_name_index, 4)) {
            ++g_stats.actor_class_name_unreadable;
            continue;
        }
        const std::string class_name = ResolveName(class_name_index);
        if (class_name.empty() || class_name.rfind("Default__", 0) == 0) continue;

        // 只输出角色/载具这类可挂框的目标。
        const bool is_target = class_name.find("Character") != std::string::npos ||
                               class_name.find("Pawn") != std::string::npos ||
                               class_name.find("NPC") != std::string::npos ||
                               class_name.find("Monster") != std::string::npos ||
                               class_name.find("CreatePlayer") != std::string::npos;
        if (!is_target) continue;

        double location[3]{};
        if (!ReadWorldLocation(actor, location)) {
            ++g_stats.actor_location_unreadable;
            continue;
        }
        if (!std::isfinite(location[0]) || !std::isfinite(location[1]) ||
            !std::isfinite(location[2])) {
            ++g_stats.actor_location_nonfinite;
            continue;
        }
        // 1.6.1 实测同一 spawner 坐标出现 5 份；按世界坐标去重，避免重复框。
        char location_key[128];
        std::snprintf(location_key, sizeof(location_key), "%.1f,%.1f,%.1f",
                      location[0], location[1], location[2]);
        if (!seen_locations.insert(location_key).second) continue;
        std::printf("  %-34s (%9.1f, %9.1f, %9.1f)", class_name.c_str(),
                    location[0], location[1], location[2]);

        if (camera.valid) {
            esp_tool::ProjectedBox box;
            if (esp_tool::ProjectWorldToNormalizedBox(camera, location, options.viewport_aspect, box)) {
                std::printf("  → 归一化 (%.3f, %.3f) 框 %.3f×%.3f",
                            box.center_x, box.center_y, box.width, box.height);
                if (box.center_x > -kCullMargin && box.center_x < 1.0 + kCullMargin &&
                    box.center_y > -kCullMargin && box.center_y < 1.0 + kCullMargin) {
                    // 归一化契约下把框裁到屏幕 [0,1]：部分出屏的框只保留可见部分，
                    // 全部坐标（含右/下边）都留在 [0,1]，也满足消费者 R4 的合理范围。
                    const double left = std::max(0.0, box.center_x - box.width * 0.5);
                    const double top = std::max(0.0, box.center_y - box.height);
                    const double right = std::min(1.0, box.center_x + box.width * 0.5);
                    const double bottom = std::min(1.0, box.center_y);
                    if (right > left && bottom > top) {
                        if (published.size() < esp_tool::kMaxEntities) {
                            esp_tool::WireEntity entity;
                            entity.x = static_cast<float>(left);
                            entity.y = static_cast<float>(top);
                            entity.w = static_cast<float>(right - left);
                            entity.h = static_cast<float>(bottom - top);
                            entity.category = CategoryForClass(class_name);
                            entity.r = 255; entity.g = 80; entity.b = 80; entity.a = 230;
                            // 标签来自内存：合法 UTF-8 + 按字符边界截断到协议上限。
                            entity.label = esp_tool::EncodeLabel(class_name);
                            published.push_back(std::move(entity));
                        } else {
                            ++g_stats.entities_over_capacity;
                        }
                    }
                }
            } else {
                std::printf("  → 相机后方或投影不可用");
            }
        }
        std::printf("\n");
        ++emitted;
    }
    std::printf("\n共 %d 个可挂框实体\n", emitted);
    std::printf("读取诊断: 文本扫描读失败=%llu 相机候选=%llu 相机探测失败=%llu "
                "Actor指针读失败=%llu 类读失败=%llu 类名读失败=%llu 坐标读失败=%llu "
                "坐标非有限=%llu 超出容量丢弃=%llu\n",
                static_cast<unsigned long long>(g_stats.text_scan_read_failures),
                static_cast<unsigned long long>(g_stats.camera_candidates),
                static_cast<unsigned long long>(g_stats.camera_probe_failures),
                static_cast<unsigned long long>(g_stats.actor_pointer_unreadable),
                static_cast<unsigned long long>(g_stats.actor_class_unreadable),
                static_cast<unsigned long long>(g_stats.actor_class_name_unreadable),
                static_cast<unsigned long long>(g_stats.actor_location_unreadable),
                static_cast<unsigned long long>(g_stats.actor_location_nonfinite),
                static_cast<unsigned long long>(g_stats.entities_over_capacity));

    // --json [path]：把结果写成 JSON，供普通用户身份的发布进程消费。
    // 【为什么需要这个】读游戏内存需要 sudo，但 sudo 创建的 shm 归 root 所有，
    // 普通用户读端打不开（实测 errno=13）。所以拆两个进程：
    //   sudo esp_read <pid> --json [path]  →  普通用户 esp_publish --json [path]
    // JSON 先写临时文件再 rename，发布端不会读到写了一半的文件。
    //
    // 【flags 语义】
    //   reflectionReady：走到这里说明 GWorld/PersistentLevel/Actors 与 FName
    //     属性链都读通了，反射可用（以前这里错写成 cameraValid）。
    //   cameraValid：相机位姿是否找到。为 false 时 invalid=true，发布端会置
    //     kFlagInvalid，读端返回空实体而不是把旧框留在屏幕上。
    bool json_failed = false;
    if (options.json_enabled) {
        const std::string content = BuildJson(published, /*reflection_ready=*/true, camera.valid);
        std::string error;
        if (!WriteJsonAtomically(options.json_path, content, error)) {
            std::fprintf(stderr, "无法写入 JSON %s: %s\n", options.json_path.c_str(), error.c_str());
            json_failed = true;
        } else {
            std::printf("已写出 JSON: %s（%zu 个框）\n", options.json_path.c_str(), published.size());
        }
    }

    int exit_code = emitted > 0 ? 0 : 8;
    if (json_failed) exit_code = 9;

    // 兼容旧的直接发布路径（ESP_PUBLISH / ESP_LOOP 环境变量）。正常情况下
    // 应使用「esp_read --json → 普通用户 esp_publish」，避免 sudo 创建 shm。
    const bool should_publish =
        std::getenv("ESP_PUBLISH") != nullptr || std::strstr(argv[0], "publish") != nullptr;
    if (should_publish) {
        esp_tool::ChannelWriter writer;
        if (!writer.Open()) {
            std::printf("发布失败（通道创建错误）\n");
            if (exit_code == 0) exit_code = 10;
        } else {
            constexpr double kSnapshotFreshSeconds = 2.0;
            const double snapshot_at = esp_tool::MachAbsoluteSeconds();
            bool stale_reported = false;
            const auto publish_once = [&]() {
                const bool fresh = esp_tool::MachAbsoluteSeconds() - snapshot_at <= kSnapshotFreshSeconds;
                esp_tool::WireFrame frame;
                frame.reflection_ready = true;
                frame.invalid = !camera.valid || !fresh;
                if (!frame.invalid) frame.entities = published;
                const bool ok = writer.Publish(frame, esp_tool::MachAbsoluteSeconds());
                if (!ok) std::printf("发布失败（写入错误）\n");
                if (frame.invalid && camera.valid && !fresh && !stale_reported) {
                    std::printf("快照超过 %.0fs 未重新读取：改发 invalid 帧，不再复读旧框\n",
                                kSnapshotFreshSeconds);
                    stale_reported = true;
                }
                return ok;
            };
            if (publish_once()) {
                std::printf("已发布 %zu 个框到 ESP 通道\n", camera.valid ? published.size() : 0);
            }
            if (std::getenv("ESP_LOOP") != nullptr) {
                std::printf("持续发布中（Ctrl-C 退出；超过 %.0fs 后转为 invalid）...\n",
                            kSnapshotFreshSeconds);
                std::fflush(stdout);
                while (true) {
                    std::this_thread::sleep_for(std::chrono::milliseconds(100));
                    publish_once();
                }
            }
        }
    }
    mach_port_deallocate(mach_task_self(), g_task);
    return exit_code;
}
