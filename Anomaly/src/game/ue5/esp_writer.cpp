// ============================================================================
//  esp_writer.cpp — ESP 共享内存写端（Anomaly 插件，游戏进程内运行）
//
//  【它做什么】
//  每帧从 Anomaly 的 `anomaly.nte.entities` 服务分页取出实体快照（含世界坐标
//  包围盒 bounds_center / bounds_extent），用 `anomaly.ue5.ahud` 服务的
//  `project()` 把 8 个角投影成屏幕坐标，合成 2D 包围盒，再转成归一化坐标
//  写入 `/aurora_esp_v1` 共享内存。AuroraDrive 的浮层读这份数据画框。
//
//  【为什么是插件，而不是改 runtime 核心】
//  Anomaly 的架构边界（AGENTS.md「架构边界」一节）要求：runtime 负责生命
//  周期与调度，插件负责具体能力。ESP 是「读游戏数据 + 输出」这一类能力，
//  天然属于插件；改核心会破坏那条边界，也会扩大移植面。
//
//  【为什么复用 ahud.project() 而不是自己算投影矩阵】
//  EntityESP 已经验证过这条路：project 由宿主在 UE 的 Game 线程上提供，
//  内部用的是当前帧真实的相机矩阵。自己读 PlayerCameraManager 需要额外的
//  符号定位 + 偏移适配，而且换版本就失效 —— 复用现成服务是零成本且更稳。
//
//  【与 EntityESP 的关系】
//  两者读同一份数据源，区别只在出口：EntityESP 用 draw_rect 画在游戏内，
//  本插件写共享内存交给 AuroraDrive 的浮层画。所以本文件刻意不碰渲染，
//  也不被纳入 `src/render/` 与 `src/ui/`（架构决策已取消那两块）。
// ============================================================================

#include "anomaly/sdk/cpp.hpp"
#include "anomaly/esp_channel.h"

#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <limits>
#include <memory>
#include <string>
#include <thread>

#include <fcntl.h>
#include <mach/mach_time.h>
#if defined(__APPLE__)
#include <pthread.h>
#endif
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

namespace {

using namespace anomaly::esp;

// ── 写入端状态 ──────────────────────────────────────────────────────────
struct WriterState final {
    // 退出路径兜底：进程正常退出（游戏直接关窗 / exit()）时不会经过插件的
    // Stop/Unload，`g_writer` 作为静态对象在 __cxa_finalize 里隐式析构。此时
    // 心跳线程若仍 joinable，std::thread 析构会调用 std::terminate → SIGABRT
    // （2026-12-09 22:32 崩溃即此路径：exit → ~WriterState → terminate）。
    // 所以必须显式声明 noexcept 析构并在此收敛线程，Stop/Unload 已停过时
    // StopHeartbeat 幂等返回。
    ~WriterState() noexcept;
    int fd{-1};
    std::uint8_t* base{nullptr};
    std::uint64_t seq{0};
    bool reflection_ready{false};
    std::uint32_t last_collision{0};
    const AnomalyNteEntitiesServiceV1* entities{nullptr};
    const AnomalyUe5AhudServiceV1* ahud{nullptr};
    AnomalyGenerationHandleV1 ahud_subscription{};

    // 独立心跳线程：通道契约要求读端只认 heartbeat 判活，而写入通道绝不能
    // 依赖 AHUD 帧回调——ahudBindingReady=false 时宿主根本不派发 OnAhudFrame，
    // 帧回调没来就没人刷心跳，heartbeat 会永远停在 memset 后的 0。所以心跳由
    // 这条线程按固定节拍无条件写入，与帧数据（可能晚到或缺失）解耦。
    std::atomic<bool> heartbeat_running{false};
    std::thread heartbeat_thread;
};

WriterState g_writer;

// 心跳时间基准：mach 绝对秒（开机单调、跨进程同源、不计系统休眠）。
//
// 【为什么必须是 mach，而不是 CLOCK_MONOTONIC —— 实测依据，不是推测】
// 通道契约把 heartbeat 定义为「mach 绝对秒」（anomaly/esp_channel.h；读端
// EspIpc.swift 的 offHeartbeat 注释是同一口径），读端的当前时刻来自 Swift
// `ProcessInfo.systemUptime`，那也是 mach 绝对秒。本文件早期版本却用
// CLOCK_MONOTONIC 并注释「与 systemUptime 同基准」，那句话是错的：Darwin 的
// CLOCK_MONOTONIC 把系统休眠也计入，mach_absolute_time() 不计入。
// 2026-12-02 本机两进程实测，两者固定相差 1.877220 秒（两次取样完全一致），
// 这个差值正是本机累计休眠时长，并随每次休眠继续增长。
//
// 三条通道的读端均用 systemUptime 计算 age，允许 50ms 的负偏差。
double MonotonicSeconds() noexcept {
    mach_timebase_info_data_t timebase {};
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.denom == 0) return 0.0;
    return static_cast<double>(mach_absolute_time()) *
           static_cast<double>(timebase.numer) / static_cast<double>(timebase.denom) / 1e9;
}

// 时钟基准自检：心跳取时必须与「读端判活用的那个钟」在毫秒级内一致。
//
// 【参照钟为什么选 CLOCK_UPTIME_RAW】
// 它就是 Darwin 对 mach_absolute_time() 的 POSIX 封装，也正是 Swift
// `ProcessInfo.systemUptime` 的来源。插件里拿不到 Swift 的 ProcessInfo，用它等价。
//
// 【这条断言为什么不是恒真】
// 把上面的实现换回 CLOCK_MONOTONIC，本机（累计休眠 1.877s）算出的差值约 1.877 秒，
// 远超 0.05 秒阈值 → 返回 false → Load 拒绝加载。阈值留大是给两次取时之间的
// 调度抖动余量：正常实现下实测差值在微秒级。
//
// 返回 false 时 *delta 会被写成 NaN（参照钟读不到）或实际差值，供调用方打日志。
bool HeartbeatClockMatchesUptime(double* delta) noexcept {
    const double mach_seconds = MonotonicSeconds();
    struct timespec uptime_ts {};
    if (mach_seconds <= 0.0 || clock_gettime(CLOCK_UPTIME_RAW, &uptime_ts) != 0) {
        if (delta != nullptr) *delta = std::numeric_limits<double>::quiet_NaN();
        return false;
    }
    const double uptime_seconds = static_cast<double>(uptime_ts.tv_sec) +
                                  static_cast<double>(uptime_ts.tv_nsec) / 1e9;
    const double measured = mach_seconds - uptime_seconds;
    if (delta != nullptr) *delta = measured;
    return std::fabs(measured) < 0.05;
}

// 快照完整性判据：VALID 置位且 PARTIAL 未置位。
// 为什么必须校验（而不是"有数据就画"）：宿主在读取预算不足时会给出 PARTIAL
// 快照，其 bounds 是部分帧/旧帧拼出来的。照画的结果是框在屏幕上乱跳，
// 而用户只会描述成"框位置不准"，很难回溯到这一层。EntityESP 同样校验。
bool IsCompleteSnapshot(std::uint32_t flags) noexcept {
    return (flags & ANOMALY_NTE_SNAPSHOT_V1_VALID) != 0 &&
           (flags & ANOMALY_NTE_SNAPSHOT_V1_PARTIAL) == 0;
}

// ── 内部小工具：定宽写入（避免未对齐访问）────────────────────────────────
inline void StoreU32(std::uint8_t* base, std::size_t off, std::uint32_t v) {
    std::memcpy(base + off, &v, sizeof(v));
}
inline void StoreU64(std::uint8_t* base, std::size_t off, std::uint64_t v) {
    std::memcpy(base + off, &v, sizeof(v));
}
inline void StoreF64(std::uint8_t* base, std::size_t off, double v) {
    std::memcpy(base + off, &v, sizeof(v));
}
inline void StoreF32(std::uint8_t* base, std::size_t off, float v) {
    std::memcpy(base + off, &v, sizeof(v));
}

// 创建共享内存通道。返回 false 时插件仍可继续运行（只是没有 ESP 输出）。
bool CreateChannel() noexcept {
    if (g_writer.base != nullptr) return true;
    // 写端是通道的唯一创建者：清掉上次残留（异常退出会留下尺寸/权限异常的对象）
    shm_unlink(kChannelName);
    const int fd = shm_open(kChannelName, O_CREAT | O_RDWR, 0600);
    if (fd < 0) return false;
    if (ftruncate(fd, static_cast<off_t>(kTotalSize)) != 0) {
        close(fd);
        return false;
    }
    void* p = mmap(nullptr, kTotalSize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (p == MAP_FAILED) {
        close(fd);
        return false;
    }
    g_writer.fd = fd;
    g_writer.base = static_cast<std::uint8_t*>(p);
    std::memset(g_writer.base, 0, kTotalSize);

    StoreU32(g_writer.base, kOffMagic, kChannelMagic);
    StoreU32(g_writer.base, kOffVersion, kChannelVersion);
    StoreU32(g_writer.base, kOffHeaderSize, kHeaderSize);
    StoreU32(g_writer.base, kOffCapacity, kMaxEntities);
    StoreU32(g_writer.base, kOffStride, kEntityStride);
    StoreU32(g_writer.base, kOffWriterPid, static_cast<std::uint32_t>(getpid()));
    // 建链即写一次心跳：否则在独立心跳线程第一次落笔之前，读端会短暂读到
    // 头部清零后的 heartbeat=0，被判成「写端早已停止」。
    StoreF64(g_writer.base, kOffHeartbeat, MonotonicSeconds());
    return true;
}

void DestroyChannel() noexcept {
    if (g_writer.base != nullptr) {
        munmap(g_writer.base, kTotalSize);
        g_writer.base = nullptr;
    }
    if (g_writer.fd >= 0) {
        close(g_writer.fd);
        g_writer.fd = -1;
    }
    shm_unlink(kChannelName);
}

// ── 独立心跳线程 ────────────────────────────────────────────────────────
// 按 esp_channel.h 的 100ms 节拍刷新 heartbeat，数据序号由帧发布推进。
void HeartbeatLoop() noexcept {
    // 游戏满负载时默认优先级线程会被调度饿住，实测 heartbeat age 冲到 0.98s。
    // 升到 USER_INITIATED 拿到及时调度；不用 USER_INTERACTIVE——那是渲染主线程
    // 的等级，辅助线程不该抢它。设置失败只丢返回值，节拍照旧、线程不退出。
#if defined(__APPLE__)
    (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
#endif
    while (g_writer.heartbeat_running.load(std::memory_order_acquire)) {
        if (g_writer.base != nullptr) {
            StoreF64(g_writer.base, kOffHeartbeat, MonotonicSeconds());
        }
        std::this_thread::sleep_for(kHeartbeatInterval);
    }
}

// 建链成功后启动心跳线程；已运行则幂等返回。线程由 Unload 收回。
void StartHeartbeat() noexcept {
    if (g_writer.base == nullptr || g_writer.heartbeat_running.load(std::memory_order_acquire)) return;
    g_writer.heartbeat_running.store(true, std::memory_order_release);
    try {
        g_writer.heartbeat_thread = std::thread(HeartbeatLoop);
    } catch (...) {
        // 线程起不来不阻断插件：CreateChannel 已写过一次心跳，Stop/Unload 里
        // 仍会再写一次；只是周期刷新不可用。降级而非崩溃。
        g_writer.heartbeat_running.store(false, std::memory_order_release);
    }
}

void StopHeartbeat() noexcept {
    g_writer.heartbeat_running.store(false, std::memory_order_release);
    if (g_writer.heartbeat_thread.joinable()) {
        g_writer.heartbeat_thread.join();
    }
}

// 退出路径兜底（定义放在 StopHeartbeat 之后，与 memory_probe_runtime.cpp 的
// RuntimeState 同一写法）。进程退出不经过 Stop/Unload 时，静态对象 g_writer
// 在这里收敛心跳线程；已停过则 StopHeartbeat 幂等返回，不会二次 join。
WriterState::~WriterState() noexcept {
    StopHeartbeat();
}

// 把一条实体写成归一化包围盒记录。
// 归一化空间是**视口内 [0,1]、左上原点、y 向下**（与读端坐标约定一致）。
void WriteEntity(std::uint32_t index, float nx, float ny, float nw, float nh,
                 std::uint8_t r, std::uint8_t g, std::uint8_t b, std::uint8_t a,
                 Category category, const char* label) noexcept {
    const std::size_t o = kEntitiesOffset + static_cast<std::size_t>(index) * kEntityStride;
    StoreF32(g_writer.base, o + kOffEntX, nx);
    StoreF32(g_writer.base, o + kOffEntY, ny);
    StoreF32(g_writer.base, o + kOffEntW, nw);
    StoreF32(g_writer.base, o + kOffEntH, nh);
    g_writer.base[o + kOffEntR] = r;
    g_writer.base[o + kOffEntG] = g;
    g_writer.base[o + kOffEntB] = b;
    g_writer.base[o + kOffEntA] = a;
    g_writer.base[o + kOffEntCategory] = static_cast<std::uint8_t>(category);

    // 标签：UTF-8，按**字符边界**截断（与 Swift 侧 encodeLabel 同规则）
    std::size_t len = 0;
    if (label != nullptr) {
        len = ::strnlen(label, kLabelMaxBytes + 1);
        if (len > kLabelMaxBytes) len = kLabelMaxBytes;
        while (len > 0 && (static_cast<std::uint8_t>(label[len - 1]) & 0xC0u) == 0x80u) --len;
        if (len > 0) {
            const auto lead = static_cast<std::uint8_t>(label[len - 1]);
            const int need = (lead & 0xF0u) == 0xF0u ? 4 : (lead & 0xE0u) == 0xE0u ? 3
                            : (lead & 0xC0u) == 0xC0u ? 2 : 1;
            if (need > 1) --len;
        }
    }
    g_writer.base[o + kOffEntLabelLen] = static_cast<std::uint8_t>(len);
    if (len > 0) std::memcpy(g_writer.base + o + kOffEntLabel, label, len);
}

// 按实体类别给颜色（读端直接用，不做调色）。
// 配色沿用 EntityESP 的语义分组，让两处显示的同一实体看起来一致。
struct Rgba final { std::uint8_t r, g, b, a; };

Rgba ColorFor(std::uint32_t flags) noexcept {
    // ANOMALY_NTE_ENTITY_V1_LOCAL_PLAYER 是自车标记（见 SDK services/nte.h）
    if ((flags & ANOMALY_NTE_ENTITY_V1_LOCAL_PLAYER) != 0) {
        return {255, 255, 255, 255};   // 白：自车
    }
    return {0x20, 0xE5, 0xFF, 0xFF};   // 青：其它实体（与项目主题色一致）
}

Category CategoryFor(std::uint32_t flags) noexcept {
    if ((flags & ANOMALY_NTE_ENTITY_V1_LOCAL_PLAYER) != 0) return Category::kSelfVehicle;
    return Category::kVehicle;
}

// ── 核心：一帧的采集 + 投影 + 写入 ───────────────────────────────────────
//
//  【运行在 UE 的 Game 线程上】AHUD 的 draw 回调由宿主在游戏线程串行调用，
//  `page()` 与 `project()` 都只能在这个域里用。所以我们**不在**插件自己的
//  Update 里读数据，而是在这个回调里完成采集与写入 —— 这样拿到的投影
//  一定对应当前这一帧，不会出现「用上一帧相机矩阵投影这一帧实体」的错位。
void ANOMALY_CALL OnAhudFrame(void* /*user*/, const AnomalyUe5AhudFrameV1* frame) noexcept {
    if (frame == nullptr || g_writer.base == nullptr) return;
    if (frame->viewport_width == 0 || frame->viewport_height == 0) return;
    const auto* service = g_writer.entities;
    if (service == nullptr || service->frame == nullptr || service->page == nullptr) {
        // 没有实体服务：仍要发「反射未就绪」，让读端知道通道活着但没数据
        g_writer.seq += 1;
        StoreU64(g_writer.base, kOffSeq, g_writer.seq);
        StoreU32(g_writer.base, kOffFlags, kFlagReflectionReady);
        StoreU32(g_writer.base, kOffCount, 0);
        StoreU32(g_writer.base, kOffCollision,
                 static_cast<std::uint32_t>(CollisionState::kUnknown));
        g_writer.seq += 1;
        StoreU64(g_writer.base, kOffSeq, g_writer.seq);
        return;
    }

    // 1) 取当前帧的世代号（分页读取必须锁定同一代，否则会混帧）
    AnomalyNteEntityFrameV1 frame_info{};
    frame_info.struct_size = sizeof(frame_info);
    const AnomalyStatusV1 frame_status = service->frame(service->user, &frame_info);
    if (frame_status.code != ANOMALY_STATUS_V1_OK) return;
    // 世代号为 0 或快照不完整 → 本帧不发布（保持上一帧，读端会按新鲜度降级）
    if (frame_info.generation == 0 || !IsCompleteSnapshot(frame_info.flags)) return;

    const float viewport_w = static_cast<float>(frame->viewport_width);
    const float viewport_h = static_cast<float>(frame->viewport_height);

    // 2) 分页读实体，逐条投影，写入槽位
    std::array<AnomalyNteEntitySnapshotV1, ANOMALY_NTE_ENTITY_PAGE_V1_MAX_CAPACITY> page {};
    std::uint32_t offset = 0;
    std::uint32_t written = 0;
    bool complete = false;

    for (;;) {
        for (auto& snapshot : page) {
            snapshot = AnomalyNteEntitySnapshotV1{};
            snapshot.struct_size = sizeof(snapshot);
        }
        AnomalyNteEntityPageRequestV1 request {
            sizeof(request), 0, frame_info.generation, offset,
            static_cast<std::uint32_t>(page.size()), 0, 0, 0, 0, 0};
        AnomalyNteEntityPageResultV1 result {};
        result.struct_size = sizeof(result);
        const AnomalyStatusV1 status = service->page(service->user, &request, page.data(), &result);
        if (status.code != ANOMALY_STATUS_V1_OK) return;
        if (result.generation != frame_info.generation) return;   // 世代变了，本帧作废
        if (!IsCompleteSnapshot(result.flags)) return;
        if (result.returned > page.size()) return;

        for (std::uint32_t i = 0; i < result.returned; ++i) {
            if (written >= kMaxEntities) { complete = true; break; }
            const AnomalyNteEntitySnapshotV1& snap = page[i];
            // 同一世代 + 快照完整才可信（混代会把上一帧的实体画到这一帧上）
            if (snap.handle.generation != frame_info.generation) continue;
            if (!IsCompleteSnapshot(snap.flags)) continue;

            // 跳过包围盒非有限的实体（反射读坏时的典型表现）
            bool finite = true;
            for (int axis = 0; axis < 3; ++axis) {
                if (!std::isfinite(snap.bounds_center[axis]) ||
                    !std::isfinite(snap.bounds_extent[axis]) ||
                    snap.bounds_extent[axis] < 0.0) {
                    finite = false;
                    break;
                }
            }
            if (!finite) continue;

            // 投影 8 个角 → 屏幕包围盒（与 EntityESP::ProjectEntityBox 同法）
            float left = 1e30f, top = 1e30f, right = -1e30f, bottom = -1e30f;
            bool projected_any = false;
            for (std::uint32_t corner = 0; corner < 8; ++corner) {
                double world[3] {};
                for (int axis = 0; axis < 3; ++axis) {
                    const double sign = (corner & (1u << axis)) != 0 ? 1.0 : -1.0;
                    world[axis] = snap.bounds_center[axis] + snap.bounds_extent[axis] * sign;
                }
                float screen[2] {};
                double depth = 0.0;
                // ⚠️ 返回值语义：**0 = 失败，非 0 = 成功**（与 EntityESP 的
                // ProjectEntityBox 一致，那是已验证过的参考实现）。
                // 2026-11-27 单元测试抓到初版把这里写反了（用 != 0 跳过），
                // 结果所有投影成功的角点都被丢掉、一个框都画不出来。
                if (frame->project(frame->user, world, screen, &depth) == 0) continue;
                if (!std::isfinite(screen[0]) || !std::isfinite(screen[1])) continue;
                left = (std::min)(left, screen[0]);
                top = (std::min)(top, screen[1]);
                right = (std::max)(right, screen[0]);
                bottom = (std::max)(bottom, screen[1]);
                projected_any = true;
            }
            if (!projected_any) continue;
            if (right - left < 1.0f || bottom - top < 1.0f) continue;   // 屏幕上太小
            // 完全在视口外就跳过
            if (right < 0.0f || bottom < 0.0f || left > viewport_w || top > viewport_h) continue;

            // 3) 屏幕像素 → 归一化（左上原点，y 向下）——与读端约定一致
            //    这里不裁剪到 [0,1]：越界部分由读端交给 SwiftUI 裁掉，
            //    保留真实几何比在这里硬裁更容易发现投影错误。
            const float nx = left / viewport_w;
            const float ny = top / viewport_h;
            const float nw = (right - left) / viewport_w;
            const float nh = (bottom - top) / viewport_h;

            const Rgba color = ColorFor(snap.flags);
            char label[32] {};
            if (snap.class_name_id != 0) {
                std::snprintf(label, sizeof(label), "cls%u", snap.class_name_id);
            }
            WriteEntity(written, nx, ny, nw, nh, color.r, color.g, color.b, color.a,
                        CategoryFor(snap.flags), label);
            ++written;
        }

        const std::uint32_t consumed = offset + result.returned;
        if (consumed >= result.total_matches || written >= kMaxEntities) { complete = true; break; }
        if (result.next_offset <= offset) return;   // 宿主返回异常，避免死循环
        offset = result.next_offset;
    }

    // 4) 发布：seq 加一（奇，写入中）→ 写头 → seq 再加一（偶，稳定）
    //    ⚠️ 严格按这个顺序：读端只在「写了偶数 seq 且前后一致」时接受数据。
    g_writer.seq += 1;
    StoreU64(g_writer.base, kOffSeq, g_writer.seq);

    std::uint32_t flags = 0;
    if (complete) flags |= kFlagReflectionReady;
    if (!complete) flags |= kFlagInvalid;   // 分页没走完：这一帧不完整，让浮层别用
    StoreU32(g_writer.base, kOffFlags, flags);
    // 碰撞：本插件目前**没有**可靠的碰撞观测源（需要 hook UE 的碰撞事件），
    // 必须显式写 unknown —— 写 clear 会让 AuroraDrive 的 RL 抑制掉它自己的
    // 「速度骤降」推断，反而丢掉现有的碰撞信号。
    StoreU32(g_writer.base, kOffCollision,
             static_cast<std::uint32_t>(CollisionState::kUnknown));
    StoreU32(g_writer.base, kOffCount, written);
    // 心跳不再在帧回调里刷新：由独立心跳线程无条件维护（见 HeartbeatLoop）。
    // 帧回调这里只负责 seq/data 的发布。
    g_writer.seq += 1;
    StoreU64(g_writer.base, kOffSeq, g_writer.seq);
}

// ── 插件生命周期 ────────────────────────────────────────────────────────

// 前置声明：Start/Stop 里要用（定义放在文件末尾，避免为一个小函数再开一份头文件）
bool AhudAvailable(const AnomalyUe5AhudServiceV1* service) noexcept;

AnomalyStatusV1 ANOMALY_CALL Load(const AnomalyHostApiV1* host, void** context) {
    if (host == nullptr || context == nullptr) {
        return {ANOMALY_STATUS_V1_INVALID_ARGUMENT, 0, {}};
    }
    *context = nullptr;

    // 时钟基准自检：心跳与读端判活必须同源。失败就拒绝加载，而不是带着错误
    // 心跳继续写——那种情况读端会把「写端已死」永久判成「新鲜」，是静默错数据。
    double clock_delta = 0.0;
    if (!HeartbeatClockMatchesUptime(&clock_delta)) {
        std::fprintf(stderr,
                     "[esp-writer] heartbeat clock self-check failed: "
                     "mach vs CLOCK_UPTIME_RAW delta=%.6fs (limit 0.05s)\n",
                     clock_delta);
        return {ANOMALY_STATUS_V1_FAILED, 0, {}};
    }

    const anomaly::sdk::Host host_view(host);

    const auto entities = host_view.Query<AnomalyNteEntitiesServiceV1>(
        ANOMALY_NTE_ENTITIES_SERVICE_V1_ID, ANOMALY_NTE_ENTITIES_SERVICE_V1_VERSION);
    const auto ahud = host_view.Query<AnomalyUe5AhudServiceV1>(
        ANOMALY_UE5_AHUD_SERVICE_V1_ID, ANOMALY_UE5_AHUD_SERVICE_V1_VERSION);
    if (!ahud) return {ANOMALY_STATUS_V1_UNAVAILABLE, 0, {}};

    g_writer.entities = entities ? entities.get() : nullptr;
    g_writer.ahud = ahud.get();
    g_writer.ahud_subscription = {};

    if (!CreateChannel()) {
        // 通道建不出来不阻断插件加载：读端会按「无通道」正常降级。
        // 不返回错误，是因为 ESP 输出属于可选增强，不该让整个插件失败。
        return anomaly::sdk::Ok();
    }
    // 通道一旦建立就启动独立心跳线程：与 AHUD 帧回调完全解耦，帧数据晚到
    // 或绑定未就绪时心跳照常跳，读端不会把活写端误判成死写端。
    StartHeartbeat();
    return anomaly::sdk::Ok();
}

AnomalyStatusV1 ANOMALY_CALL Start(void* /*plugin_context*/) {
    if (!AhudAvailable(g_writer.ahud)) return {ANOMALY_STATUS_V1_UNAVAILABLE, 0, {}};
    if (g_writer.ahud_subscription.id != 0) return anomaly::sdk::Ok();
    AnomalyGenerationHandleV1 handle {};
    const AnomalyStatusV1 status =
        g_writer.ahud->subscribe(g_writer.ahud->user, OnAhudFrame, nullptr, &handle);
    if (status.code != ANOMALY_STATUS_V1_OK) return status;
    if (handle.id == 0 || handle.generation == 0) {
        return {ANOMALY_STATUS_V1_FAILED, 0, {}};
    }
    g_writer.ahud_subscription = handle;
    return anomaly::sdk::Ok();
}

AnomalyStatusV1 ANOMALY_CALL Stop(void* /*plugin_context*/, std::uint32_t /*deadline_ms*/) {
    if (g_writer.ahud_subscription.id != 0) {
        const AnomalyGenerationHandleV1 handle = g_writer.ahud_subscription;
        g_writer.ahud_subscription = {};
        if (AhudAvailable(g_writer.ahud)) {
            static_cast<void>(g_writer.ahud->unsubscribe(g_writer.ahud->user, handle));
        }
    }
    // 先停心跳线程，再写失效标记：否则线程可能在标记后继续把 heartbeat
    // 刷成「新鲜的活写端」，与 kFlagInvalid 自相矛盾。
    StopHeartbeat();
    // 停止时把通道标成 invalid：让 AuroraDrive 立刻清空浮层，而不是等心跳过期。
    if (g_writer.base != nullptr) {
        g_writer.seq += 1;
        StoreU64(g_writer.base, kOffSeq, g_writer.seq);
        StoreU32(g_writer.base, kOffFlags, kFlagInvalid);
        StoreU32(g_writer.base, kOffCount, 0);
        StoreF64(g_writer.base, kOffHeartbeat, MonotonicSeconds());
        g_writer.seq += 1;
        StoreU64(g_writer.base, kOffSeq, g_writer.seq);
    }
    return anomaly::sdk::Ok();
}

void ANOMALY_CALL Unload(void* /*plugin_context*/) {
    StopHeartbeat();   // 幂等：Stop 已停过则 joinable() 为假
    DestroyChannel();
    g_writer.entities = nullptr;
    g_writer.ahud = nullptr;
}

// AHUD 订阅可用性检查（与其他插件同款：struct_size + 函数指针都到位）
bool AhudAvailable(const AnomalyUe5AhudServiceV1* service) noexcept {
    return service != nullptr && service->subscribe != nullptr && service->unsubscribe != nullptr;
}

}  // namespace

ANOMALY_SDK_EXPORT AnomalyStatusV1 ANOMALY_CALL AnomalyPluginEntryV1(
    AnomalyPluginDescriptorV1* descriptor) {
    if (descriptor == nullptr || descriptor->struct_size < sizeof(*descriptor)) {
        return {ANOMALY_STATUS_V1_INVALID_ARGUMENT, 0, {}};
    }
    AnomalyPluginDescriptorV1 desc {};
    desc.struct_size = sizeof(desc);
    desc.api_major = ANOMALY_PLUGIN_API_V1_MAJOR;
    desc.api_minor = ANOMALY_PLUGIN_API_V1_MINOR;
    desc.id = anomaly::sdk::StringView("anomaly.esp-writer");
    desc.name = anomaly::sdk::StringView("ESP Writer");
    desc.author = anomaly::sdk::StringView("Anomaly");
    desc.version = anomaly::sdk::StringView("1.0.0");
    desc.on_load = Load;
    desc.on_start = Start;
    desc.on_stop = Stop;
    desc.on_unload = Unload;
    desc.on_update = nullptr;
    desc.on_draw = nullptr;
    desc.on_overlay = nullptr;
    *descriptor = desc;
    return anomaly::sdk::Ok();
}
