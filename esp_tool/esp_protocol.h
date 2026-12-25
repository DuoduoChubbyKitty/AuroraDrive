#pragma once

// ============================================================================
//  esp_protocol.h — esp_read / esp_publish 共用的 ESP 通道写端契约
//
//  布局与语义镜像：
//    · Anomaly/include/anomaly/esp_channel.h（C++ 写端契约）
//    · Sources/AuroraDrive/Core/EspIpc.swift（Swift 读端，唯一事实源）
//
//  这里只放两个 CLI 工具共同需要的东西：偏移常量、mach 绝对秒时间基准、
//  UTF-8 处理（标签必须按字符边界截断）、JSON 转义、以及唯一的写帧实现。
//  以前两份写端各自手写 Store*，结果 offCollision 两边都漏写、心跳写在
//  恢复偶数 seq 之后 —— 共用一份实现后只可能错一次。
//
//  【协议版本】布局与字段语义没有变化，仍是 v1：
//    · 实体坐标本来就是「屏幕归一化 [0,1]，左上原点」（esp_channel.h:103-108）。
//      本工具以前错写像素，是生产者 bug，不是协议变更。
//    · invalid / reflectionReady / 碰撞三态 都是既有位域/字段。
// ============================================================================

#include <mach/mach_time.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

namespace esp_tool {

// ── 通道常量（与 esp_channel.h / EspChannelLayout 逐项一致）─────────────
inline constexpr const char* kChannelName = "/aurora_esp_v1";
inline constexpr std::uint32_t kChannelMagic = 0x41455350u;
inline constexpr std::uint32_t kChannelVersion = 1u;
inline constexpr std::uint32_t kHeaderSize = 4096u;
inline constexpr std::uint32_t kMaxEntities = 256u;
inline constexpr std::uint32_t kEntityStride = 64u;
inline constexpr std::size_t kLabelMaxBytes = 40u;
inline constexpr std::size_t kTotalSize =
    kHeaderSize + static_cast<std::size_t>(kMaxEntities) * kEntityStride;

// 头部字段偏移
inline constexpr std::size_t kOffMagic = 0;
inline constexpr std::size_t kOffVersion = 4;
inline constexpr std::size_t kOffHeaderSize = 8;
inline constexpr std::size_t kOffCapacity = 12;
inline constexpr std::size_t kOffStride = 16;
inline constexpr std::size_t kOffFlags = 20;
inline constexpr std::size_t kOffCount = 24;
inline constexpr std::size_t kOffWriterPid = 28;
inline constexpr std::size_t kOffSeq = 32;        // uint64
inline constexpr std::size_t kOffHeartbeat = 40;  // double
inline constexpr std::size_t kOffCollision = 48;  // uint32，三态

// 单条实体偏移
inline constexpr std::size_t kEntitiesOffset = kHeaderSize;
inline constexpr std::size_t kOffEntX = 0;
inline constexpr std::size_t kOffEntY = 4;
inline constexpr std::size_t kOffEntW = 8;
inline constexpr std::size_t kOffEntH = 12;
inline constexpr std::size_t kOffEntR = 16;
inline constexpr std::size_t kOffEntG = 17;
inline constexpr std::size_t kOffEntB = 18;
inline constexpr std::size_t kOffEntA = 19;
inline constexpr std::size_t kOffEntCategory = 20;
inline constexpr std::size_t kOffEntLabelLen = 21;
inline constexpr std::size_t kOffEntLabel = 24;

// 头部位域
inline constexpr std::uint32_t kFlagInvalid = 1u << 0;
inline constexpr std::uint32_t kFlagReflectionReady = 1u << 1;

// offCollision 三态。两个工具都没有碰撞观测源：必须显式写 unknown(0)，
// 不能写 0 以外的值（1=明确没撞 会抑制 RL 的速度骤降推断，2=明确撞了）。
inline constexpr std::uint32_t kCollisionUnknown = 0u;
inline constexpr std::uint32_t kCollisionClear = 1u;
inline constexpr std::uint32_t kCollisionHit = 2u;

// esp_read --json 与 esp_publish --json 的共同默认路径。
inline constexpr const char* kDefaultJsonPath = "/tmp/aurora_esp_frame.json";

static_assert(kOffSeq % 8 == 0, "seq 必须 8 字节对齐（Swift load UInt64）");
static_assert(kOffHeartbeat % 8 == 0, "heartbeat 必须 8 字节对齐");
static_assert(kEntitiesOffset % 8 == 0, "实体区起点必须 8 字节对齐");
static_assert(kEntityStride % 8 == 0, "实体步长必须 8 字节对齐");
static_assert(kOffEntLabel + kLabelMaxBytes <= kEntityStride, "标签不得越过单条记录");
static_assert(kTotalSize == 20480, "总大小变更必须同步 Swift EspChannelLayout.totalSize");

// ── 心跳时间基准 ────────────────────────────────────────────────────────
// 必须是 mach 绝对秒：Swift 读端用 ProcessInfo.systemUptime（mach_absolute_time
// 换算成秒）当 now。Darwin 的 steady_clock/CLOCK_MONOTONIC 会把系统休眠计入，
// 与 mach 绝对时钟相差一个随休眠增长的偏移（实测本机 1.877 秒），会让读端把
// 心跳判成过期或未来。Anomaly 的 macOS 写端用的也是 mach 绝对秒。
inline double MachAbsoluteSeconds() {
    static const double nanoseconds_per_tick = []() -> double {
        mach_timebase_info_data_t timebase{};
        if (mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.denom == 0) {
            return 1.0;
        }
        return static_cast<double>(timebase.numer) / static_cast<double>(timebase.denom);
    }();
    return static_cast<double>(mach_absolute_time()) * nanoseconds_per_tick / 1e9;
}

// ── UTF-8 工具 ──────────────────────────────────────────────────────────
// 返回从 s 开始的一个合法 UTF-8 字符的字节数；非法序列返回 0。
inline std::size_t Utf8SequenceLength(const unsigned char* s, std::size_t remaining) {
    if (remaining == 0) return 0;
    const unsigned char lead = s[0];
    if (lead < 0x80) return 1;
    std::size_t length = 0;
    std::uint32_t codepoint = 0;
    if (lead >= 0xC2 && lead <= 0xDF) {
        length = 2;
        codepoint = lead & 0x1Fu;
    } else if (lead >= 0xE0 && lead <= 0xEF) {
        length = 3;
        codepoint = lead & 0x0Fu;
    } else if (lead >= 0xF0 && lead <= 0xF4) {
        length = 4;
        codepoint = lead & 0x07u;
    } else {
        return 0;
    }
    if (length > remaining) return 0;
    for (std::size_t i = 1; i < length; ++i) {
        if ((s[i] & 0xC0u) != 0x80u) return 0;
        codepoint = (codepoint << 6) | (s[i] & 0x3Fu);
    }
    if (length == 3 && (codepoint < 0x800u || (codepoint >= 0xD800u && codepoint <= 0xDFFFu))) {
        return 0;
    }
    if (length == 4 && (codepoint < 0x10000u || codepoint > 0x10FFFFu)) return 0;
    return length;
}

// 把可能来自游戏内存的字节串修成合法 UTF-8：非法字节与 NUL 替换为 '?'。
inline std::string SanitizeUtf8(const std::string& text) {
    std::string out;
    out.reserve(text.size());
    std::size_t i = 0;
    while (i < text.size()) {
        const unsigned char lead = static_cast<unsigned char>(text[i]);
        if (lead == 0) {
            out.push_back('?');
            ++i;
            continue;
        }
        const std::size_t length = Utf8SequenceLength(
            reinterpret_cast<const unsigned char*>(text.data()) + i, text.size() - i);
        if (length == 0) {
            out.push_back('?');
            ++i;
            continue;
        }
        out.append(text, i, length);
        i += length;
    }
    return out;
}

// 输入必须是合法 UTF-8：只保留完整字符，保证不超过 max_bytes。
inline std::string TruncateUtf8(const std::string& text, std::size_t max_bytes) {
    if (text.size() <= max_bytes) return text;
    std::size_t i = 0;
    while (i < text.size()) {
        std::size_t length = Utf8SequenceLength(
            reinterpret_cast<const unsigned char*>(text.data()) + i, text.size() - i);
        if (length == 0) length = 1;  // 调用方应先 SanitizeUtf8；退化为逐字节不越界
        if (i + length > max_bytes) break;
        i += length;
    }
    return text.substr(0, i);
}

// 写进共享内存的标签：合法 UTF-8，最长 kLabelMaxBytes，绝不切半个字符。
inline std::string EncodeLabel(const std::string& text) {
    return TruncateUtf8(SanitizeUtf8(text), kLabelMaxBytes);
}

// JSON 字符串字面量转义（含两侧引号）。输入应为合法 UTF-8。
inline std::string JsonEscape(const std::string& text) {
    std::string out;
    out.reserve(text.size() + 2);
    out.push_back('"');
    for (const unsigned char c : text) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buffer[8];
                    std::snprintf(buffer, sizeof(buffer), "\\u%04x", static_cast<unsigned>(c));
                    out += buffer;
                } else {
                    out.push_back(static_cast<char>(c));
                }
        }
    }
    out.push_back('"');
    return out;
}

// ── 写端数据结构 ────────────────────────────────────────────────────────
// 坐标：屏幕归一化 [0,1]，左上原点、y 向下（协议原文）。
struct WireEntity {
    float x = 0.0f;
    float y = 0.0f;
    float w = 0.0f;
    float h = 0.0f;
    std::uint8_t r = 255;
    std::uint8_t g = 255;
    std::uint8_t b = 255;
    std::uint8_t a = 255;
    std::uint8_t category = 0;
    std::string label;
};

struct WireFrame {
    bool reflection_ready = false;
    // true → flags|=invalid，count 写 0（读端会返回空实体并清空浮层）。
    bool invalid = true;
    std::uint32_t collision = kCollisionUnknown;
    std::vector<WireEntity> entities;
};

inline void Store32(std::uint8_t* base, std::size_t offset, std::uint32_t value) {
    std::memcpy(base + offset, &value, 4);
}
inline void Store64(std::uint8_t* base, std::size_t offset, std::uint64_t value) {
    std::memcpy(base + offset, &value, 8);
}
inline void StoreDouble(std::uint8_t* base, std::size_t offset, double value) {
    std::memcpy(base + offset, &value, 8);
}

// 共享内存通道写端。写端是唯一创建者：shm_unlink + O_CREAT（读端只读打开）。
class ChannelWriter {
public:
    bool Open() {
        if (base_ != nullptr) return true;
        shm_unlink(kChannelName);  // 清掉上次异常退出留下的残留对象
        fd_ = shm_open(kChannelName, O_CREAT | O_RDWR, 0600);
        if (fd_ < 0) {
            std::fprintf(stderr, "shm_open(%s) 失败 errno=%d\n", kChannelName, errno);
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
        sequence_ = 0;
        return true;
    }

    bool is_open() const { return base_ != nullptr; }

    // 写一帧，返回是否写成功。
    //
    // 顺序硬性要求（读端 readFrame：先读 seq 必须为偶数 → 读 heartbeat →
    // 读数据 → 再读 seq 必须与之前相同）：
    //   1. seq+1 变奇：写入中
    //   2. 写头部/实体/count/collision
    //   3. 写 heartbeat（必须在 seq 恢复偶数之前）
    //   4. seq+1 变偶：本帧完整可读
    // 若先恢复偶数再写 heartbeat，读端可能在两帧之间拿到「新数据 + 旧心跳」；
    // 反过来把 heartbeat 写在偶数 seq 之前，窗口内 seq 变化会让读端整帧作废重读。
    bool Publish(const WireFrame& frame, double heartbeat_seconds) {
        if (base_ == nullptr) return false;

        const std::uint32_t count = static_cast<std::uint32_t>(
            std::min<std::size_t>(frame.entities.size(), kMaxEntities));
        const std::uint32_t writable = frame.invalid ? 0u : count;

        ++sequence_;
        Store64(base_, kOffSeq, sequence_);  // 奇数：正在写
        // ARM64（Apple Silicon）是弱内存序：必须用屏障保证「seq 奇数」先于
        // 数据可见、数据/心跳全部可见后才恢复偶数 seq。否则读端可能看到
        // 旧 seq + 新数据，或新 seq + 旧心跳（实测过 1~2% 的错配）。
        std::atomic_thread_fence(std::memory_order_release);

        Store32(base_, kOffMagic, kChannelMagic);
        Store32(base_, kOffVersion, kChannelVersion);
        Store32(base_, kOffHeaderSize, kHeaderSize);
        Store32(base_, kOffCapacity, kMaxEntities);
        Store32(base_, kOffStride, kEntityStride);
        Store32(base_, kOffCount, writable);
        std::uint32_t flags = frame.reflection_ready ? kFlagReflectionReady : 0u;
        if (frame.invalid) flags |= kFlagInvalid;
        Store32(base_, kOffFlags, flags);
        Store32(base_, kOffWriterPid, static_cast<std::uint32_t>(getpid()));
        // 本工具没有碰撞观测源：只接受三态里明确的取值，越界当 unknown。
        const std::uint32_t collision =
            frame.collision <= kCollisionHit ? frame.collision : kCollisionUnknown;
        Store32(base_, kOffCollision, collision);

        for (std::uint32_t index = 0; index < writable; ++index) {
            const WireEntity& entity = frame.entities[index];
            std::uint8_t* slot =
                base_ + kEntitiesOffset + static_cast<std::size_t>(index) * kEntityStride;
            std::memcpy(slot + kOffEntX, &entity.x, 4);
            std::memcpy(slot + kOffEntY, &entity.y, 4);
            std::memcpy(slot + kOffEntW, &entity.w, 4);
            std::memcpy(slot + kOffEntH, &entity.h, 4);
            slot[kOffEntR] = entity.r;
            slot[kOffEntG] = entity.g;
            slot[kOffEntB] = entity.b;
            slot[kOffEntA] = entity.a;
            slot[kOffEntCategory] = entity.category;
            const std::string label = EncodeLabel(entity.label);
            slot[kOffEntLabelLen] = static_cast<std::uint8_t>(label.size());
            std::memset(slot + kOffEntLabel, 0, kLabelMaxBytes);
            if (!label.empty()) std::memcpy(slot + kOffEntLabel, label.data(), label.size());
        }

        StoreDouble(base_, kOffHeartbeat, heartbeat_seconds);

        std::atomic_thread_fence(std::memory_order_release);
        ++sequence_;
        Store64(base_, kOffSeq, sequence_);  // 偶数：本帧完整可读
        return true;
    }

private:
    int fd_ = -1;
    std::uint8_t* base_ = nullptr;
    std::uint64_t sequence_ = 0;
};

}  // namespace esp_tool
