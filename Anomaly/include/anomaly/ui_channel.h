#pragma once

// ============================================================================
//  ui_channel.h — /aurora_ui_v1：插件 UI 状态只读导出通道（C++ 侧契约）
//
//  ⚠️ 本文件是 AuroraDrive 前端读端（Sources/AuroraDrive/Core/UiIpc.swift）的
//     **唯一布局事实源**。两侧偏移必须逐字段一致；改任何字段/偏移/容量都必须
//     +1 kChannelVersion，读端见到版本不匹配直接拒绝映射，不猜布局。
//
//  【架构方向：插件适配前端，不是前端适配插件】
//    本协议**不认识任何具体插件**。它只描述「控件类型 + 标签 + 值 + 所属插件」。
//    前端预先定义自己能渲染哪些类型（见 ControlKind 表），任何插件——包括将来
//    才有、今天还不存在的插件——只要按这套接口描述界面，前端**不改一行代码**
//    就能自动渲染。新增插件不需要新协议、不需要新字段。
//
//  【这条通道是什么】
//    macOS 上 Anomaly 是纯后端（不建窗口、不初始化 ImGui/Metal），插件的
//    on_draw 仍然每帧调用 begin_window/text/button/checkbox/slider。本通道把
//    这些调用**记录下来**，把「插件身份 + 窗口标题 + 控件标签 + 当前值」按帧
//    发布到共享内存，由 AuroraDrive 自己决定怎么画。**只读、单向**：没有任何
//    交互回传，所有交互类函数在写端一律返回「未交互」。
//
//  【为什么沿用 esp_channel.h 的前 48 字节】
//    读端可以复用同一套「校验魔数 → 校验版本 → 读 seq」骨架，排查时不必记
//    两套偏移。48 字节之后是 UI 通道自有字段，互不兼容——所以魔数不同。
//
//  【三条不可违反的规则】
//    1) 共享内存里绝对不存指针：两进程 ASLR 基址不同，所有引用写成
//       「记录内下标 + 长度」。插件身份也不是指针，是内联的 UTF-8 字节。
//    2) 8 字节字段必须 8 字节对齐：Swift 用 load(fromByteOffset:as:)，未对齐
//       是运行时崩溃而不是编译错误。本文件用 static_assert 逐个钉死偏移。
//    3) 容量不足必须截断并置标志，绝不静默丢：读端据标志告知用户"面板太长"。
//
//  【容量依据（2026-12-02 实测；2026-12-03 按独立核验更正口径）】
//    · 口径：全仓 **52** 个 plugin.cpp（含 plugins/NteCombatTracker/src/plugin.cpp
//      子目录文件；初版报 51 是漏了它）。
//    · 窗口：**单插件最多 1 个窗口**；macOS 构建图运行目录部署 8 个包。
//      取 64 槽 = 部署量的 8 倍，也是 ui-macos-plan.md §T1.4 的建议值。
//    · 控件调用点：全仓合计约 **880**（独立核验口径；初版报 883 属统计口径
//      小误，不影响容量结论），单插件最多 **305**（BetterPose：111 text /
//      90 button / 53 checkbox / 37 slider）。取 2048 槽 = 全仓总量的 2.3 倍，
//      覆盖"所有插件同帧绘制"的假想最坏情况；单窗口上限 512 > 最大的 305。
//    · 标签 96B（≈32 个汉字）、窗口标题 168B（宿主会追加 ### 命名空间后缀）、
//      文本值 48B，超长截断并置标志。
//    · 总大小 4096 + 2048×192 + 64×384 = 421,888 B（26 个 16KB 页）。
// ============================================================================

#include <cstddef>
#include <cstdint>

namespace anomaly::ui_channel {

// ── 通道常量 ──────────────────────────────────────────────────────────
// macOS POSIX shm 名字上限 31 字节（含前导 '/'），超了 shm_open 返回
// ENAMETOOLONG(63)。本名 13 字节，余量充足。
inline constexpr const char* kChannelName = "/aurora_ui_v1";
// 自检/多实例通道名。**不要用生产名跑自检**：自检的清理会 shm_unlink，
// 可能删掉正在运行的真实写端通道（ESP 通道 2026-11-27 踩过）。
inline constexpr const char* kSelfTestChannelName = "/aurora_ui_selftest_v1";
// 环境变量覆盖通道名（仅自检/诊断用；生产不得设置）。校验：以 '/' 开头、
// 不含其它 '/'、总长 ≤ 31。
inline constexpr const char* kChannelNameEnvironment = "ANOMALY_UI_CHANNEL_NAME";

inline constexpr std::uint32_t kChannelVersion = 1u;
// 'AUI0' 大端序：A=0x41 U=0x55 I=0x49 0=0x30。
inline constexpr std::uint32_t kChannelMagic = 0x41554930u;

inline constexpr std::uint32_t kHeaderSize = 4096u;
inline constexpr std::uint32_t kMaxControls = 2048u;
inline constexpr std::uint32_t kControlStride = 192u;
inline constexpr std::uint32_t kMaxWindows = 64u;
inline constexpr std::uint32_t kWindowStride = 384u;
// 单窗口控件上限：覆盖全仓最大的 BetterPose（305 个调用点）。
inline constexpr std::uint32_t kMaxControlsPerWindow = 512u;

// 插件身份：不是指针，是内联 UTF-8。96B 足够容纳任何 `anomaly.xxx` 包名。
inline constexpr std::uint32_t kPluginIdMaxBytes = 96u;
inline constexpr std::uint32_t kDisplayNameMaxBytes = 96u;
inline constexpr std::uint32_t kLabelMaxBytes = 96u;
inline constexpr std::uint32_t kTitleMaxBytes = 168u;
inline constexpr std::uint32_t kValueTextMaxBytes = 48u;

// 整个映射区大小（= 4096 + 2048×192 + 64×384 = 421888）。
// ⚠️ macOS 的 shm 对象按 16KB 页向上取整：421888 / 16384 = 25.75 → 26 页
//    = 425984 字节，`fstat` 会报 425984。读端按「≥ 本值」校验，不要写成「等于」。
inline constexpr std::size_t kControlOffset = kHeaderSize;
inline constexpr std::size_t kWindowOffset =
    kControlOffset + static_cast<std::size_t>(kMaxControls) * kControlStride;
inline constexpr std::size_t kTotalSize =
    kWindowOffset + static_cast<std::size_t>(kMaxWindows) * kWindowStride;

// ── 头部字段偏移（前 48 字节与 /aurora_esp_v1 逐字段相同）────────────
//
// 【两类信号正交：内容版本 vs 写端存活】
//   · seq / frame_serial / built_at 描述「数据帧内容」：seq 只在内容真正变化时
//     +2，frame_serial 只在真正写入新内容时 +1，built_at 记录那一帧的组装时刻。
//     内容未变时三者全部保持不动——这是 ui_channel_writer_macos.cpp 的
//     content_same 快速路径（有意为之的零拷贝去重），**不是写端冻结**。
//   · heartbeat 是唯一的判活信号（写端按 kHeartbeatIntervalSec 即 50Hz 刷新）。
//     所以「heartbeat 新鲜 + built_at 陈旧 + seq 不变」= 写端活着、快照就是最新
//     内容，属于健康静止态；只有 heartbeat 超过 kStaleAfterSec 才是不健康。
//   ⚠️ 诊断工具与读端不得用 built_at / seq 是否推进来判活，只认 heartbeat。
inline constexpr std::size_t kOffMagic = 0;            // uint32
inline constexpr std::size_t kOffVersion = 4;          // uint32
inline constexpr std::size_t kOffHeaderSize = 8;       // uint32
inline constexpr std::size_t kOffCapacity = 12;        // uint32 控件槽位上限
inline constexpr std::size_t kOffStride = 16;          // uint32 控件步长
inline constexpr std::size_t kOffFlags = 20;           // uint32
inline constexpr std::size_t kOffCount = 24;           // uint32 本帧控件数
inline constexpr std::size_t kOffWriterPid = 28;       // uint32
inline constexpr std::size_t kOffSeq = 32;             // uint64 内容版本：偶=稳定 奇=正在写；内容未变不推进
inline constexpr std::size_t kOffHeartbeat = 40;       // double mach 绝对秒；**唯一判活信号**（50Hz）
// ── UI 通道自有字段 ──
inline constexpr std::size_t kOffWindowCapacity = 48;  // uint32
inline constexpr std::size_t kOffWindowCount = 52;     // uint32
inline constexpr std::size_t kOffWindowStride = 56;    // uint32
inline constexpr std::size_t kOffDroppedControls = 60; // uint32
inline constexpr std::size_t kOffFrameSerial = 64;     // uint64 每次真正写入新内容 +1；内容未变不变
inline constexpr std::size_t kOffBuiltAt = 72;         // double 本帧内容组装时刻；内容未变不刷新，禁止用于判活
inline constexpr std::size_t kOffWriterStarted = 80;   // double 写端映射建立时刻
inline constexpr std::size_t kOffControlOffset = 88;   // uint32 = 4096
inline constexpr std::size_t kOffWindowOffset = 92;    // uint32 = 397312
inline constexpr std::size_t kOffDroppedWindows = 96;  // uint32
// 第二阶段交互回传预留区（**本版本全 0，读端不得据此实现任何行为**）。
// 预留而不是"以后再加"的原因：头部尺寸固定 4096，新增字段只能进 reserved，
// 现在把边界划出来，第二阶段加回传时不必动 magic/version 的兼容结构。
inline constexpr std::size_t kOffInputAreaOffset = 100; // uint32 回传区偏移（0=未启用）
inline constexpr std::size_t kOffInputAreaBytes = 104;  // uint32 回传区字节数（0）
inline constexpr std::size_t kOffInputProtocol = 108;   // uint32 回传协议版本（0）
inline constexpr std::size_t kOffStatusText = 128;      // char[256] UTF-8 NUL 结尾

// ── 头部标志位 ────────────────────────────────────────────────────────
inline constexpr std::uint32_t kFlagInvalid = 1u << 0;           // 本帧不可用
inline constexpr std::uint32_t kFlagTruncated = 1u << 1;         // 控件被截断
inline constexpr std::uint32_t kFlagWindowsTruncated = 1u << 2;  // 窗口被截断
inline constexpr std::uint32_t kFlagLabelsTruncated = 1u << 3;   // 有标签被截断
inline constexpr std::uint32_t kFlagWriterGone = 1u << 4;        // 写端已退出
inline constexpr std::uint32_t kFlagNoFrame = 1u << 5;           // 尚未产生任何帧

// ── 控件种类（前端的「可渲染类型」契约）──────────────────────────────
// 这是**唯一的类型扩展点**：加新控件类型时只追加新枚举值 + 复用现有字段，
// 老前端读到未知 kind 直接跳过该记录（见 README 的读端伪代码）。
// 编号一经发布不得复用/重排——读端按数值判断。
enum class ControlKind : std::uint32_t {
    kText = 1,           // 纯文本：只用 label
    kTextWrapped = 2,    // 自动换行文本：只用 label
    kButton = 3,         // 按钮：label；value_int 恒 0（本阶段不交互）
    kButtonEnabled = 4,  // 按钮：label；value_int=1 启用 / 0 禁用
    kCheckbox = 5,       // 复选框：label；value_int=0/1
    kSliderFloat = 6,    // 浮点滑块：label；value_float / value_min / value_max
    kInputUInt32 = 7,    // 整数输入：label；value_int
    kInputDouble = 8,    // 浮点输入：label；value_double
    kColorEdit4 = 9,     // 颜色：label；value_color_rgba（RGBA 小端打包）
    kInputText = 10,     // 文本输入：label；value_text（只读快照）
    kTextLink = 11,      // 链接文本：label；value_text=URL
    kCheckboxSquare = 12,// 方形复选框：label；value_int=0/1（与 kCheckbox 同字段）
};

// 控件/窗口数组里的「无归属」哨兵：控件在该窗口 begin_window 之前就被调用
// （插件把控件画在窗口外）。读端遇到它可以跳过，也可以放到"未分组"区。
inline constexpr std::uint32_t kNoWindowIndex = 0xFFFFFFFFu;

// ── 控件记录标志 ──────────────────────────────────────────────────────
inline constexpr std::uint32_t kControlFlagLabelTruncated = 1u << 0;
inline constexpr std::uint32_t kControlFlagValueTextTruncated = 1u << 1;
inline constexpr std::uint32_t kControlFlagDisabled = 1u << 2;

// ── 窗口记录标志 ──────────────────────────────────────────────────────
inline constexpr std::uint32_t kWindowFlagTitleTruncated = 1u << 0;
inline constexpr std::uint32_t kWindowFlagPluginIdTruncated = 1u << 1;
// 插件把该窗口当作"已关闭"（begin_window 的出参 open==0）：内容不会被绘制，
// 读端应整窗跳过，而不是画一个空壳。
inline constexpr std::uint32_t kWindowFlagHidden = 1u << 2;

// ── 判活阈值（秒，基于 mach 绝对秒）──────────────────────────────────
// 界面通道以 50Hz 发布心跳，读端的两个超时与装备及 ESP 通道一致。
inline constexpr double kHeartbeatIntervalSec = 0.020;
inline constexpr double kStaleAfterSec = 0.75;
inline constexpr double kWriterGoneAfterSec = 1.25;

#pragma pack(push, 1)
struct Header {
    std::uint32_t magic;
    std::uint32_t version;
    std::uint32_t header_size;
    std::uint32_t control_capacity;
    std::uint32_t control_stride;
    std::uint32_t flags;
    std::uint32_t control_count;
    std::uint32_t writer_pid;
    std::uint64_t seq;
    double heartbeat;
    std::uint32_t window_capacity;
    std::uint32_t window_count;
    std::uint32_t window_stride;
    std::uint32_t dropped_controls;
    std::uint64_t frame_serial;
    double built_at;
    double writer_started;
    std::uint32_t control_offset;
    std::uint32_t window_offset;
    std::uint32_t dropped_windows;
    std::uint32_t input_area_offset;
    std::uint32_t input_area_bytes;
    std::uint32_t input_protocol;
    std::uint32_t reserved0;
    // 补齐到 128：status_text 从这里开始，读端按固定偏移取诊断串。
    std::uint32_t reserved1[3];
    char status_text[256];
    char reserved[4096 - 128 - 256];
};

// 控件记录：**不存插件身份**，靠 window_index 关联窗口记录取插件 id。
// 这样同一插件的 N 个控件不会各存一份 96B 插件名（2048×96 = 192KB 的浪费）。
struct ControlRecord {
    std::uint32_t kind;             // ControlKind
    std::uint32_t flags;
    std::uint32_t window_index;     // 指向 WindowRecord 数组下标；越界视为无效记录
    std::uint32_t label_length;     // label 的 UTF-8 字节数（不含 NUL）
    std::int32_t value_int;
    float value_float;
    float value_min;
    float value_max;
    double value_double;
    std::uint32_t value_text_length;
    std::uint32_t value_color_rgba;
    char value_text[kValueTextMaxBytes];
    char label[kLabelMaxBytes];
};

// 窗口记录：插件身份 + 窗口标题 + 该窗口控件在控件数组里的连续区间。
// control_first/control_count 让前端不必全表扫描就能按窗口分组。
struct WindowRecord {
    std::uint32_t flags;
    std::uint32_t title_length;
    std::uint32_t control_first;
    std::uint32_t control_count;
    std::uint32_t plugin_id_length;
    std::uint32_t display_name_length;
    char plugin_id[kPluginIdMaxBytes];
    char display_name[kDisplayNameMaxBytes];
    char title[kTitleMaxBytes];
};
#pragma pack(pop)

// ── 编译期契约校验 ────────────────────────────────────────────────────
// 为什么用 static_assert 而不是只写注释：注释不会在偏移被改错时报警，而这
// 里的错会直接让读端崩溃（未对齐 load）或显示错位字段。
static_assert(kOffSeq % 8 == 0, "seq 必须 8 字节对齐（Swift load UInt64）");
static_assert(kOffHeartbeat % 8 == 0, "heartbeat 必须 8 字节对齐");
static_assert(kOffFrameSerial % 8 == 0, "frame_serial 必须 8 字节对齐");
static_assert(kOffBuiltAt % 8 == 0, "built_at 必须 8 字节对齐");
static_assert(kOffWriterStarted % 8 == 0, "writer_started 必须 8 字节对齐");
static_assert(kControlOffset % 8 == 0, "控件区起点必须 8 字节对齐");
static_assert(kControlStride % 8 == 0, "控件步长必须 8 字节对齐");
static_assert(kWindowOffset % 8 == 0, "窗口区起点必须 8 字节对齐");
static_assert(kWindowStride % 8 == 0, "窗口步长必须 8 字节对齐");

static_assert(sizeof(Header) == kHeaderSize, "头部必须正好 4096 字节");
static_assert(sizeof(ControlRecord) == kControlStride, "控件记录必须正好 192 字节");
static_assert(sizeof(WindowRecord) == kWindowStride, "窗口记录必须正好 384 字节");
static_assert(kTotalSize == 421888, "总大小变更必须同步 UiIpc.swift 的 UiChannelLayout.totalSize");

// ── Header 全字段偏移钉死（P2-1：初版只钉了 5/27，19 个读端实际消费的
//    字段无防漂移保护——插入一个字段就会静默漂移，读端按旧偏移读出错位数据
//    且编译期毫无报警。现在每个字段一行，任何字段增删/重排在编译期即失败）──
static_assert(offsetof(Header, magic) == kOffMagic, "magic 偏移漂移");
static_assert(offsetof(Header, version) == kOffVersion, "version 偏移漂移");
static_assert(offsetof(Header, header_size) == kOffHeaderSize, "header_size 偏移漂移");
static_assert(offsetof(Header, control_capacity) == kOffCapacity, "control_capacity 偏移漂移");
static_assert(offsetof(Header, control_stride) == kOffStride, "control_stride 偏移漂移");
static_assert(offsetof(Header, flags) == kOffFlags, "flags 偏移漂移");
static_assert(offsetof(Header, control_count) == kOffCount, "control_count 偏移漂移");
static_assert(offsetof(Header, writer_pid) == kOffWriterPid, "writer_pid 偏移漂移");
static_assert(offsetof(Header, seq) == kOffSeq, "seq 偏移漂移");
static_assert(offsetof(Header, heartbeat) == kOffHeartbeat, "heartbeat 偏移漂移");
static_assert(offsetof(Header, window_capacity) == kOffWindowCapacity, "window_capacity 偏移漂移");
static_assert(offsetof(Header, window_count) == kOffWindowCount, "window_count 偏移漂移");
static_assert(offsetof(Header, window_stride) == kOffWindowStride, "window_stride 偏移漂移");
static_assert(offsetof(Header, dropped_controls) == kOffDroppedControls, "dropped_controls 偏移漂移");
static_assert(offsetof(Header, frame_serial) == kOffFrameSerial, "frame_serial 偏移漂移");
static_assert(offsetof(Header, built_at) == kOffBuiltAt, "built_at 偏移漂移");
static_assert(offsetof(Header, writer_started) == kOffWriterStarted, "writer_started 偏移漂移");
static_assert(offsetof(Header, control_offset) == kOffControlOffset, "control_offset 偏移漂移");
static_assert(offsetof(Header, window_offset) == kOffWindowOffset, "window_offset 偏移漂移");
static_assert(offsetof(Header, dropped_windows) == kOffDroppedWindows, "dropped_windows 偏移漂移");
static_assert(offsetof(Header, input_area_offset) == kOffInputAreaOffset, "input_area_offset 偏移漂移");
static_assert(offsetof(Header, input_area_bytes) == kOffInputAreaBytes, "input_area_bytes 偏移漂移");
static_assert(offsetof(Header, input_protocol) == kOffInputProtocol, "input_protocol 偏移漂移");
static_assert(offsetof(Header, status_text) == kOffStatusText, "status_text 偏移漂移");
static_assert(offsetof(ControlRecord, kind) == 0, "控件 kind 偏移漂移");
static_assert(offsetof(ControlRecord, flags) == 4, "控件 flags 偏移漂移");
static_assert(offsetof(ControlRecord, window_index) == 8, "控件 window_index 偏移漂移");
static_assert(offsetof(ControlRecord, label_length) == 12, "控件 label_length 偏移漂移");
static_assert(offsetof(ControlRecord, value_int) == 16, "控件 value_int 偏移漂移");
static_assert(offsetof(ControlRecord, value_float) == 20, "控件 value_float 偏移漂移");
static_assert(offsetof(ControlRecord, value_min) == 24, "控件 value_min 偏移漂移");
static_assert(offsetof(ControlRecord, value_max) == 28, "控件 value_max 偏移漂移");
static_assert(offsetof(ControlRecord, value_double) == 32, "控件 value_double 偏移漂移");
static_assert(offsetof(ControlRecord, value_text_length) == 40, "控件 value_text_length 偏移漂移");
static_assert(offsetof(ControlRecord, value_color_rgba) == 44, "控件 value_color_rgba 偏移漂移");
static_assert(offsetof(ControlRecord, value_text) == 48, "控件 value_text 偏移漂移");
static_assert(offsetof(ControlRecord, label) == 96, "控件 label 偏移漂移");
static_assert(offsetof(ControlRecord, label) == kControlStride - kLabelMaxBytes,
              "控件标签必须位于记录尾部");

static_assert(offsetof(WindowRecord, flags) == 0, "窗口 flags 偏移漂移");
static_assert(offsetof(WindowRecord, title_length) == 4, "窗口 title_length 偏移漂移");
static_assert(offsetof(WindowRecord, control_first) == 8, "窗口 control_first 偏移漂移");
static_assert(offsetof(WindowRecord, control_count) == 12, "窗口 control_count 偏移漂移");
static_assert(offsetof(WindowRecord, plugin_id_length) == 16, "窗口 plugin_id_length 偏移漂移");
static_assert(offsetof(WindowRecord, display_name_length) == 20, "窗口 display_name_length 偏移漂移");
static_assert(offsetof(WindowRecord, plugin_id) == 24, "窗口 plugin_id 偏移漂移");
static_assert(offsetof(WindowRecord, display_name) == 120, "窗口 display_name 偏移漂移");
static_assert(offsetof(WindowRecord, title) == 216, "窗口 title 偏移漂移");
static_assert(offsetof(WindowRecord, title) == 24 + kPluginIdMaxBytes + kDisplayNameMaxBytes,
              "窗口标题偏移漂移");
static_assert(kControlOffset + kMaxControls * kControlStride == kWindowOffset,
              "控件区必须紧邻窗口区");
static_assert(kWindowOffset + kMaxWindows * kWindowStride == kTotalSize,
              "窗口区必须正好填满映射区");

}  // namespace anomaly::ui_channel
