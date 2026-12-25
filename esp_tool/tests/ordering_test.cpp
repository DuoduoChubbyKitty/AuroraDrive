// esp_ordering_test.cpp — seq / heartbeat 顺序与头部字段的并发验证
//
// 使用真实 esp_tool::ChannelWriter 往 /aurora_esp_v1 连续写帧，每帧的
// 实体 x 与 heartbeat 编码同一个帧号 i：
//     entity.x = (float)i, heartbeat = kBase + i
// 读端按 EspIpc.swift readFrame 的新顺序（seq 偶 → heartbeat → 数据 → seq 相同）
// 读取；若写端在恢复偶数 seq 之后才写 heartbeat，读端就可能接受
// 「x=i 的新帧 + heartbeat=kBase+(i-1) 的旧心跳」。本测试断言这种配对永不为真。
//
// 另核对：offCollision 写成 unknown(0)、invalid 帧 count=0、心跳就是
// MachAbsoluteSeconds 的 mach 秒（与读端 ProcessInfo.systemUptime 同基准）。
//
// 编译：c++ -std=c++17 -O2 -Wall -Wextra -o /tmp/esp_ordering_test esp_tool/tests/ordering_test.cpp
// 运行会重建生产通道；不要与真实发布器同时跑。

#include "../esp_protocol.h"

#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <thread>

namespace {

using namespace esp_tool;

int g_pass = 0;
int g_fail = 0;

void Check(bool condition, const char* name, const char* detail = "") {
    if (condition) {
        ++g_pass;
        std::printf("  PASS %s%s%s\n", name, detail[0] ? " — " : "", detail);
    } else {
        ++g_fail;
        std::printf("  FAIL %s%s%s\n", name, detail[0] ? " — " : "", detail);
    }
}

std::uint32_t Load32(const std::uint8_t* base, std::size_t offset) {
    const volatile std::uint8_t* p = base + offset;
    std::uint32_t value = 0;
    for (int i = 3; i >= 0; --i) value = (value << 8) | p[i];
    return value;
}
std::uint64_t Load64(const std::uint8_t* base, std::size_t offset) {
    const volatile std::uint8_t* p = base + offset;
    std::uint64_t value = 0;
    for (int i = 7; i >= 0; --i) value = (value << 8) | p[i];
    return value;
}
double LoadDouble(const std::uint8_t* base, std::size_t offset) {
    const volatile std::uint8_t* p = base + offset;
    std::uint64_t bits = 0;
    for (int i = 7; i >= 0; --i) bits = (bits << 8) | p[i];
    double value = 0;
    std::memcpy(&value, &bits, 8);
    return value;
}
float LoadFloat(const std::uint8_t* base, std::size_t offset) {
    const volatile std::uint8_t* p = base + offset;
    std::uint32_t bits = 0;
    for (int i = 3; i >= 0; --i) bits = (bits << 8) | p[i];
    float value = 0;
    std::memcpy(&value, &bits, 4);
    return value;
}

}  // namespace

int main() {
    ChannelWriter writer;
    if (!writer.Open()) {
        std::fprintf(stderr, "ChannelWriter::Open 失败\n");
        return 2;
    }
    const int fd = shm_open(kChannelName, O_RDONLY, 0);
    if (fd < 0) {
        std::fprintf(stderr, "shm_open(O_RDONLY) 失败 errno=%d\n", errno);
        return 2;
    }
    struct stat info {};
    if (fstat(fd, &info) != 0 || info.st_size < static_cast<off_t>(kTotalSize)) {
        std::fprintf(stderr, "fstat 失败\n");
        return 2;
    }
    void* mapping = mmap(nullptr, static_cast<std::size_t>(info.st_size), PROT_READ, MAP_SHARED, fd, 0);
    if (mapping == MAP_FAILED) {
        std::fprintf(stderr, "mmap 失败\n");
        return 2;
    }
    const auto* base = static_cast<const std::uint8_t*>(mapping);

    // ── 1. 单帧：头部字段与心跳基准 ────────────────────────────────────────
    {
        WireFrame frame;
        frame.reflection_ready = true;
        frame.invalid = false;
        frame.collision = kCollisionUnknown;
        WireEntity entity;
        entity.x = 0.25f; entity.y = 0.5f; entity.w = 0.125f; entity.h = 0.25f;
        entity.r = 1; entity.g = 2; entity.b = 3; entity.a = 4; entity.category = 2;
        entity.label = "标签";
        frame.entities.push_back(entity);
        const double heartbeat = MachAbsoluteSeconds();
        writer.Publish(frame, heartbeat);

        const std::uint64_t seq = Load64(base, kOffSeq);
        Check(seq % 2 == 0, "Publish 返回后 seq 为偶数");
        Check(Load32(base, kOffMagic) == kChannelMagic &&
                  Load32(base, kOffVersion) == kChannelVersion &&
                  Load32(base, kOffHeaderSize) == kHeaderSize &&
                  Load32(base, kOffCapacity) == kMaxEntities &&
                  Load32(base, kOffStride) == kEntityStride,
              "magic/version/headerSize/capacity/stride 正确");
        Check(Load32(base, kOffFlags) == kFlagReflectionReady, "flags = reflectionReady（无 invalid）");
        Check(Load32(base, kOffCount) == 1, "count = 1");
        Check(Load32(base, kOffCollision) == kCollisionUnknown,
              "offCollision 显式写为 unknown(0)，不假装观测过碰撞");
        Check(LoadDouble(base, kOffHeartbeat) == heartbeat, "heartbeat 逐位等于写入值");
        const double age = MachAbsoluteSeconds() - LoadDouble(base, kOffHeartbeat);
        Check(age >= 0.0 && age < 0.5, "heartbeat 是 mach 绝对秒（与当前 MachAbsoluteSeconds 同基准，age<0.5s）");
        const std::uint8_t* entity_slot = base + kEntitiesOffset;
        Check(LoadFloat(entity_slot, kOffEntX) == 0.25f && LoadFloat(entity_slot, kOffEntY) == 0.5f &&
                  LoadFloat(entity_slot, kOffEntW) == 0.125f && LoadFloat(entity_slot, kOffEntH) == 0.25f,
              "实体 x/y/w/h 原样写入");
        Check(entity_slot[kOffEntLabelLen] == 6 &&
                  std::memcmp(entity_slot + kOffEntLabel, "标签", 6) == 0,
              "UTF-8 标签写入且长度=6 字节");
    }
    {
        WireFrame invalid;
        invalid.reflection_ready = true;
        invalid.invalid = true;
        WireEntity entity;
        entity.x = 0.5f; entity.y = 0.5f; entity.w = 0.2f; entity.h = 0.2f;
        invalid.entities.push_back(entity);  // 即使带了实体，invalid 帧也不能写 count
        writer.Publish(invalid, MachAbsoluteSeconds());
        Check(Load32(base, kOffCount) == 0, "invalid 帧 count=0（不发布旧框）");
        Check((Load32(base, kOffFlags) & kFlagInvalid) != 0, "invalid 帧 flags 含 invalid 位");
        Check(Load32(base, kOffCollision) == kCollisionUnknown, "invalid 帧 collision 仍是 unknown");
    }

    // ── 2. 并发：接受帧的 heartbeat 与实体必须同属一帧 ──────────────────────
    constexpr int kFrames = 200000;
    constexpr double kHeartbeatBase = 500000.0;
    std::atomic<bool> writer_done{false};
    std::atomic<unsigned long long> accepted{0};
    std::atomic<unsigned long long> rejected_odd{0};
    std::atomic<unsigned long long> rejected_seq_changed{0};
    std::atomic<unsigned long long> mismatches{0};

    std::thread writer_thread([&]() {
        for (int i = 1; i <= kFrames; ++i) {
            WireFrame frame;
            frame.reflection_ready = true;
            frame.invalid = false;
            WireEntity entity;
            entity.x = static_cast<float>(i);  // 帧号编码在 x 里（float 可精确表示 < 2^24）
            entity.y = 0.5f; entity.w = 0.1f; entity.h = 0.1f;
            frame.entities.push_back(entity);
            writer.Publish(frame, kHeartbeatBase + static_cast<double>(i));  // 同一帧号编码在心跳
        }
        writer_done.store(true);
    });

    std::thread reader_thread([&]() {
        // 读端按真实 EspIpc.readFrame 的新顺序：seq 偶 → heartbeat → 数据 → seq 相同
        while (true) {
            const std::uint64_t seq_before = Load64(base, kOffSeq);
            std::atomic_thread_fence(std::memory_order_acquire);
            if (seq_before & 1u) {
                ++rejected_odd;
                if (writer_done.load() && accepted.load() > 1000) break;
                continue;
            }
            const double heartbeat = LoadDouble(base, kOffHeartbeat);
            const std::uint32_t count = Load32(base, kOffCount);
            const float x = LoadFloat(base, kEntitiesOffset + kOffEntX);
            std::atomic_thread_fence(std::memory_order_acquire);
            const std::uint64_t seq_after = Load64(base, kOffSeq);
            if (seq_after != seq_before) {
                ++rejected_seq_changed;
                if (writer_done.load() && accepted.load() > 1000) break;
                continue;
            }
            if (count == 1) {
                ++accepted;
                const long heartbeat_frame = std::lround(heartbeat - kHeartbeatBase);
                const long entity_frame = std::lround(static_cast<double>(x));
                if (heartbeat_frame != entity_frame) ++mismatches;
            }
            if (writer_done.load() && accepted.load() > 1000) break;
        }
    });
    writer_thread.join();
    reader_thread.join();

    char detail[160];
    std::snprintf(detail, sizeof(detail), "accepted=%llu mismatches=%llu odd=%llu seq_changed=%llu",
                  accepted.load(), mismatches.load(), rejected_odd.load(),
                  rejected_seq_changed.load());
    Check(accepted.load() > 1000, "并发读端接受了足够多帧", detail);
    Check(mismatches.load() == 0,
          "接受的每一帧 heartbeat 与实体 x 编码同一帧号（无旧心跳配新帧）", detail);
    Check(Load64(base, kOffSeq) % 2 == 0, "并发写入结束后 seq 仍为偶数");

    munmap(mapping, static_cast<std::size_t>(info.st_size));
    ::close(fd);
    shm_unlink(kChannelName);  // 测试结束清理生产通道，避免残留假写端
    std::printf("ordering: %d passed, %d failed\n", g_pass, g_fail);
    return g_fail == 0 ? 0 : 1;
}
