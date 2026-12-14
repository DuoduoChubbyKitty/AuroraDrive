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
// 用法：sudo ./esp_read <pid>
//
// 输出：每个实体一行，含类名与世界坐标（UE5 LWC 双精度）。

#include <mach/mach.h>
#include <mach/mach_vm.h>

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <chrono>
#include <thread>

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <algorithm>
#include <string>
#include <vector>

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

// ── ESP 通道发布（协议与 Anomaly/include/anomaly/esp_channel.h 一致）──
// 读到的世界坐标经投影后写入共享内存，AuroraDrive 浮层即可画出框。
namespace {

constexpr const char* kChannelName = "/aurora_esp_v1";
constexpr std::uint32_t kChannelMagic = 0x41455350u;
constexpr std::uint32_t kChannelVersion = 1u;
constexpr std::uint32_t kChannelHeaderSize = 4096u;
constexpr std::uint32_t kChannelMaxEntities = 256u;
constexpr std::uint32_t kChannelStride = 64u;
constexpr std::size_t kChannelTotalSize =
    kChannelHeaderSize + std::size_t(kChannelMaxEntities) * kChannelStride;

struct EspEntity {
    float x, y, w, h;
    std::uint8_t r, g, b, a;
    std::uint8_t category;
    std::string label;
};

void Store32(std::uint8_t* base, std::size_t offset, std::uint32_t value) {
    std::memcpy(base + offset, &value, 4);
}
void Store64(std::uint8_t* base, std::size_t offset, std::uint64_t value) {
    std::memcpy(base + offset, &value, 8);
}
void StoreDouble(std::uint8_t* base, std::size_t offset, double value) {
    std::memcpy(base + offset, &value, 8);
}

// 写一帧。写端是唯一创建者：O_CREAT | O_RDWR。
bool PublishFrame(const std::vector<EspEntity>& entities, bool reflection_ready) {
    static int fd = -1;
    static std::uint8_t* base = nullptr;
    if (fd < 0) {
        shm_unlink(kChannelName);   // 清掉上次异常退出的残留
        fd = shm_open(kChannelName, O_CREAT | O_RDWR, 0600);
        if (fd < 0) return false;
        if (ftruncate(fd, static_cast<off_t>(kChannelTotalSize)) != 0) return false;
        void* mapped = mmap(nullptr, kChannelTotalSize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (mapped == MAP_FAILED) return false;
        base = static_cast<std::uint8_t*>(mapped);
    }

    static std::uint64_t sequence = 0;
    // seqlock：写前变奇数，写后变偶数 —— 读端据此判断「正在写」。
    Store64(base, 32, ++sequence);
    Store32(base, 0, kChannelMagic);
    Store32(base, 4, kChannelVersion);
    Store32(base, 8, kChannelHeaderSize);
    Store32(base, 12, kChannelMaxEntities);
    Store32(base, 16, kChannelStride);
    Store32(base, 28, static_cast<std::uint32_t>(getpid()));

    const std::uint32_t count =
        static_cast<std::uint32_t>(std::min<size_t>(entities.size(), kChannelMaxEntities));
    Store32(base, 24, count);
    Store32(base, 20, reflection_ready ? 0x2u : 0u);

    for (std::uint32_t index = 0; index < count; ++index) {
        const EspEntity& entity = entities[index];
        std::uint8_t* slot = base + kChannelHeaderSize + std::size_t(index) * kChannelStride;
        std::memcpy(slot + 0, &entity.x, 4);
        std::memcpy(slot + 4, &entity.y, 4);
        std::memcpy(slot + 8, &entity.w, 4);
        std::memcpy(slot + 12, &entity.h, 4);
        slot[16] = entity.r; slot[17] = entity.g; slot[18] = entity.b; slot[19] = entity.a;
        slot[20] = entity.category;
        const std::size_t label_length = std::min<std::size_t>(entity.label.size(), 39);
        slot[21] = static_cast<std::uint8_t>(label_length);
        std::memcpy(slot + 24, entity.label.data(), label_length);
    }
    Store64(base, 32, ++sequence);
    StoreDouble(base, 40, std::chrono::duration<double>(
        std::chrono::steady_clock::now().time_since_epoch()).count());
    return true;
}

}  // namespace (publish)

}  // namespace

int main(int argc, char** argv) {
    if (argc < 2) {
        std::fprintf(stderr, "用法: sudo %s <游戏pid>\n", argv[0]);
        return 1;
    }
    const int pid = std::atoi(argv[1]);
    if (pid <= 0) {
        std::fprintf(stderr, "无效的 pid: %s\n", argv[1]);
        return 1;
    }
    if (task_for_pid(mach_task_self(), pid, &g_task) != KERN_SUCCESS) {
        std::fprintf(stderr,
                     "task_for_pid(%d) 失败。读不到别的进程内存通常是权限问题，"
                     "请用 sudo 运行。\n", pid);
        return 2;
    }

    // 定位主二进制基址：读 mach_header 的魔数确认。
    std::uint64_t text_base = 0;
    {
        mach_vm_address_t address = 0;
        mach_vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        while (mach_vm_region(g_task, &address, &size, VM_REGION_BASIC_INFO_64,
                              reinterpret_cast<vm_region_info_t>(&info), &count, &object) == KERN_SUCCESS) {
            std::uint32_t magic = 0;
            if (ReadAt(address, &magic, 4) && magic == 0xfeedfacf) {
                text_base = address;
                break;
            }
            address += size;
        }
    }
    if (text_base == 0) {
        std::fprintf(stderr, "未能定位游戏主二进制基址\n");
        return 3;
    }

    std::uint64_t gobjects = 0, gworld = 0, name_pool = 0;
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

    // 相机位姿（投影必需）：找场景里的 CineCameraActor 或任意 Camera 类 Actor。
    struct Camera { double location[3]; double rotation[3]; double fov; bool valid; };
    Camera camera{{0,0,0},{0,0,0},90.0,false};
    for (std::uint32_t index = 0; index < actor_count && !camera.valid; ++index) {
        std::uint64_t candidate = 0;
        if (!ReadAt(actors_ptr + std::uint64_t(index) * 8, &candidate, 8) || candidate == 0) continue;
        std::uint64_t candidate_class = 0;
        if (!ReadAt(candidate + kObjectClass, &candidate_class, 8) || candidate_class == 0) continue;
        std::uint32_t candidate_name = 0;
        if (!ReadAt(candidate_class + kObjectName, &candidate_name, 4)) continue;
        const std::string candidate_text = ResolveName(candidate_name);
        if (candidate_text.find("Camera") == std::string::npos) continue;

        const std::int32_t root_offset = FindPropertyOffset(candidate, "RootComponent");
        if (root_offset < 0) continue;
        std::uint64_t root = 0;
        if (!ReadAt(candidate + root_offset, &root, 8) || root == 0) continue;
        const std::int32_t location_offset = FindPropertyOffset(root, "RelativeLocation");
        const std::int32_t rotation_offset = FindPropertyOffset(root, "RelativeRotation");
        if (location_offset < 0 || rotation_offset < 0) continue;

        Camera loaded{};
        if (!ReadAt(root + location_offset, loaded.location, 24)) continue;
        if (!ReadAt(root + rotation_offset, loaded.rotation, 24)) continue;

        // FOV 在 CameraComponent 上
        loaded.fov = 90.0;
        const std::int32_t component_offset = FindPropertyOffset(candidate, "CameraComponent");
        if (component_offset >= 0) {
            std::uint64_t component = 0;
            if (ReadAt(candidate + component_offset, &component, 8) && component != 0) {
                const std::int32_t fov_offset = FindPropertyOffset(component, "FieldOfView");
                float fov_value = 0.0f;
                if (fov_offset >= 0 && ReadAt(component + fov_offset, &fov_value, 4) &&
                    fov_value > 20.0f && fov_value < 140.0f) {
                    loaded.fov = fov_value;
                }
            }
        }
        if (!std::isfinite(loaded.location[0]) || !std::isfinite(loaded.rotation[0])) continue;
        loaded.valid = true;
        camera = loaded;
    }
    if (camera.valid) {
        std::printf("相机: pos(%.1f, %.1f, %.1f) rot(%.1f, %.1f, %.1f) fov=%.1f\n\n",
                    camera.location[0], camera.location[1], camera.location[2],
                    camera.rotation[0], camera.rotation[1], camera.rotation[2], camera.fov);
    } else {
        std::printf("相机: 未找到（无法投影）\n\n");
    }

    const int screen_width = 1470;
    const int screen_height = 923;
    std::vector<EspEntity> published;

    int emitted = 0;
    for (std::uint32_t index = 0; index < actor_count; ++index) {
        std::uint64_t actor = 0;
        if (!ReadAt(actors_ptr + std::uint64_t(index) * 8, &actor, 8) || actor == 0) continue;
        std::uint64_t klass = 0;
        if (!ReadAt(actor + kObjectClass, &klass, 8) || klass == 0) continue;
        std::uint32_t class_name_index = 0;
        if (!ReadAt(klass + kObjectName, &class_name_index, 4)) continue;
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
        if (!ReadWorldLocation(actor, location)) continue;
        if (!std::isfinite(location[0]) || !std::isfinite(location[1]) ||
            !std::isfinite(location[2])) {
            continue;
        }
        std::printf("  %-34s (%9.1f, %9.1f, %9.1f)", class_name.c_str(),
                    location[0], location[1], location[2]);

        // 投影到屏幕：UE 坐标系 X 前 / Y 右 / Z 上，Pitch 绕 Y、Yaw 绕 Z、Roll 绕 X。
        if (camera.valid) {
            const double dx = location[0] - camera.location[0];
            const double dy = location[1] - camera.location[1];
            const double dz = location[2] - camera.location[2];
            const double pitch = camera.rotation[0] * M_PI / 180.0;
            const double yaw = camera.rotation[1] * M_PI / 180.0;
            const double roll = camera.rotation[2] * M_PI / 180.0;

            const double fx = std::cos(pitch) * std::cos(yaw);
            const double fy = std::cos(pitch) * std::sin(yaw);
            const double fz = std::sin(pitch);
            double rx = fy, ry = -fx, rz = 0.0;
            const double right_length = std::sqrt(rx * rx + ry * ry);
            if (right_length > 1.0e-6) { rx /= right_length; ry /= right_length; }
            const double ux = ry * fz - rz * fy;
            const double uy = rz * fx - rx * fz;
            const double uz = rx * fy - ry * fx;

            const double depth = dx * fx + dy * fy + dz * fz;
            if (depth > 1.0) {
                const double right = dx * rx + dy * ry + dz * rz;
                const double up = dx * ux + dy * uy + dz * uz;
                const double focal = (screen_height * 0.5) / std::tan(camera.fov * M_PI / 360.0);
                const double screen_x = screen_width * 0.5 + (right / depth) * focal;
                const double screen_y = screen_height * 0.5 - (up / depth) * focal;
                const double box_height = std::max(20.0, focal * 180.0 / depth);   // 假设 1.8m 高
                const double box_width = box_height * 0.5;
                std::printf("  → 屏幕 (%.0f, %.0f)", screen_x, screen_y);

                if (screen_x > -200 && screen_x < screen_width + 200 &&
                    screen_y > -200 && screen_y < screen_height + 200) {
                    EspEntity entity{};
                    entity.x = static_cast<float>(screen_x - box_width * 0.5);
                    entity.y = static_cast<float>(screen_y - box_height);
                    entity.w = static_cast<float>(box_width);
                    entity.h = static_cast<float>(box_height);
                    entity.category = 3;
                    entity.r = 255; entity.g = 80; entity.b = 80; entity.a = 230;
                    entity.label = class_name.substr(0, 20);
                    published.push_back(entity);
                }
            } else {
                std::printf("  → 相机后方");
            }
        }
        std::printf("\n");
        ++emitted;
    }
    std::printf("\n共 %d 个可挂框实体\n", emitted);

    // --json <path>：把结果写成 JSON，供普通用户身份的发布进程消费。
    // 【为什么需要这个】读游戏内存需要 sudo，但 sudo 创建的 shm 归 root 所有，
    // 普通用户读端打不开（实测 errno=13）。所以拆两个进程：
    //   sudo esp_read --json /tmp/x.json   →  普通用户 esp_publish --json /tmp/x.json
    if (const char* json_path = std::getenv("ESP_JSON_OUT"); json_path != nullptr) {
        std::FILE* out = std::fopen(json_path, "w");
        if (out == nullptr) {
            std::fprintf(stderr, "无法写入 %s\n", json_path);
        } else {
            std::fprintf(out, "{\n  \"reflectionReady\": %s,\n  \"cameraValid\": %s,\n  \"entities\": [\n",
                         camera.valid ? "true" : "false",
                         camera.valid ? "true" : "false");
            for (std::size_t i = 0; i < published.size(); ++i) {
                const EspEntity& e = published[i];
                std::fprintf(out,
                    "    {\"x\": %.2f, \"y\": %.2f, \"w\": %.2f, \"h\": %.2f, "
                    "\"r\": %u, \"g\": %u, \"b\": %u, \"a\": %u, "
                    "\"category\": %u, \"label\": \"%s\"}%s\n",
                    e.x, e.y, e.w, e.h, e.r, e.g, e.b, e.a, e.category, e.label.c_str(),
                    (i + 1 < published.size()) ? "," : "");
            }
            std::fprintf(out, "  ]\n}\n");
            std::fclose(out);
            std::printf("已写出 JSON: %s（%zu 个框）\n", json_path, published.size());
        }
    }

    const bool should_publish =
        std::getenv("ESP_PUBLISH") != nullptr || std::strstr(argv[0], "publish") != nullptr;
    if (should_publish) {
        if (PublishFrame(published, camera.valid)) {
            std::printf("已发布 %zu 个框到 ESP 通道\n", published.size());
        } else {
            std::printf("发布失败（通道创建错误）\n");
        }
        // --loop：持续发布，让读取端能稳定拿到通道。
        // 写端退出后 shm 对象会被回收，所以常驻是必须的。
        if (std::getenv("ESP_LOOP") != nullptr) {
            std::printf("持续发布中（Ctrl-C 退出）...\n");
            std::fflush(stdout);
            while (true) {
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
                PublishFrame(published, camera.valid);
            }
        }
    }
    mach_port_deallocate(mach_task_self(), g_task);
    return emitted > 0 ? 0 : 8;
}