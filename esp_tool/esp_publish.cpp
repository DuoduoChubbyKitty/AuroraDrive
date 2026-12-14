// esp_publish — 以普通用户身份把 JSON 写进 ESP 共享内存通道
//
// 【为什么单独一个进程】
// 读游戏内存需要 sudo（task_for_pid 特权），但 sudo 创建的 shm 归 root 所有，
// AuroraDrive（普通用户）读端 shm_open(O_RDONLY) 会拿到 errno=13。
// 所以拆成两个进程：
//   sudo esp_read --json /tmp/esp.json     （读内存，写文件）
//   ./esp_publish --json /tmp/esp.json     （普通用户，写 shm）
//
// 用法：
//   ./esp_publish --json /tmp/esp.json --loop
//   ./esp_publish --json /tmp/esp.json --seconds 30

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

namespace {

// 协议常量与 Anomaly/include/anomaly/esp_channel.h 保持一致
constexpr const char* kChannelName = "/aurora_esp_v1";
constexpr std::uint32_t kMagic = 0x41455350u;
constexpr std::uint32_t kVersion = 1u;
constexpr std::uint32_t kHeaderSize = 4096u;
constexpr std::uint32_t kMaxEntities = 256u;
constexpr std::uint32_t kStride = 64u;
constexpr std::size_t kTotalSize = kHeaderSize + std::size_t(kMaxEntities) * kStride;
constexpr std::uint32_t kFlagReflectionReady = 1u << 1;

struct Entity {
    float x = 0, y = 0, w = 0, h = 0;
    std::uint8_t r = 255, g = 255, b = 255, a = 255;
    std::uint8_t category = 0;
    std::string label;
};

struct Frame {
    bool reflection_ready = false;
    bool camera_valid = false;
    std::vector<Entity> entities;
};

// 极简 JSON 读取：只处理 esp_read 自己写出的固定格式。
// 【为什么不引入 JSON 库】格式是我们自己控制的，嵌套只有一层，
// 为一个单用途解析器绑第三方依赖不划算（与项目既有取舍一致）。
bool ParseJsonFile(const char* path, Frame& frame) {
    std::FILE* file = std::fopen(path, "rb");
    if (file == nullptr) return false;
    std::string content;
    char buffer[4096];
    std::size_t got = 0;
    while ((got = std::fread(buffer, 1, sizeof(buffer), file)) > 0) {
        content.append(buffer, got);
    }
    std::fclose(file);
    if (content.empty()) return false;

    frame.entities.clear();
    frame.reflection_ready = content.find("\"reflectionReady\": true") != std::string::npos;
    frame.camera_valid = content.find("\"cameraValid\": true") != std::string::npos;

    // 逐条解析 {"x": ..., "label": "..."}
    std::size_t position = 0;
    while (true) {
        const std::size_t begin = content.find("{\"x\":", position);
        if (begin == std::string::npos) break;
        const std::size_t end = content.find('}', begin);
        if (end == std::string::npos) break;
        const std::string object = content.substr(begin, end - begin + 1);
        position = end + 1;

        Entity entity;
        const auto number = [&object](const char* key, double fallback) -> double {
            const std::size_t at = object.find(key);
            if (at == std::string::npos) return fallback;
            return std::atof(object.c_str() + at + std::strlen(key));
        };
        entity.x = static_cast<float>(number("\"x\": ", 0));
        entity.y = static_cast<float>(number("\"y\": ", 0));
        entity.w = static_cast<float>(number("\"w\": ", 0));
        entity.h = static_cast<float>(number("\"h\": ", 0));
        entity.r = static_cast<std::uint8_t>(number("\"r\": ", 255));
        entity.g = static_cast<std::uint8_t>(number("\"g\": ", 255));
        entity.b = static_cast<std::uint8_t>(number("\"b\": ", 255));
        entity.a = static_cast<std::uint8_t>(number("\"a\": ", 255));
        entity.category = static_cast<std::uint8_t>(number("\"category\": ", 0));

        const std::size_t label_at = object.find("\"label\": \"");
        if (label_at != std::string::npos) {
            const std::size_t text_begin = label_at + 10;
            const std::size_t text_end = object.find('"', text_begin);
            if (text_end != std::string::npos) {
                entity.label = object.substr(text_begin, text_end - text_begin);
            }
        }
        frame.entities.push_back(std::move(entity));
    }
    return true;
}

void Store32(std::uint8_t* base, std::size_t offset, std::uint32_t value) {
    std::memcpy(base + offset, &value, 4);
}
void Store64(std::uint8_t* base, std::size_t offset, std::uint64_t value) {
    std::memcpy(base + offset, &value, 8);
}
void StoreDouble(std::uint8_t* base, std::size_t offset, double value) {
    std::memcpy(base + offset, &value, 8);
}

class ChannelWriter {
public:
    bool Open() {
        // 先清理：上次异常退出可能留下 root 拥有或尺寸异常的残留对象。
        shm_unlink(kChannelName);
        fd_ = shm_open(kChannelName, O_CREAT | O_RDWR, 0600);
        if (fd_ < 0) {
            std::fprintf(stderr, "shm_open 失败 errno=%d\n", errno);
            return false;
        }
        if (ftruncate(fd_, static_cast<off_t>(kTotalSize)) != 0) {
            std::fprintf(stderr, "ftruncate 失败 errno=%d\n", errno);
            return false;
        }
        void* mapped = mmap(nullptr, kTotalSize, PROT_READ | PROT_WRITE, MAP_SHARED, fd_, 0);
        if (mapped == MAP_FAILED) {
            std::fprintf(stderr, "mmap 失败 errno=%d\n", errno);
            return false;
        }
        base_ = static_cast<std::uint8_t*>(mapped);
        return true;
    }

    void Publish(const Frame& frame) {
        if (base_ == nullptr) return;
        // seqlock：写前奇数、写后偶数。读端据此判断「是否正在写」。
        Store64(base_, 32, ++sequence_);
        Store32(base_, 0, kMagic);
        Store32(base_, 4, kVersion);
        Store32(base_, 8, kHeaderSize);
        Store32(base_, 12, kMaxEntities);
        Store32(base_, 16, kStride);
        Store32(base_, 28, static_cast<std::uint32_t>(getpid()));

        std::uint32_t flags = 0;
        if (frame.reflection_ready) flags |= kFlagReflectionReady;
        // 相机无效时标记坐标不可信，避免读端把垃圾框画到屏幕上。
        if (!frame.camera_valid) flags |= 1u;
        Store32(base_, 20, flags);

        const std::uint32_t count = static_cast<std::uint32_t>(
            std::min<std::size_t>(frame.entities.size(), kMaxEntities));
        Store32(base_, 24, count);

        for (std::uint32_t index = 0; index < count; ++index) {
            const Entity& entity = frame.entities[index];
            std::uint8_t* slot = base_ + kHeaderSize + std::size_t(index) * kStride;
            std::memcpy(slot + 0, &entity.x, 4);
            std::memcpy(slot + 4, &entity.y, 4);
            std::memcpy(slot + 8, &entity.w, 4);
            std::memcpy(slot + 12, &entity.h, 4);
            slot[16] = entity.r;
            slot[17] = entity.g;
            slot[18] = entity.b;
            slot[19] = entity.a;
            slot[20] = entity.category;
            const std::size_t label_length = std::min<std::size_t>(entity.label.size(), 39);
            slot[21] = static_cast<std::uint8_t>(label_length);
            std::memcpy(slot + 24, entity.label.data(), label_length);
        }
        Store64(base_, 32, ++sequence_);
        StoreDouble(base_, 40, std::chrono::duration<double>(
            std::chrono::steady_clock::now().time_since_epoch()).count());
    }

private:
    int fd_ = -1;
    std::uint8_t* base_ = nullptr;
    std::uint64_t sequence_ = 0;
};

}  // namespace

int main(int argc, char** argv) {
    const char* json_path = "/tmp/aurora_esp_frame.json";
    bool loop = false;
    double seconds = 0.0;

    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--json") == 0 && i + 1 < argc) json_path = argv[++i];
        else if (std::strcmp(argv[i], "--loop") == 0) loop = true;
        else if (std::strcmp(argv[i], "--seconds") == 0 && i + 1 < argc) seconds = std::atof(argv[++i]);
    }

    ChannelWriter writer;
    if (!writer.Open()) return 2;

    std::printf("通道已就绪 %s（%zu 字节）\n", kChannelName, kTotalSize);
    std::printf("数据源：%s\n", json_path);
    std::fflush(stdout);

    const auto started = std::chrono::steady_clock::now();
    Frame frame;
    int published = 0;
    while (true) {
        if (!ParseJsonFile(json_path, frame)) {
            // 数据文件可能还没生成（sudo 进程刚启动），继续等。
            frame = Frame{};
        } else {
            writer.Publish(frame);
            ++published;
        }
        if (!loop) {
            if (seconds > 0.0) {
                const double elapsed = std::chrono::duration<double>(
                    std::chrono::steady_clock::now() - started).count();
                if (elapsed >= seconds) break;
            } else {
                break;
            }
        } else if (published % 10 == 0) {
            std::printf("已发布 %d 帧，%zu 个框\n", published, frame.entities.size());
            std::fflush(stdout);
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(500));
    }
    std::printf("完成：共发布 %d 帧\n", published);
    return 0;
}