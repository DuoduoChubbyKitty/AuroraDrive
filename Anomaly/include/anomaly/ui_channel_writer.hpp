#pragma once

// ============================================================================
//  ui_channel_writer.hpp — /aurora_ui_v1 写端的进程内组装与发布接口
//
//  与 ui_channel.h 的分工：
//    · ui_channel.h    = **二进制布局契约**（偏移、类型、容量、枚举），读写双方共用；
//    · 本文件          = 写端内部 API（把一帧的窗口/控件装进 Frame 再发布），
//                        读端不需要、也不应该依赖它。
//
//  为什么把发布逻辑与 headless 服务拆开：
//    headless 服务负责"把插件的调用记成结构体"，发布负责"把结构体安全地
//    怼进共享内存并维护 seq/心跳"。两者出错方式完全不同（前者是语义错、
//    后者是竞态错），混在一个文件里既难测也难审。
// ============================================================================

#include "anomaly/ui_channel.h"

#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace anomaly::ui_channel {

// 一帧里的一个控件。字段与 ControlRecord 一一对应，但用 C++ 类型持有字符串，
// 由 Publish 负责按容量截断——调用方不必自己保证长度。
struct FrameControl {
    ControlKind kind{ControlKind::kText};
    std::uint32_t flags{0};
    std::int32_t value_int{0};
    float value_float{0.0f};
    float value_min{0.0f};
    float value_max{0.0f};
    double value_double{0.0};
    std::uint32_t value_color_rgba{0};
    std::string label;
    std::string value_text;
};

// 一帧里的一个窗口。控件按出现顺序连续存放，窗口记录用 control_first/count
// 指向控件数组的区间，读端不必全表扫描就能分组。
struct FrameWindow {
    std::string plugin_id;     // 例：anomaly.wallet-collector
    std::string display_name;  // 未知时留空（读端回退到 plugin_id）
    std::string title;
    std::uint32_t flags{0};
    // 采集阶段因单窗口上限丢弃的控件数（发布时与容量截断一起计入头部）。
    std::uint32_t dropped_controls{0};
    std::vector<FrameControl> controls;
};

struct Frame {
    std::vector<FrameWindow> windows;
};

/// 发布结果。失败不致命——通道打不开时 UI 服务照常工作，只是没有导出。
struct PublishResult {
    bool written{false};
    bool channel_open{false};
    std::uint32_t dropped_controls{0};
    std::uint32_t dropped_windows{0};
};

/// shm 写端。进程内单例（由 headless UI 服务持有），线程安全由调用方保证
/// （与插件 Draw 同一线程串行调用），内部不取锁。
class Writer final {
public:
    Writer() = default;
    Writer(const Writer&) = delete;
    Writer& operator=(const Writer&) = delete;
    ~Writer();

    /// 建链并发布一帧空状态。失败时 error 给出可读原因，调用方继续运行。
    ///
    /// 会先 shm_unlink 再 O_CREAT：写端是通道的唯一所有者，上次异常退出
    /// 可能留下尺寸/权限损坏的对象。**只允许一个写端进程存在**。
    bool Open(std::string& error);

    /// 关链：发布"写端已退出"状态后 munmap，并 unlink 自己创建的对象。
    void Close() noexcept;

    [[nodiscard]] bool IsOpen() const noexcept { return base_ != nullptr; }
    [[nodiscard]] const std::string& LastError() const noexcept { return last_error_; }

    /// 发布一整帧。内部按 seq 奇偶协议写入：奇=写入中、偶=稳定。
    /// 内容与上一帧完全相同时只更新心跳，不做整块拷贝（空闲时几乎零开销）。
    /// 因此「seq / frame_serial / built_at 不动 + heartbeat 前进」是**健康静止态**，
    /// 不是发布线程停摆；判活只认 heartbeat（见 ui_channel.h 的字段偏移说明）。
    PublishResult Publish(const Frame& frame) noexcept;

    /// 只刷新心跳（没有任何插件绘制时也要让读端知道写端还活着）。
    void Heartbeat() noexcept;

    /// mach 绝对秒：与读端 ProcessInfo.systemUptime 同基准。
    /// **绝不能换成 CLOCK_MONOTONIC**：Darwin 的 CLOCK_MONOTONIC 计入系统休眠，
    /// 本机实测比 mach 大 1.88s 且随休眠累积，会让读端把"来自未来"判成新鲜，
    /// 判活永久失效（本项目已因此出过 P0）。
    static double MachSeconds() noexcept;

    /// 心跳时钟自检：sample() 的实际输出必须与 CLOCK_UPTIME_RAW 同基准。
    /// 断言对象是 sample() 的输出而不是重新算一遍 mach——否则生产取时函数
    /// 被改成任何东西检查都恒为真，等于没有保护。公开是为让自测能传假函数
    /// 证明这条守卫真的会失败。
    static bool HeartbeatClockMatchesUptime(double (*sample)() noexcept, double* delta) noexcept;

    static constexpr double kHeartbeatClockToleranceSeconds = 0.05;

private:
    std::uint8_t* base_{nullptr};
    int fd_{-1};
    // 实际使用的通道名。默认 kChannelName；仅当环境变量
    // ANOMALY_UI_CHANNEL_NAME 给出合法名字时才改用（自检/多实例隔离用）。
    std::string channel_name_{kChannelName};
    std::uint64_t seq_{0};
    double writer_started_{0.0};
    double last_heartbeat_{0.0};

    // 上一帧已发布内容的影子副本，用于"内容未变则只刷心跳"。
    std::vector<std::uint8_t> shadow_controls_;
    std::vector<std::uint8_t> shadow_windows_;
    std::uint32_t shadow_control_count_{0};
    std::uint32_t shadow_window_count_{0};
    std::uint32_t shadow_flags_{0};
    // 是否已成功发布过至少一帧。没有它，第一帧空状态会被判成"内容未变"而
    // 只刷心跳，头部永远停在 kFlagNoFrame。
    bool published_once_{false};

    std::string last_error_;

    [[nodiscard]] Header* Header() noexcept;
    void WipeAndMarkGone() noexcept;
};

/// 从宿主注入的窗口标题里拆出「可见标题 + 插件 ID」。
///
/// plugin_manager 的 ProxyBeginWindow 会把标题改写成
///   `<可见标题>###anomaly-plugin:<hex(plugin_id)>:<hex(local_id)>`
/// 这里逆出 plugin_id。没有该后缀时（例如测试直接调用服务表）plugin_id 为空，
/// 可见标题就是原样。
void SplitNamespacedTitle(std::string_view raw, std::string& visible_title,
                          std::string& plugin_id);

}  // namespace anomaly::ui_channel
