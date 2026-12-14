#pragma once

// ============================================================================
//  esp_channel.h — ESP（游戏画面实时框框）共享内存写端契约
//
//  ⚠️ 本文件是 `Sources/AuroraDrive/Core/EspIpc.swift` 的 **C++ 镜像**。
//     两侧偏移必须逐字段一致；改任何一侧都必须同步另一侧并升
//     `kEspChannelVersion`。读端会拒绝版本不匹配的通道（不猜布局）。
//
//  【为什么走共享内存而不是 IPC 消息】
//  ESP 数据是 30Hz 的小批量定长记录（几十条 × 64B）。走 socket 意味着每帧
//  一次序列化 + 一次系统调用 + 一次对端唤醒；共享内存是写端 memcpy、读端
//  直接 load，两侧零协调。帧通道 `/aurora_frame_v1` 已验证过这条路。
//
//  【为什么单独开通道，不塞进帧通道】
//  写端不同（本模块在**游戏进程内**，帧通道写端是 AuroraDrive 引擎进程）、
//  数据形状不同（实体列表 vs 75MB 像素）、生命周期独立（游戏没开/未注入时
//  读端必须能干净降级）。合在一起会让两个协议互相污染版本语义。
//
//  【对齐要求（硬性）】
//  Swift 读端用 `load(fromByteOffset:as:)` 读字段，**未对齐访问是运行时崩溃**
//  （不是编译错误）。故：
//    · 所有 8 字节字段（seq / heartbeat）必须落在 8 字节边界；
//    · 实体区起点 4096、步长 64，天然 8 字节对齐；
//    · 本文件用 `static_assert` 把这套约束钉死，改偏移时编译期就会失败。
// ============================================================================

#include <chrono>
#include <cstddef>
#include <cstdint>

namespace anomaly::esp {

// ── 通道常量（必须与 EspChannelLayout 一致）────────────────────────────
inline constexpr const char* kChannelName = "/aurora_esp_v1";
inline constexpr std::uint32_t kChannelVersion = 1u;
// 'AESP' 大端序
inline constexpr std::uint32_t kChannelMagic = 0x41455350u;
inline constexpr std::uint32_t kHeaderSize = 4096u;
inline constexpr std::uint32_t kMaxEntities = 256u;
inline constexpr std::uint32_t kEntityStride = 64u;
inline constexpr std::uint32_t kLabelMaxBytes = 40u;

// 整个映射区大小（= 4096 + 256×64 = 20480）。
// ⚠️ macOS 的 shm 对象按 16KB 页向上取整，`fstat` 会报 32768 —— 读端按
//    "≥ 本值" 校验，不要写成"等于"（Swift 侧已踩过，注释在那一边）。
inline constexpr std::size_t kTotalSize =
    kHeaderSize + static_cast<std::size_t>(kMaxEntities) * kEntityStride;

// 心跳与数据帧独立。读端超过 0.75s 标陈旧，超过 1.25s 判失联。
inline constexpr std::chrono::milliseconds kHeartbeatInterval{100};
inline constexpr double kStaleAfterSec = 0.75;
inline constexpr double kWriterGoneAfterSec = 1.25;

// ── 头部字段偏移（顺序与 Swift 完全一致）──────────────────────────────
inline constexpr std::size_t kOffMagic = 0;
inline constexpr std::size_t kOffVersion = 4;
inline constexpr std::size_t kOffHeaderSize = 8;
inline constexpr std::size_t kOffCapacity = 12;
inline constexpr std::size_t kOffStride = 16;
inline constexpr std::size_t kOffFlags = 20;
inline constexpr std::size_t kOffCount = 24;
inline constexpr std::size_t kOffWriterPid = 28;
inline constexpr std::size_t kOffSeq = 32;        // uint64，8 字节对齐
inline constexpr std::size_t kOffHeartbeat = 40;  // double，8 字节对齐
inline constexpr std::size_t kOffCollision = 48;  // uint32

// ── 单条实体字段偏移 ──────────────────────────────────────────────────
inline constexpr std::size_t kEntitiesOffset = kHeaderSize;
inline constexpr std::size_t kOffEntX = 0;          // float
inline constexpr std::size_t kOffEntY = 4;          // float
inline constexpr std::size_t kOffEntW = 8;          // float
inline constexpr std::size_t kOffEntH = 12;         // float
inline constexpr std::size_t kOffEntR = 16;         // uint8
inline constexpr std::size_t kOffEntG = 17;         // uint8
inline constexpr std::size_t kOffEntB = 18;         // uint8
inline constexpr std::size_t kOffEntA = 19;         // uint8
inline constexpr std::size_t kOffEntCategory = 20;  // uint8
inline constexpr std::size_t kOffEntLabelLen = 21;  // uint8
inline constexpr std::size_t kOffEntLabel = 24;     // char[40]

// ── 头部位域 ──────────────────────────────────────────────────────────
inline constexpr std::uint32_t kFlagInvalid = 1u << 0;          // 本帧坐标不可信
inline constexpr std::uint32_t kFlagReflectionReady = 1u << 1;  // UE5 反射已就绪

// ── 碰撞三态（与 EspCollisionState 一一对应）──────────────────────────
enum class CollisionState : std::uint32_t {
    kUnknown = 0,  // 无可靠观测 → 读端回落到「速度骤降」推断
    kClear = 1,    // 明确没撞 → 读端抑制推断
    kHit = 2,      // 明确撞了 → 读端直接采信
};

// ── 实体类别 ──────────────────────────────────────────────────────────
enum class Category : std::uint8_t {
    kUnknown = 0,
    kVehicle = 1,
    kPedestrian = 2,
    kItem = 3,
    kSelfVehicle = 4,
    kHazard = 5,
};

// 一条待写入的实体（**屏幕归一化坐标**，左上原点，y 向下）。
//
// 为什么这里是归一化而不是像素/世界坐标：
//   · 世界坐标 → 屏幕需要相机矩阵，写端（本模块）能拿到，读端拿不到也不该懂；
//   · 像素坐标需要读端先告诉写端屏幕分辨率，多一次同步；
//   · 归一化后读端用 CGDisplayBounds 自己换算，斜杠式解耦。
struct Entity {
    float x = 0.0f;
    float y = 0.0f;
    float width = 0.0f;
    float height = 0.0f;
    std::uint8_t r = 255;
    std::uint8_t g = 255;
    std::uint8_t b = 255;
    std::uint8_t a = 255;
    Category category = Category::kUnknown;
    // UTF-8，最长 kLabelMaxBytes。**截断必须落在字符边界**（见 EncodeLabel）。
    const char* label = nullptr;
};

// ── 编译期契约校验 ───────────────────────────────────────────────────
// 为什么用 static_assert 而不是只写注释：注释不会在偏移被改错时报警，
// 而这里的错会直接让读端崩溃（未对齐）或画出错位的框（字段错位）。
static_assert(kOffSeq % 8 == 0, "seq 必须 8 字节对齐（Swift load UInt64）");
static_assert(kOffHeartbeat % 8 == 0, "heartbeat 必须 8 字节对齐");
static_assert(kEntitiesOffset % 8 == 0, "实体区起点必须 8 字节对齐");
static_assert(kEntityStride % 8 == 0, "实体步长必须 8 字节对齐");
static_assert(kOffEntLabel + kLabelMaxBytes <= kEntityStride, "标签不得越过单条记录");
static_assert(kOffEntCategory == kOffEntR + 4, "RGBA 后紧跟 category（与 Swift selfCheck 对齐）");
static_assert(kTotalSize == 20480, "总大小变更必须同步 Swift EspChannelLayout.totalSize");

}  // namespace anomaly::esp