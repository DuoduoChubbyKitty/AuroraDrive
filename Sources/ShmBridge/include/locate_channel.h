#pragma once

// ============================================================================
//  locate_channel.h — 定位通道 /aurora_locate_v1 写端契约（纯 C）
//
//  【本文件是什么】`DriveState` 的真实定位快照（13056 大地图像素 + 模式 +
//    降级标志）跨进程暴露给 NextUI 的共享内存协议。C 侧是**唯一事实源**，
//    Swift 读端 `Sources/NextUI/LocateChannel.swift` 逐字段镜像。
//
//  【为什么单独开一条通道】
//    定位是「单点 + 高频心跳」的数据（15Hz），与 `/aurora_esp_v1`（实体列表）、
//    `/aurora_equip_v1`（库存记录）形状都不同。单点数据用「定长头 + 1 条定长
//    记录」最省：无 arena、无变长序列化、读端跳过撕裂帧即可。
//
//  【坐标系（最容易错的地方）】
//    记录里的 x/y 是 **13056 大地图像素**，不是 UE5 世界坐标（厘米）。
//    证据：`AuroraDriveApp.swift:5705` 原文「locatorX/Y 是 UE5 厘米，
//    networkLocateX/Y 是大地图像素」；`:5459` 同义；`:1753` 坐标自洽检查
//    `mx >= 0 && mx < 13056`。读端直接按 x/13056 → 底图 UV 投影，零转换。
//
//  【对齐要求（硬性）】
//    Swift 读端用 `load(fromByteOffset:as:)` 读字段，未对齐访问是**运行时崩溃**
//    （不是编译错误）。故所有 8 字节字段必须落在 8 字节边界；下面的
//    `_Static_assert` 把这套约束钉死，改偏移时编译期就失败。
//    （与 `esp_channel.h` 同一套纪律，见其 :20-25 的说明。）
//
//  【时钟（P0 红线）】
//    heartbeat 用 **mach 绝对秒**（`mach_absolute_time` / `CLOCK_UPTIME_RAW`
//    或 Swift `ProcessInfo.systemUptime`）。**绝不用 `CLOCK_MONOTONIC`** ——
//    它计入休眠且与 mach 有约 1.877s 偏差，会让读端算出的 age 恒为负、
//    判活永久失效（`Sources/NextUI/AnomalyShm.swift:10-11` 记录的 P0 事故）。
// ============================================================================

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// ── 通道常量（必须与 Swift 侧 LocateChannelLayout 一致）──────────────────
#define AURORA_LOCATE_NAME        "/aurora_locate_v1"
#define AURORA_LOCATE_VERSION     1u
// 'ALOC' 大端序
#define AURORA_LOCATE_MAGIC       0x414C4F43u
#define AURORA_LOCATE_HEADER_SIZE 4096u
#define AURORA_LOCATE_CAPACITY    1u
#define AURORA_LOCATE_STRIDE      128u

// 总大小 = 4096 + 1×128 = 4224。
// ⚠️ macOS 的 shm 对象按 16KiB 页向上取整，`fstat` 会报 16384 —— 读端按
//    ">= 本值" 校验，不要写成 "=="（`esp_channel.h:44-45` 已踩过这个坑）。
#define AURORA_LOCATE_TOTAL_SIZE \
    (AURORA_LOCATE_HEADER_SIZE + AURORA_LOCATE_CAPACITY * AURORA_LOCATE_STRIDE)

// ── 头部字段偏移（顺序与 Swift 完全一致）────────────────────────────────
#define LOC_OFF_MAGIC       0     // uint32
#define LOC_OFF_VERSION     4     // uint32
#define LOC_OFF_HEADER_SIZE 8     // uint32
#define LOC_OFF_CAPACITY    12    // uint32
#define LOC_OFF_STRIDE      16    // uint32
#define LOC_OFF_FLAGS       20    // uint32
#define LOC_OFF_COUNT       24    // uint32
#define LOC_OFF_WRITER_PID  28    // uint32
#define LOC_OFF_ERROR_CODE  32    // uint32
#define LOC_OFF_SEQ         40    // uint64  ★8 字节对齐
#define LOC_OFF_HEARTBEAT   48    // double  ★8 字节对齐
#define LOC_OFF_RECORD_SEQ  56    // uint64  ★8 字节对齐

// ── 单条记录字段偏移（记录区起点 4096，记录长 128B）─────────────────────
#define LOC_RECORD_OFFSET   4096
#define LOC_REC_OFF_X       0     // double  ★13056 大地图像素
#define LOC_REC_OFF_Y       8     // double  ★
#define LOC_REC_OFF_SCORE   16    // double  0…1
#define LOC_REC_OFF_HEADING 24    // double  单位未确证（度/弧度），原样透传
#define LOC_REC_OFF_PITCH   32    // double  原样透传，无来源时 0
#define LOC_REC_OFF_MODE    40    // uint32  locate_mode_t
#define LOC_REC_OFF_FIXFLAGS 44   // uint32  位域
#define LOC_REC_OFF_FIXTIME 48    // double  mach 绝对秒

// ── 头部 flags 位域 ─────────────────────────────────────────────────────
// 视觉降级接管中（NetworkFailoverMonitor engage 之后）
#define LOC_FLAG_FALLBACK_ACTIVE (1u << 0)

// ── 记录 fix_flags 位域 ─────────────────────────────────────────────────
#define LOC_FIX_HAS_FIX     (1u << 0)   // 本记录含有效定位；否则 x/y 为最后已知或 0
#define LOC_FIX_COORD_STALE (1u << 1)   // 坐标年龄超窗（读端降权显示，不闪断）

// ── 定位模式（映射自 DriveState.networkLocateMode 的 6 个实测字符串值）──
// 证据：AuroraDriveApp.swift:5288-5299 逐字实测
// ⚠️ 不用 `enum : uint32_t`（C++/C23 语法，SwiftPM 的 .c 按 gnu17 编译会报错）。
//    用 uint32_t typedef + 宏，ABI 等价（定宽 4 字节）且纯 C 可编译。
typedef uint32_t locate_mode_t;

#define LOC_MODE_NONE         0u  // 初值/未知
#define LOC_MODE_NETWORK      1u  // ← "network"          网络定位已锁定
#define LOC_MODE_STALE        2u  // ← "stale"            数据稍旧（保留最后位置）
#define LOC_MODE_VISUAL       3u  // ← "visual"           视觉定位（含降级接管后）
#define LOC_MODE_NOT_READY    4u  // ← "not_ready"        抓包未就绪
#define LOC_MODE_GAME_OFFLINE 5u  // ← "game_not_running" 游戏未运行
#define LOC_MODE_NO_DATA      6u  // ← "no_data"          已抓包但尚无定位

// ── 写端快照（Swift 侧填好，C 侧原样写入）───────────────────────────────
typedef struct aurora_locate_record {
    double   x;          // 13056 大地图像素
    double   y;
    double   score;      // 0…1（stale 时后端已减半到 0.5）
    double   heading;    // 单位未确证，原样
    double   pitch;      // 原样，无来源时 0
    uint32_t mode;       // locate_mode_t
    uint32_t fix_flags;  // LOC_FIX_*
    double   fix_time;   // 本定位产生时刻（mach 绝对秒）
} aurora_locate_record;

// ── 编译期契约校验（照抄 esp_channel.h:120 的理由：偏移错会让读端崩溃）──
_Static_assert(LOC_OFF_SEQ % 8 == 0, "seq 必须 8 字节对齐（Swift load UInt64）");
_Static_assert(LOC_OFF_HEARTBEAT % 8 == 0, "heartbeat 必须 8 字节对齐（Swift load Double）");
_Static_assert(LOC_OFF_RECORD_SEQ % 8 == 0, "record_seq 必须 8 字节对齐");
_Static_assert(LOC_REC_OFF_X % 8 == 0 && LOC_REC_OFF_Y % 8 == 0, "坐标必须 8 字节对齐");
_Static_assert(LOC_REC_OFF_SCORE % 8 == 0 && LOC_REC_OFF_HEADING % 8 == 0, "score/heading 必须 8 字节对齐");
_Static_assert(LOC_REC_OFF_FIXTIME % 8 == 0, "fix_time 必须 8 字节对齐");
_Static_assert(sizeof(aurora_locate_record) == 56, "记录结构必须 56B（56 起是保留区）");
_Static_assert(AURORA_LOCATE_TOTAL_SIZE == 4224, "总大小钉死 4224");
_Static_assert((LOC_RECORD_OFFSET % 8) == 0, "记录区起点必须 8 字节对齐");
_Static_assert(LOC_OFF_MAGIC + 4 <= AURORA_LOCATE_HEADER_SIZE, "头部字段不得越过 header_size");

// ============================================================================
//  写端 API（供 Swift `AuroraDriveApp.swift` 的 tick 调用）
//
//  【为什么只有这四个函数】写端唯一职责是"把 DriveState 的定位快照写进 shm"。
//    生命周期：create → write×N → close。open 用于**已存在**通道的重新附着
//    （写端重启但通道仍在）。所有函数失败返回负数/-1 并设置 errno，调用方
//    据此降级（绝不假装成功）。
// ============================================================================

/// 创建（或重建）定位通道并初始化头部。返回 fd；失败返回 -1 并设置 errno。
/// 已存在时先 `shm_unlink` 再创建，保证头部是干净的（避免读到上一进程的陈旧快照）。
int aurora_locate_create(void);

/// 打开**已存在**的定位通道（不创建、不截断）。返回 fd；失败返回 -1。
/// 用于写端重启后附着到已有通道，保留读端已映射的同一对象。
int aurora_locate_open(void);

/// 写入一帧快照：奇偶 seq 两段提交 + 头部心跳。
/// - Parameters:
///   - fd: `aurora_locate_create/open` 返回的句柄
///   - rec: 快照（x/y 为 13056 地图像素）
///   - flags: LOC_FLAG_* 位域
///   - heartbeat_seconds: mach 绝对秒（绝不用 CLOCK_MONOTONIC）
///   - source_seq: 产生本定位的上游包序号（0 表示无）
/// - Returns: 0 成功；-1 失败并设置 errno。
int aurora_locate_write(int fd, const aurora_locate_record* rec,
                        uint32_t flags, double heartbeat_seconds,
                        uint64_t source_seq);

/// 关闭句柄（不 unlink —— 通道由 create 负责生命周期，close 只释放 fd）。
void aurora_locate_close(int fd);

#ifdef __cplusplus
}
#endif
