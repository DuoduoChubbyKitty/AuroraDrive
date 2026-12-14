// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later

// ============================================================================
//  EquipIpc.swift — 装备库存（Anomaly EquipmentManager → UI）跨进程通道
//
//  【契约的唯一权威】
//  C 结构体定义、逐字段 offsetof 静态断言、写端伪代码全部在
//  `Anomaly/.local/equip-shm-interface.md`（v1 设计稿）。本文件是**读端镜像**：
//  偏移、容量、状态码与那份头文件逐字对齐。任何字段/偏移/容量变更都必须把
//  协议版本 +1，并同步那份文档与 C++ 写端 —— 否则表现为「装备名字变成 uid、
//  等级变成品质」这种最难查的静默错位。
//
//  【为什么又开一条通道，不塞进 /aurora_esp_v1】
//  · 写端是同一个游戏进程，但 ESP 是 30Hz 的实时框数据，装备库存是低频
//    （≤1Hz）的全量快照，两者的生命周期与版本语义完全不同。混在一起会让
//    「改库存字段」被迫升 ESP 的版本号，进而牵连浮层。
//  · 装备记录是 512B × 4096 的定长表，ESP 是 64B × 256 —— 布局与截断规则不同。
//  故独立 shm + 独立魔数 + 独立版本号，与 ESP / 帧通道三边互不牵连。
//
//  【与 ESP 通道共用前 48 字节】
//  magic..heartbeat 的偏移与 /aurora_esp_v1 **逐字段相同**，读端可以复用同一套
//  「校验魔数 → 校验版本 → 读 seq → 读负载 → 复读 seq」的骨架。48 字节之后各自
//  扩展，互不兼容，所以魔数不同（AEQP ≠ AESP）。
//
//  【为什么 Swift 侧用「偏移常量表」而不是映射 C struct】
//  与 `EspIpc.swift` 同款做法，理由有两条：
//   ① Swift 的结构体内存布局对非 frozen 类型不作保证，跨进程 ABI 不能赌它；
//   ② 逐字段 `load(fromByteOffset:as:)` 的硬要求是**对齐**：UInt64/Double 必须
//      落在 8 字节边界，违反是运行时 `Fatal error: load from misaligned raw
//      pointer`，不是编译错误。常量表 + `selfCheck()` 把这层契约钉死在源码里。
//
//  【不可信输入】
//  `count` / `stride` / `off` / `len` / `heartbeat` 全部来自另一个进程。写端崩坏
//  不能把读端带崩：所有数值都要校验，越界一律降级成空串/丢弃该帧，绝不做
//  未验证的越界读。
// ============================================================================

import Foundation
import enum AuroraNextUI.NXChannelTiming
// POSIX shm_open 的固定参数 C 桥。**不要**改用 `@_silgen_name`：shm_open 的
// 第三个参数是可变参数，Swift 侧 mode_t 位宽与 C varargs 提升规则不符，
// 会把创建出的对象权限写成 0o0 → 连创建者自己都 EACCES。完整事故记录见
// `Sources/ShmBridge/include/shm_bridge.h` 的头注释。
import ShmBridge

// ============================================================================
// MARK: - 通道布局（C++ 写端镜像）
// ============================================================================

/// 装备通道的定长布局。所有数值与 `equip-shm-interface.md` §3/§4/§5 一致。
///
/// 为什么记录是定长 512B（而不是变长序列化）：UI 列表要按索引随机访问第 N 条
/// （排序/分页），定长后读端是 `headerSize + i * stride`，一次乘法；变长记录
/// 必须从头线性扫描，且要处理「扫到一半长度字段坏了」的越界风险。
enum EquipChannelLayout {

    /// 生产通道名。与 `/aurora_esp_v1` 同前缀，`ls /var/tmp` 一眼能认出。
    static let name = "/aurora_equip_v1"

    /// 自检专用通道名。
    ///
    /// 自检流程是「自建通道 → 读 → 销毁」，而销毁要 `shm_unlink`。用生产名跑
    /// 自检会把正在运行的真实写端通道删掉（ESP 通道 2026-11-27 实测踩过：
    /// 表现为「浮层突然收不到数据，重启写端才恢复」）。从第一天就分开。
    static let selfTestName = "/aurora_equip_selftest_v1"

    /// 协议版本。字段/偏移/容量任一变更必须 +1，并同步写端与设计稿。
    static let version: UInt32 = 1

    /// 魔数 `"AEQP"`（大端拼写）。小端机器内存字节序是 50 51 45 41，
    /// 但 `UInt32` 读出来仍是 `0x41455150`，两边一致；大端机器会读成
    /// `0x50514541`，正好当字节序哨兵判不匹配。
    static let magic: UInt32 = 0x4145_5150

    /// 头部固定 4096 字节（一个页内）。记录区从页边界开始，mmap 后天然 8 字节对齐。
    static let headerSize = 4096

    /// 槽位数上限。
    static let capacity = 4096

    /// 单条记录字节数（定长，8 的倍数）。
    static let recordStride = 512

    /// 属性槽字节数。
    static let attrSlotSize = 24

    static let maxMainStats = 2
    static let maxSubStats = 8

    /// 记录内字符串区的起始偏移。文本字段的 off 一律**相对记录起点**，
    /// 合法范围 `[336, 512)`；读端必须校验，否则坏 off 会把属性区当字符串读。
    static let arenaOffset = 336
    static let arenaBytes = 176

    /// 三类字符串的**写端**上限（读端只校验区间，不据此截断）。
    static let nameMaxBytes = 96
    static let suitMaxBytes = 48
    static let shapeMaxBytes = 16

    /// 判活阈值（秒，基于头部 heartbeat 的 mach 绝对秒）。
    static let staleAfterSeconds = NXChannelTiming.staleAfter
    static let writerGoneAfterSeconds = NXChannelTiming.goneAfter

    // ── 头部字段偏移（前 48 字节与 ESP 通道逐字段相同）──
    //
    // ⚠️ 对齐规则：UInt64 / Double 必须 8 字节对齐，UInt32 4 字节，UInt16 2 字节。
    //    改动任何偏移后 `selfCheck()` 会逐字段断言，避免运行时崩溃。
    static let offMagic = 0            // UInt32
    static let offVersion = 4          // UInt32
    static let offHeaderSize = 8       // UInt32
    static let offCapacity = 12        // UInt32
    static let offStride = 16          // UInt32
    static let offFlags = 20           // UInt32
    static let offCount = 24           // UInt32
    static let offWriterPID = 28       // UInt32
    static let offSeq = 32             // UInt64 偶=稳定 奇=正在写
    static let offHeartbeat = 40       // Double mach 绝对秒
    // ── 装备通道自有字段（ESP 在 48 放的是 UInt32 collision）──
    static let offGeneration = 48      // UInt64 数据源代次（换角色/重进游戏会变）
    static let offPayloadBytes = 56    // UInt32 必须 == count * stride
    static let offErrorCode = 60       // UInt32 见 EquipStatus
    static let offSourceSeq = 64       // UInt64 游戏侧 inventory-notify 序号（仅诊断）
    static let offBuiltAt = 72         // Double 本快照构建完成时刻
    static let offDroppedItems = 80    // UInt32 因容量/错误未写入的条数
    static let offAttrErrors = 84      // UInt32 属性计算失败的条数
    static let offWriterStarted = 88   // Double 写端建链时刻
    static let offReserved0 = 96       // UInt64 必须为 0
    static let offReserved1 = 104      // UInt64
    static let offReserved2 = 112      // UInt64
    static let offReserved3 = 120      // UInt64
    static let offStatusText = 128     // char[256] UTF-8，NUL 结尾
    static let statusTextBytes = 256
    static let offReservedTail = 384   // UInt8[3712] 必须为 0

    /// 记录区起点（= headerSize，页边界）。
    static let recordsOffset = headerSize

    // ── 单条记录内的字段偏移（相对记录起点）──
    static let offRecUidSlot = 0        // UInt32
    static let offRecUidSerial = 4      // UInt32
    static let offRecItemKey = 8        // UInt64
    static let offRecOwnerSlot = 16     // UInt32；0 = 未穿戴
    static let offRecOwnerSerial = 20   // UInt32
    static let offRecNameOff = 24       // UInt16
    static let offRecNameLen = 26       // UInt16
    static let offRecSuitOff = 28       // UInt16
    static let offRecSuitLen = 30       // UInt16
    static let offRecShapeOff = 32      // UInt16
    static let offRecShapeLen = 34      // UInt16
    static let offRecItemType = 36      // UInt8
    static let offRecKind = 37          // UInt8
    static let offRecQuality = 38       // UInt8
    static let offRecBoardRow = 40      // UInt8 1..5；0 = 未放置
    static let offRecBoardColumn = 41   // UInt8 1..5；0 = 未放置
    static let offRecBoardSlot = 42     // UInt16 0..24 或 0xFFFF
    static let offRecMaskAnchorRow = 44    // UInt8
    static let offRecMaskAnchorColumn = 45 // UInt8
    static let offRecShapeMask = 48     // UInt32 25 位有效
    static let offRecLevel = 52         // Int32
    static let offRecMaxLevel = 56      // Int32
    static let offRecBreakthrough = 60  // Int32
    static let offRecExperience = 64    // Int32
    static let offRecGridCount = 68     // Int32
    static let offRecAmount = 72        // UInt32
    static let offRecArenaUsed = 76     // UInt32
    static let offRecMainStatCount = 80 // UInt8
    static let offRecSubStatCount = 81  // UInt8
    static let offRecRecordFlags = 82   // UInt8
    static let offRecReserved2 = 83     // UInt8
    static let offRecReserved3 = 84     // UInt32
    static let offRecReserved4 = 88     // UInt64
    static let offRecMainStats = 96     // aeq_attr_stat[2]
    static let offRecSubStats = 144     // aeq_attr_stat[8]

    // ── 属性槽内的字段偏移（相对槽起点）──
    static let offAttrID = 0            // UInt64
    static let offAttrValue = 8         // Float
    static let offAttrMaxValue = 12     // Float
    static let offAttrGoldValue = 16    // Float
    static let offAttrPercent = 20      // UInt8
    static let offAttrSource = 21       // UInt8
    static let offAttrFlags = 22        // UInt8（v1 必须为 0）
    static let offAttrReserved = 23     // UInt8

    /// 整块映射大小：写端 ftruncate 的精确值 = 2,101,248。
    ///
    /// ⚠️ 读端只能校验 `fstat 尺寸 >= totalSize`，不能要求相等：macOS 的 POSIX
    /// 共享内存对象按 16KB 页向上取整，2,101,248 会报成 2,113,536。要求相等会让
    /// 读端永远连不上（ESP 通道 2026-11-27 实测踩过）。
    static var totalSize: Int { headerSize + capacity * recordStride }

    /// 布局自检：返回 nil 表示通过，否则是人类可读的失配描述。
    ///
    /// 偏移是手写常量、写端是 C 镜像实现，编译器不会替我们比对两边。任何一侧
    /// 改了字段顺序都不会编译失败 —— 只会读出错位数据。这个自检让「布局漂移」
    /// 在自检里立刻失败，而不是上线后靠眼睛发现。
    static func selfCheck() -> String? {
        if headerSize != 4096 || recordStride != 512 || attrSlotSize != 24 || capacity != 4096 {
            return "常量与 v1 协议不符：header=\(headerSize) stride=\(recordStride) "
                + "attr=\(attrSlotSize) capacity=\(capacity)"
        }
        if totalSize != 2_101_248 {
            return "总大小 \(totalSize) ≠ 2,101,248（变更时必须同步设计稿与写端）"
        }
        if offRecMainStats + attrSlotSize * maxMainStats != offRecSubStats {
            return "主属性区未紧邻副属性区"
        }
        if offRecSubStats + attrSlotSize * maxSubStats != arenaOffset {
            return "属性区未紧邻 arena"
        }
        if arenaOffset + arenaBytes != recordStride {
            return "arena 未正好填满记录尾"
        }
        if nameMaxBytes + suitMaxBytes + shapeMaxBytes > arenaBytes {
            return "三类字符串上限之和超过 arena"
        }

        // 头部逐字段（名称, 偏移, 字节数, 对齐）
        let headerFields: [(name: String, offset: Int, size: Int, align: Int)] = [
            ("magic", offMagic, 4, 4), ("version", offVersion, 4, 4),
            ("headerSize", offHeaderSize, 4, 4), ("capacity", offCapacity, 4, 4),
            ("stride", offStride, 4, 4), ("flags", offFlags, 4, 4),
            ("count", offCount, 4, 4), ("writerPID", offWriterPID, 4, 4),
            ("seq", offSeq, 8, 8), ("heartbeat", offHeartbeat, 8, 8),
            ("generation", offGeneration, 8, 8), ("payloadBytes", offPayloadBytes, 4, 4),
            ("errorCode", offErrorCode, 4, 4), ("sourceSeq", offSourceSeq, 8, 8),
            ("builtAt", offBuiltAt, 8, 8), ("droppedItems", offDroppedItems, 4, 4),
            ("attrErrors", offAttrErrors, 4, 4), ("writerStarted", offWriterStarted, 8, 8),
            ("reserved0", offReserved0, 8, 8), ("reserved1", offReserved1, 8, 8),
            ("reserved2", offReserved2, 8, 8), ("reserved3", offReserved3, 8, 8),
            ("statusText", offStatusText, statusTextBytes, 1),
            ("reservedTail", offReservedTail, headerSize - offReservedTail, 1),
        ]
        if let mismatch = check(fields: headerFields, limit: headerSize, kind: "头部") {
            return mismatch
        }
        if offStatusText + statusTextBytes != offReservedTail {
            return "status_text 结束位置 \(offStatusText + statusTextBytes) ≠ reservedTail 起点 \(offReservedTail)"
        }

        // 记录逐字段
        let recordFields: [(name: String, offset: Int, size: Int, align: Int)] = [
            ("uidSlot", offRecUidSlot, 4, 4), ("uidSerial", offRecUidSerial, 4, 4),
            ("itemKey", offRecItemKey, 8, 8),
            ("ownerSlot", offRecOwnerSlot, 4, 4), ("ownerSerial", offRecOwnerSerial, 4, 4),
            ("nameOff", offRecNameOff, 2, 2), ("nameLen", offRecNameLen, 2, 2),
            ("suitOff", offRecSuitOff, 2, 2), ("suitLen", offRecSuitLen, 2, 2),
            ("shapeOff", offRecShapeOff, 2, 2), ("shapeLen", offRecShapeLen, 2, 2),
            ("itemType", offRecItemType, 1, 1), ("kind", offRecKind, 1, 1),
            ("quality", offRecQuality, 1, 1),
            ("boardRow", offRecBoardRow, 1, 1), ("boardColumn", offRecBoardColumn, 1, 1),
            ("boardSlot", offRecBoardSlot, 2, 2),
            ("maskAnchorRow", offRecMaskAnchorRow, 1, 1),
            ("maskAnchorColumn", offRecMaskAnchorColumn, 1, 1),
            ("shapeMask", offRecShapeMask, 4, 4),
            ("level", offRecLevel, 4, 4), ("maxLevel", offRecMaxLevel, 4, 4),
            ("breakthrough", offRecBreakthrough, 4, 4), ("experience", offRecExperience, 4, 4),
            ("gridCount", offRecGridCount, 4, 4),
            ("amount", offRecAmount, 4, 4), ("arenaUsed", offRecArenaUsed, 4, 4),
            ("mainStatCount", offRecMainStatCount, 1, 1),
            ("subStatCount", offRecSubStatCount, 1, 1),
            ("recordFlags", offRecRecordFlags, 1, 1), ("reserved2", offRecReserved2, 1, 1),
            ("reserved3", offRecReserved3, 4, 4), ("reserved4", offRecReserved4, 8, 8),
            ("mainStats", offRecMainStats, attrSlotSize * maxMainStats, 8),
            ("subStats", offRecSubStats, attrSlotSize * maxSubStats, 8),
            ("arena", arenaOffset, arenaBytes, 1),
        ]
        if let mismatch = check(fields: recordFields, limit: recordStride, kind: "记录") {
            return mismatch
        }

        // 属性槽逐字段
        let attrFields: [(name: String, offset: Int, size: Int, align: Int)] = [
            ("attrID", offAttrID, 8, 8), ("value", offAttrValue, 4, 4),
            ("maxValue", offAttrMaxValue, 4, 4), ("goldValue", offAttrGoldValue, 4, 4),
            ("percent", offAttrPercent, 1, 1), ("source", offAttrSource, 1, 1),
            ("flags", offAttrFlags, 1, 1), ("reserved", offAttrReserved, 1, 1),
        ]
        if let mismatch = check(fields: attrFields, limit: attrSlotSize, kind: "属性槽") {
            return mismatch
        }
        return nil
    }

    /// 逐字段校验「对齐 + 不越界 + 不重叠」。
    private static func check(fields: [(name: String, offset: Int, size: Int, align: Int)],
                              limit: Int, kind: String) -> String? {
        for f in fields {
            if f.offset % f.align != 0 {
                return "\(kind)字段 \(f.name) 偏移 \(f.offset) 未按 \(f.align) 字节对齐"
            }
            if f.offset < 0 || f.offset + f.size > limit {
                return "\(kind)字段 \(f.name) 越界（offset=\(f.offset) size=\(f.size) limit=\(limit)）"
            }
        }
        let sorted = fields.sorted { $0.offset < $1.offset }
        for i in 1..<sorted.count {
            let prev = sorted[i - 1]
            if sorted[i].offset < prev.offset + prev.size {
                return "\(kind)字段 \(sorted[i].name)(\(sorted[i].offset)) 与 "
                    + "\(prev.name)(\(prev.offset)+\(prev.size)) 重叠"
            }
        }
        return nil
    }

    /// **生产环境**的布局守卫结论：`static let` 由 `swift_once` 保证全进程只求值一次。
    ///
    /// 【为什么必须有它 —— 这是自检之外的第二个调用点】
    /// `selfCheck()` 原本只有 `--equip-selftest` 在调，而自检是一个不常跑的入口；
    /// 等于把「字段偏移契约」只钉在了开发机上。布局漂移一旦发出，表现是**读到错位
    /// 的值**（装备名变成 uid、等级变成品质）而不是崩溃，是最难查的一类静默错误。
    /// 这里把守卫接进真实的建链路径：任何进程第一次创建 `EquipChannelReader` 就
    /// 校验一次，不通过则**拒绝映射**（fail-closed），绝不拿错布局去读生产数据。
    static let guardResult: String? = selfCheck()

    /// 校验布局并返回 nil 表示通过；不通过时返回人类可读原因（供 UI/日志直接展示）。
    ///
    /// 本文件内部的唯一调用点是 `EquipChannelReader.attachIfNeeded`，只在**首次**
    /// attach 时读取 `guardResult`（常量开销）。自检入口也调这个函数而非 `selfCheck()`，
    /// 保证「自检通过」与「生产放行」用的是同一套判据。
    static func productionGuard() -> String? { guardResult }
}

// ============================================================================
// MARK: - 协议枚举（C 侧宏 / aeq_status 的镜像）
// ============================================================================

/// 头部 flags（写端置位，读端只读）。
enum EquipChannelFlags {
    /// 本快照不可信（读到一半失败 / 换角色中）。读端应显示「数据不可用」但不清空。
    static let invalid: UInt32 = 1 << 0
    /// 反射与库存已就绪，count 才有意义。
    static let ready: UInt32 = 1 << 1
    /// 有条目被丢弃或字段被截断。
    static let truncated: UInt32 = 1 << 2
    /// 有属性计算失败（见 attr_errors）。
    static let statsPartial: UInt32 = 1 << 3
    /// 已确认库存为空（**≠ 未就绪**）。
    static let empty: UInt32 = 1 << 4
}

/// 单条记录的 record_flags 位定义。
enum EquipRecordFlags {
    /// 已放到角色格上，row/column 有效
    static let placed: UInt8 = 0x01
    /// 已锁定（不会被批量分解）
    static let locked: UInt8 = 0x02
    /// 已标记弃置
    static let discarded: UInt8 = 0x04
    /// 有 owner，且已在角色装备槽里
    static let equipped: UInt8 = 0x08
    /// 名称/套装/形状串被截断
    static let nameTruncated: UInt8 = 0x10
    /// 副属性超过 8 条被截断
    static let statsTruncated: UInt8 = 0x20
    /// 属性值没算全（曲线缺失）
    static let statsIncomplete: UInt8 = 0x40
}

/// 读端 API 返回码，与写端 `aeq_status` 逐值对应。
///
/// 【语义约定（照设计稿 §7）】
/// · `notReady` 与 `empty` 必须分开：前者「还不知道」，后者「知道了，确实没有」。
/// · `stale` 与 `writerGone` 必须分开：前者「旧了但还能看」，后者「数据源没了」。
/// · `truncated` 是**成功**的一种（快照可用），只在角标提示。
/// · `torn` 是瞬时状态，读端应静默重试，不弹错误。
enum EquipStatus: UInt32, Sendable {
    case ok = 0
    case notReady = 1
    case empty = 2
    case truncated = 3
    case versionMismatch = 4
    case stale = 5
    case writerGone = 6
    case magicMismatch = 7
    case sizeMismatch = 8
    case strideMismatch = 9
    case torn = 10
    case io = 11
    case invalidArgument = 12

    /// 稳定短名（日志/诊断用，不做本地化文案）。
    var shortName: String {
        switch self {
        case .ok: return "OK"
        case .notReady: return "NOT_READY"
        case .empty: return "EMPTY"
        case .truncated: return "TRUNCATED"
        case .versionMismatch: return "VERSION_MISMATCH"
        case .stale: return "STALE"
        case .writerGone: return "WRITER_GONE"
        case .magicMismatch: return "MAGIC_MISMATCH"
        case .sizeMismatch: return "SIZE_MISMATCH"
        case .strideMismatch: return "STRIDE_MISMATCH"
        case .torn: return "TORN"
        case .io: return "IO"
        case .invalidArgument: return "INVALID_ARGUMENT"
        }
    }
}

/// 物品大类。通道 v1 只收装备，这个字段是为读端做防御性校验而留的。
enum EquipItemType: UInt8, Sendable {
    case unknown = 0
    case equipment = 1
}

/// 装备种类：核心（占 1 格、带套装）与模块（占 N 格、带形状）。
enum EquipKind: UInt8, Sendable {
    case unknown = 0
    case core = 1
    case module = 2
}

/// 品质。**直接沿用游戏 `staticItemQuality` 的枚举下标，不要重排** ——
/// 重排会让白装显示成金装。0xFF = 写端没取到定义。
enum EquipQuality: UInt8, Sendable {
    case white = 0
    case green = 1
    case blue = 2
    case purple = 3
    case gold = 4
    case red = 5
    case gameUnknown = 6
    case notAvailable = 0xFF
}

/// 属性来源：主属性 / 副属性。v1 只定义这两个值。
enum EquipAttrSource: UInt8, Sendable {
    case main = 0
    case sub = 1
    /// 读端容错用：写端出现未定义值时归到这里（不猜成 main，免得把词条当主属性）。
    case unknown = 0xFF
}

// ============================================================================
// MARK: - 数据类型（Swift 侧视图）
// ============================================================================

/// 一条属性/词条。
///
/// 为什么用 NaN 表示「无此概念」而不是 0：0 是合法属性值（例如 +0 攻击），
/// 读端无法区分「没有」和「是零」。写端对无意义的字段写 NaN，这里用
/// `hasValue` / `hasMax` / `hasGold` 表达。
struct EquipStatSlot: Equatable, Sendable {
    /// 属性行 id（游戏 Name 表 key），跨进程稳定
    var attrID: UInt64
    /// 当前值；无值写 NaN
    var value: Float
    /// 满级值；无概念写 NaN
    var maxValue: Float
    /// 金色上限；无概念写 NaN
    var goldValue: Float
    /// 1 = 百分比属性（显示时要乘 100），0 = 绝对值
    var isPercent: Bool
    var source: EquipAttrSource
    /// 保留位，v1 必须为 0
    var flags: UInt8

    var hasValue: Bool { !value.isNaN }
    var hasMaxValue: Bool { !maxValue.isNaN }
    var hasGoldValue: Bool { !goldValue.isNaN }
}

/// 一件装备（已解析完的记录）。
///
/// 为什么 `isCore` / `isEquipment` 是计算属性：它们分别由 `kind` 与 `item_type`
/// 唯一决定，再存一份布尔只会制造「两个字段打架」的可能。
struct EquipItem: Equatable, Sendable {
    // ── 身份与归属 ──
    var uidSlot: UInt32
    var uidSerial: UInt32
    var itemKey: UInt64
    /// 穿戴者 UID slot；0 = 未穿戴
    var ownerSlot: UInt32
    var ownerSerial: UInt32

    // ── 文本（从 arena 解出，已做 UTF-8 边界修复）──
    var name: String
    var suitName: String
    var shapeID: String

    // ── 分类 ──
    var itemType: EquipItemType
    var kind: EquipKind
    /// 原始品质字节（0xFF = 写端没取到定义）
    var qualityRaw: UInt8

    // ── 棋盘位置（坐标 1..5；0 = 未放置）──
    var boardRow: UInt8
    var boardColumn: UInt8
    /// 0..24 或 0xFFFF（AEQ_BOARD_SLOT_NONE）
    var boardSlotRaw: UInt16

    // ── 形状（5×5 位图 + 锚点）──
    var shapeMask: UInt32
    var maskAnchorRow: UInt8
    var maskAnchorColumn: UInt8

    // ── 等级与强化 ──
    var level: Int32
    var maxLevel: Int32
    var breakthrough: Int32
    var experience: Int32
    /// 模块占格数（核心为 0）
    var gridCount: Int32

    // ── 数量与状态 ──
    var amount: UInt32
    var arenaUsed: UInt32
    var mainStats: [EquipStatSlot]
    var subStats: [EquipStatSlot]
    var recordFlags: UInt8

    /// 品质（未定义的原始值 → nil，不猜成某个颜色）
    var quality: EquipQuality? { EquipQuality(rawValue: qualityRaw) }

    var isCore: Bool { kind == .core }
    var isEquipment: Bool { itemType == .equipment }
    var isPlaced: Bool { recordFlags & EquipRecordFlags.placed != 0 }
    var isLocked: Bool { recordFlags & EquipRecordFlags.locked != 0 }
    var isDiscarded: Bool { recordFlags & EquipRecordFlags.discarded != 0 }
    var isEquipped: Bool { recordFlags & EquipRecordFlags.equipped != 0 }
    var isNameTruncated: Bool { recordFlags & EquipRecordFlags.nameTruncated != 0 }
    var isStatsTruncated: Bool { recordFlags & EquipRecordFlags.statsTruncated != 0 }
    var isStatsIncomplete: Bool { recordFlags & EquipRecordFlags.statsIncomplete != 0 }

    /// 扁平槽号（0..24）；未放置或越界 → nil。
    var boardSlot: Int? {
        guard boardSlotRaw != 0xFFFF else { return nil }
        let index = Int(boardSlotRaw)
        return (0..<25).contains(index) ? index : nil
    }

    /// 形状格子相对锚点的坐标（`(row, column)`，可为负）。
    ///
    /// 位索引 = row*5 + column（0..24），格子相对坐标 =
    /// `(bit/5 - anchor_row, bit%5 - anchor_column)`。核心装备 shape_mask 为 0，
    /// 这里返回空数组。
    var shapeCells: [(row: Int, column: Int)] {
        var cells: [(row: Int, column: Int)] = []
        for bit in 0..<25 where shapeMask & (UInt32(1) << UInt32(bit)) != 0 {
            cells.append((row: bit / 5 - Int(maskAnchorRow),
                          column: bit % 5 - Int(maskAnchorColumn)))
        }
        return cells
    }
}

/// 一份稳定快照（seq 前后一致、心跳未判死）。
struct EquipSnapshot: Equatable, Sendable {
    var items: [EquipItem]
    /// 写端 flags 位（见 `EquipChannelFlags`）
    var flags: UInt32
    /// 数据源代次：换角色/重进游戏会 +1，整份快照随之作废重读
    var generation: UInt64
    /// 本次读到稳定数据时的 seq（偶数）
    var seq: UInt64
    /// 写端心跳（mach 绝对秒）
    var heartbeat: Double
    /// 本快照构建完成时刻（mach 绝对秒）
    var builtAt: Double
    var writerPID: UInt32
    var writerStarted: Double
    /// 游戏侧 inventory-notify 序号（仅诊断）
    var sourceSeq: UInt64
    var droppedItems: UInt32
    var attrErrors: UInt32
    /// 写端最近一次发布结果的**原始码**。原样保留、不折算成枚举 ——
    /// 写端将来新增错误码时，读端必须能把它透出给调用方和日志，而不是猜一个。
    var errorCodeRaw: UInt32
    /// 写端诊断文本（UTF-8，可能被截断）
    var statusText: String
    /// 读到这份快照的时间（mach 绝对秒）
    var readAtUptime: Double

    var isReady: Bool { flags & EquipChannelFlags.ready != 0 }
    var isInvalid: Bool { flags & EquipChannelFlags.invalid != 0 }
    var isTruncated: Bool { flags & EquipChannelFlags.truncated != 0 }
    var isStatsPartial: Bool { flags & EquipChannelFlags.statsPartial != 0 }
    var isEmptyConfirmed: Bool { flags & EquipChannelFlags.empty != 0 }

    /// 已识别的写端状态码；写端升级出新码（v1 未定义的值）时为 nil。
    ///
    /// **为什么不做 `?? .ok`**：`error_code` 来自另一个进程，属于不可信输入。
    /// 把它默认成「健康」是最坏的一类静默错误 —— 写端明明报了新故障，读端却
    /// 显示一切正常，而且没有任何日志线索。需要原始码时读 `errorCodeRaw`。
    var errorCode: EquipStatus? { EquipStatus(rawValue: errorCodeRaw) }
}

/// 一次读取的结果：状态码 + 可选快照 + 人类可读原因。
///
/// 为什么不是简单的 `[EquipItem]?`：`STALE`（旧但能看）、`WRITER_GONE`（必须清空）、
/// `VERSION_MISMATCH`（要提示升级）、`TORN`（静默重试）四种情况在 UI 上是四种
/// 不同处理，压成一个 nil 就全部退化成「没数据」。
struct EquipReadResult: Equatable, Sendable {
    var status: EquipStatus
    /// 仅当读到了可用的稳定快照时非 nil（STALE 也会带旧数据）
    var snapshot: EquipSnapshot?
    /// 人类可读原因（OK 时为空串），用于日志/诊断，不做本地化文案
    var diagnostic: String

    /// 解析后的装备数组 —— 后端查询接口的最终产出。
    /// 不可用（通道不通/版本不匹配/撕裂）时为空数组。
    var items: [EquipItem] { snapshot?.items ?? [] }

    /// 是否有可展示的快照（`notReady` 等无快照状态为 false）
    var isUsable: Bool { snapshot != nil }

    static let notConnected = EquipReadResult(
        status: .notReady, snapshot: nil, diagnostic: "通道未创建（写端未运行）")
}

// ============================================================================
// MARK: - 读端（AuroraDrive 进程）
// ============================================================================

/// 装备通道读端：映射共享内存 → 每次读出一份稳定快照。
///
/// 【线程模型】读端是**只读映射**，但 attach/detach 会改类内状态，故本类型
/// **不是线程安全的**：由一个所有者（UI tick 或专属队列）持有一个实例，串行调用。
/// 这正是设计稿 §6.1 的前提（单读进程、多消费者共用同一份映射）——多消费者时
/// 共享同一个 `EquipSnapshot` 值（`Sendable`），不要各建一个 reader 各映射一次。
///
/// 【seq 撕裂保护】写端「seq+1（变奇）→ 写头部/记录 → seq+1（变偶）」；读端只在
/// seq 为偶数且**前后两次读到相同值**时接受这份数据。代价是多一次 load，
/// 收益是永远不会把半新半旧的记录交给 UI（那种画面比不显示还糟）。
final class EquipChannelReader {

    private var base: UnsafeMutableRawPointer?
    private var mappedSize = 0
    private var isAttached = false

    /// 本读端订阅的通道名。默认**生产名**；自检里显式传 `selfTestName`。
    private let channelName: String

    /// 最近一次 attach 失败的原因（`readSnapshot` 用它构造返回码）。
    private var lastAttachFailure: EquipStatus?
    private var lastAttachDiagnostic = ""

    private var lastOpenAttempt: Double = 0
    /// 首拍可能晚于头部初始化。重开同一零心跳对象时继续计算已等待的时间。
    private var awaitingHeartbeatSince: Double?
    /// 是否已经尝试过打开（区分「从未尝试」与「上次尝试在 0 秒」）。
    ///
    /// 为什么需要：`lastOpenAttempt` 初值 0 时，系统刚启动的 1 秒内
    /// `now - lastOpenAttempt < retryInterval` 会成立，首次打开被错误退避。
    /// ESP 自检踩过这个坑（表现为「刚创建好的通道读不到」）。
    private var hasAttemptedOpen = false

    /// 重连退避（秒）。写端（游戏进程）可能比 UI 晚起来，也可能重启；
    /// 每 tick 都 `shm_open` 是白烧 syscall，1 秒一次足够。
    private static let retryInterval: Double = 1.0

    init(channelName: String = EquipChannelLayout.name) {
        self.channelName = channelName
    }

    /// 通道是否已映射成功
    var isOpen: Bool { isAttached }

    /// 诊断字符串（UI 面板/日志用）
    var debugState: String {
        guard isAttached else {
            return lastAttachFailure.map { "未连接（上次失败：\($0.shortName)）" } ?? "未连接"
        }
        return "已映射 \(mappedSize / 1024)KB"
    }

    deinit {
        // deinit 是 nonisolated 上下文；解映射只碰两个纯存值属性，直接就地展开。
        if let b = base { munmap(b, mappedSize) }
    }

    /// 尝试打开通道（幂等、带退避）。返回是否已就绪。
    ///
    /// 校验顺序：尺寸 ≥ 布局所需 → 魔数 → 版本 → header_size → capacity → stride。
    /// **任何一项不匹配都拒绝映射**（不猜布局）：按旧布局读新数据不会报错，只会
    /// 读到错位的值，那种静默错误比「读不到」难查一个数量级。
    @discardableResult
    func attachIfNeeded(now: Double) -> Bool {
        if isAttached { return true }
        // 首次尝试无条件放行；之后才走 1 秒退避（见 hasAttemptedOpen 注释）
        if hasAttemptedOpen, now - lastOpenAttempt < Self.retryInterval { return false }
        lastOpenAttempt = now
        hasAttemptedOpen = true

        // 布局守卫：本进程第一次建链就校验一次（`guardResult` 是 static let，
        // 之后都是常量开销）。不通过一律拒绝映射 —— 用错布局去读跨进程数据不会
        // 报错，只会读到错位的值，比读不到难查一个数量级。
        // 放在退避闸门之后，避免每秒重复构造同一条诊断字符串。
        if let mismatch = EquipChannelLayout.productionGuard() {
            fail(.versionMismatch, "本地布局自检失败（拒绝映射）：\(mismatch)")
            return false
        }

        let fd = aurora_shm_open(channelName, O_RDONLY, 0)
        guard fd >= 0 else {
            let openErrno = errno
            // ENOENT / ENAMETOOLONG 不是错误：游戏没开 / 插件没注入时这是常态，
            // 静默等待写端。ENAMETOOLONG 也要按「未就绪」处理而不是 IO ——
            // macOS 的 POSIX shm 名字上限是 31 字节（含前导 '/'，实测 32 字节起
            // 返回 errno 63），而通道名是编译期常量：真写错名字时应当安静降级，
            // 不该在 UI 上冒出一个「IO 错误」把人引向磁盘/权限方向排查。
            if openErrno != ENOENT && openErrno != ENAMETOOLONG {
                fail(.io, "shm_open 失败 name=\(channelName) errno=\(openErrno)")
            } else {
                lastAttachFailure = nil
                lastAttachDiagnostic = ""
                if AuroraFlags.equipDiag {
                    equipLog("读端 open 失败 name=\(channelName) errno=\(openErrno)（写端未运行）")
                }
            }
            return false
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            fail(.io, "fstat 失败 errno=\(errno)")
            return false
        }
        let size = Int(st.st_size)
        // 尺寸校验：**必须 ≥ 当前布局所需**，不能要求精确相等。
        // macOS 的 POSIX shm 对象按 16KB 页向上取整：期望 2,101,248 时 fstat
        // 报的是 2,113,536（实测路径与 ESP 通道一致）。真正的布局一致性由
        // magic/version/header_size/capacity/stride 五项保证，尺寸只防越界。
        guard size >= EquipChannelLayout.totalSize else {
            fail(.sizeMismatch,
                 "尺寸不足：实际 \(size)B < 期望 \(EquipChannelLayout.totalSize)B（旧版本/别人创建的通道？）")
            return false
        }
        guard let p = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0), p != MAP_FAILED else {
            fail(.io, "mmap 失败 errno=\(errno)")
            return false
        }

        // 魔数：shm 名字全局共享，可能撞名或被别的程序创建
        let magic = p.load(fromByteOffset: EquipChannelLayout.offMagic, as: UInt32.self)
        guard magic == EquipChannelLayout.magic else {
            munmap(p, size)
            fail(.magicMismatch, "魔数不匹配：0x\(String(magic, radix: 16))（不是装备通道，拒绝映射）")
            return false
        }
        // 版本 + 头部尺寸：任一不符都算「版本不匹配」，读端拒绝并提示升级
        let version = p.load(fromByteOffset: EquipChannelLayout.offVersion, as: UInt32.self)
        guard version == EquipChannelLayout.version else {
            munmap(p, size)
            fail(.versionMismatch,
                 "协议版本不匹配：写端 v\(version) ≠ 读端 v\(EquipChannelLayout.version)")
            return false
        }
        let headerSize = p.load(fromByteOffset: EquipChannelLayout.offHeaderSize, as: UInt32.self)
        guard headerSize == UInt32(EquipChannelLayout.headerSize) else {
            munmap(p, size)
            fail(.versionMismatch,
                 "header_size 不匹配：写端 \(headerSize) ≠ 读端 \(EquipChannelLayout.headerSize)")
            return false
        }
        // capacity 变更也是布局变更（读端按它校验 count 上界），故同样按版本不匹配处理
        let capacity = p.load(fromByteOffset: EquipChannelLayout.offCapacity, as: UInt32.self)
        guard capacity == UInt32(EquipChannelLayout.capacity) else {
            munmap(p, size)
            fail(.versionMismatch,
                 "capacity 不匹配：写端 \(capacity) ≠ 读端 \(EquipChannelLayout.capacity)")
            return false
        }
        // stride 不符会让每条记录的字段整体错位，单独给 STRIDE_MISMATCH 便于排障
        let stride = p.load(fromByteOffset: EquipChannelLayout.offStride, as: UInt32.self)
        guard stride == UInt32(EquipChannelLayout.recordStride) else {
            munmap(p, size)
            fail(.strideMismatch,
                 "stride 不匹配：写端 \(stride) ≠ 读端 \(EquipChannelLayout.recordStride)")
            return false
        }

        base = p
        mappedSize = size
        isAttached = true
        lastAttachFailure = nil
        lastAttachDiagnostic = ""
        equipLog("通道已连接（\(size / 1024)KB，协议 v\(version)，capacity=\(capacity)）")
        return true
    }

    /// 解映射（写端判死 / 应用退出）。
    ///
    /// **绝不 `shm_unlink`**：读端是消费者不是所有者。unlink 会让写端下次启动时
    /// 创建出另一个同名对象，而旧读者还映射在旧对象上 —— 两边都「正常」却看不
    /// 到彼此。把对象留给写端（写端启动时会先 unlink 再重建）。
    func detach() {
        if let b = base { munmap(b, mappedSize) }
        base = nil
        mappedSize = 0
        isAttached = false
    }

    /// 读一份稳定快照。这是本文件对外的**后端查询接口**：
    /// 成功时 `result.items` 就是解析后的装备数组，失败时 `result.status` 给出原因。
    ///
    /// - Parameter now: 当前 mach 绝对秒（`ProcessInfo.processInfo.systemUptime`，
    ///   与 ESP 通道同一时间基准），由调用方提供以避免每 tick 重复取时。
    func readSnapshot(now: Double) -> EquipReadResult {
        if !attachIfNeeded(now: now) {
            if let failure = lastAttachFailure {
                return EquipReadResult(status: failure, snapshot: nil, diagnostic: lastAttachDiagnostic)
            }
            return .notConnected
        }
        guard let base else {
            // attach 成功但指针为空属于内部状态不一致，宁可报 IO 也不做空指针读
            detach()
            return EquipReadResult(status: .io, snapshot: nil, diagnostic: "映射指针为空（内部状态异常）")
        }

        // ① 心跳独立于 seq，发布中断在奇数时仍可判失联。
        let heartbeat = base.load(fromByteOffset: EquipChannelLayout.offHeartbeat, as: Double.self)
        if heartbeat == 0 {
            awaitingHeartbeatSince = awaitingHeartbeatSince ?? now
        } else {
            awaitingHeartbeatSince = nil
        }
        let age = now - (awaitingHeartbeatSince ?? heartbeat)
        if NXChannelTiming.isGone(age: age) {
            detach()
            return EquipReadResult(
                status: .writerGone, snapshot: nil,
                diagnostic: String(format: "写端心跳失效（age %.2fs，失联阈值 %.2fs）",
                                   age, EquipChannelLayout.writerGoneAfterSeconds))
        }
        if heartbeat == 0 {
            return EquipReadResult(
                status: .notReady, snapshot: nil,
                diagnostic: "写端尚未写入心跳（通道刚建立或头部未初始化）")
        }

        // ② 撕裂保护：读前 seq 必须为偶数（奇数 = 写端正在写）
        let seqBefore = base.load(fromByteOffset: EquipChannelLayout.offSeq, as: UInt64.self)
        guard seqBefore & 1 == 0 else {
            return EquipReadResult(
                status: .torn, snapshot: nil,
                diagnostic: "写端正在写（seq=\(seqBefore) 为奇数），本帧作废")
        }

        // ③ 头部元数据
        let flags = base.load(fromByteOffset: EquipChannelLayout.offFlags, as: UInt32.self)
        let capacity = Int(base.load(fromByteOffset: EquipChannelLayout.offCapacity, as: UInt32.self))
        let count = Int(base.load(fromByteOffset: EquipChannelLayout.offCount, as: UInt32.self))
        let stride = Int(base.load(fromByteOffset: EquipChannelLayout.offStride, as: UInt32.self))
        let payloadBytes = base.load(fromByteOffset: EquipChannelLayout.offPayloadBytes, as: UInt32.self)
        let errorCodeRaw = base.load(fromByteOffset: EquipChannelLayout.offErrorCode, as: UInt32.self)
        let generation = base.load(fromByteOffset: EquipChannelLayout.offGeneration, as: UInt64.self)
        let sourceSeq = base.load(fromByteOffset: EquipChannelLayout.offSourceSeq, as: UInt64.self)
        let builtAt = base.load(fromByteOffset: EquipChannelLayout.offBuiltAt, as: Double.self)
        let writerStarted = base.load(fromByteOffset: EquipChannelLayout.offWriterStarted, as: Double.self)
        let writerPID = base.load(fromByteOffset: EquipChannelLayout.offWriterPID, as: UInt32.self)
        let droppedItems = base.load(fromByteOffset: EquipChannelLayout.offDroppedItems, as: UInt32.self)
        let attrErrors = base.load(fromByteOffset: EquipChannelLayout.offAttrErrors, as: UInt32.self)

        // stride 必须与本地布局一致，否则字段整体错位
        guard stride == EquipChannelLayout.recordStride else {
            return EquipReadResult(
                status: .strideMismatch, snapshot: nil,
                diagnostic: "stride 不匹配：写端 \(stride) ≠ 读端 \(EquipChannelLayout.recordStride)")
        }
        // count 是外部输入：不得超过写端声明的 capacity，也不得超过本地槽位上限
        guard count <= capacity, count <= EquipChannelLayout.capacity else {
            return EquipReadResult(
                status: .torn, snapshot: nil,
                diagnostic: "count=\(count) 超出容量（capacity=\(capacity)），本帧作废")
        }
        // payload_bytes 是 count*stride 的冗余校验：能发现「count 写了但记录没写完」
        let expectedPayload = UInt64(count) * UInt64(stride)
        guard UInt64(payloadBytes) == expectedPayload else {
            return EquipReadResult(
                status: .torn, snapshot: nil,
                diagnostic: "payload_bytes=\(payloadBytes) ≠ count*stride=\(expectedPayload)，本帧作废")
        }

        // ④ 解记录
        var items: [EquipItem] = []
        items.reserveCapacity(count)
        for i in 0..<count {
            let recordBase = EquipChannelLayout.recordsOffset + i * EquipChannelLayout.recordStride
            items.append(Self.readRecord(base, recordBase: recordBase))
        }

        // ⑤ 读后 seq 必须与读前一致（写端在这期间动过 → 半新半旧，作废）
        let seqAfter = base.load(fromByteOffset: EquipChannelLayout.offSeq, as: UInt64.self)
        guard seqAfter == seqBefore else {
            return EquipReadResult(
                status: .torn, snapshot: nil,
                diagnostic: "读写期间 seq 变化（\(seqBefore) → \(seqAfter)），本帧作废")
        }

        if errorCodeRaw == EquipStatus.writerGone.rawValue {
            detach()
            return EquipReadResult(status: .writerGone, snapshot: nil, diagnostic: "写端已关闭通道")
        }
        let statusText = Self.readStatusText(base)
        let snapshot = EquipSnapshot(
            items: items, flags: flags, generation: generation, seq: seqBefore,
            heartbeat: heartbeat, builtAt: builtAt, writerPID: writerPID,
            writerStarted: writerStarted, sourceSeq: sourceSeq,
            droppedItems: droppedItems, attrErrors: attrErrors,
            errorCodeRaw: errorCodeRaw,
            statusText: statusText, readAtUptime: now)

        // ⑥ 状态归类：STALE 优先（数据旧了但仍可用），其次看写端 flags/error_code
        if age > EquipChannelLayout.staleAfterSeconds {
            return EquipReadResult(
                status: .stale, snapshot: snapshot,
                diagnostic: String(format: "写端心跳已停 %.2fs（> %.2fs，数据可能过期）",
                                   age, EquipChannelLayout.staleAfterSeconds))
        }
        if flags & EquipChannelFlags.invalid != 0 {
            return EquipReadResult(
                status: .notReady, snapshot: snapshot,
                diagnostic: "写端标记本快照不可信（flags.invalid）"
                    + (statusText.isEmpty ? "" : "：\(statusText)"))
        }
        switch snapshot.errorCode {
        case .empty:
            return EquipReadResult(status: .empty, snapshot: snapshot, diagnostic: "库存为空")
        case .notReady:
            return EquipReadResult(
                status: .notReady, snapshot: snapshot,
                diagnostic: "写端尚未就绪" + (statusText.isEmpty ? "" : "：\(statusText)"))
        case .truncated:
            return EquipReadResult(
                status: .truncated, snapshot: snapshot,
                diagnostic: "快照已截断（dropped=\(droppedItems) attrErrors=\(attrErrors)）")
        case .ok:
            if count == 0, flags & EquipChannelFlags.empty != 0 {
                return EquipReadResult(status: .empty, snapshot: snapshot, diagnostic: "库存为空")
            }
            return EquipReadResult(status: .ok, snapshot: snapshot, diagnostic: "")
        case nil:
            // 写端写了 v1 未定义的错误码（协议升级/写端 bug）。**不能当成健康**：
            // 记录区此时可能是上一轮的旧快照，当成 OK 会让 UI 把旧数据渲染成新数据。
            // 按「发布失败」处理并原样透出未知码，调用方/日志能一眼看到它是什么。
            return EquipReadResult(
                status: .notReady, snapshot: snapshot,
                diagnostic: "写端上报未知错误码 \(snapshot.errorCodeRaw)（v1 未定义，按发布失败处理）")
        default:
            // .io / .invalidArgument 等已知失败码：记录区里是上一轮的旧快照，保留供
            // 显示但必须报 NOT_READY —— 否则「插件读取出错」会被渲染成正常新数据。
            return EquipReadResult(
                status: .notReady, snapshot: snapshot,
                diagnostic: "写端最近一次发布失败：\(snapshot.errorCode?.shortName ?? "UNKNOWN")")
        }
    }

    // ────────────────────────────────────────────────────────────────────
    // MARK: 记录解析（全部把共享内存当不可信输入）
    // ────────────────────────────────────────────────────────────────────

    /// 校验文本段是否落在字符串区内。
    ///
    /// 与写端头文件的 `aeq_record_text_valid` 逐字一致：len==0 时任何 off 都合法；
    /// 非空时 off 必须 ≥ 336（不得指回属性区），且 off+len 不得越过记录尾。
    static func isTextRangeValid(offset: UInt16, length: UInt16) -> Bool {
        if length == 0 { return true }
        if Int(offset) < EquipChannelLayout.arenaOffset { return false }
        return Int(offset) + Int(length) <= EquipChannelLayout.recordStride
    }

    private static func readRecord(_ base: UnsafeMutableRawPointer, recordBase: Int) -> EquipItem {
        func u8(_ off: Int) -> UInt8 {
            base.load(fromByteOffset: recordBase + off, as: UInt8.self)
        }
        func u16(_ off: Int) -> UInt16 {
            base.load(fromByteOffset: recordBase + off, as: UInt16.self)
        }
        func u32(_ off: Int) -> UInt32 {
            base.load(fromByteOffset: recordBase + off, as: UInt32.self)
        }
        func i32(_ off: Int) -> Int32 {
            base.load(fromByteOffset: recordBase + off, as: Int32.self)
        }
        func u64(_ off: Int) -> UInt64 {
            base.load(fromByteOffset: recordBase + off, as: UInt64.self)
        }

        // 属性条数同样是不可信输入：超出本布局容量一律按容量截断（不放弃整条记录）
        let mainCount = min(Int(u8(EquipChannelLayout.offRecMainStatCount)),
                            EquipChannelLayout.maxMainStats)
        let subCount = min(Int(u8(EquipChannelLayout.offRecSubStatCount)),
                           EquipChannelLayout.maxSubStats)
        var mainStats: [EquipStatSlot] = []
        mainStats.reserveCapacity(mainCount)
        for k in 0..<mainCount {
            let slotBase = recordBase + EquipChannelLayout.offRecMainStats
                + k * EquipChannelLayout.attrSlotSize
            mainStats.append(readStat(base, slotBase: slotBase))
        }
        var subStats: [EquipStatSlot] = []
        subStats.reserveCapacity(subCount)
        for k in 0..<subCount {
            let slotBase = recordBase + EquipChannelLayout.offRecSubStats
                + k * EquipChannelLayout.attrSlotSize
            subStats.append(readStat(base, slotBase: slotBase))
        }

        return EquipItem(
            uidSlot: u32(EquipChannelLayout.offRecUidSlot),
            uidSerial: u32(EquipChannelLayout.offRecUidSerial),
            itemKey: u64(EquipChannelLayout.offRecItemKey),
            ownerSlot: u32(EquipChannelLayout.offRecOwnerSlot),
            ownerSerial: u32(EquipChannelLayout.offRecOwnerSerial),
            name: readText(base, recordBase: recordBase,
                           off: u16(EquipChannelLayout.offRecNameOff),
                           len: u16(EquipChannelLayout.offRecNameLen)),
            suitName: readText(base, recordBase: recordBase,
                               off: u16(EquipChannelLayout.offRecSuitOff),
                               len: u16(EquipChannelLayout.offRecSuitLen)),
            shapeID: readText(base, recordBase: recordBase,
                              off: u16(EquipChannelLayout.offRecShapeOff),
                              len: u16(EquipChannelLayout.offRecShapeLen)),
            itemType: EquipItemType(rawValue: u8(EquipChannelLayout.offRecItemType)) ?? .unknown,
            kind: EquipKind(rawValue: u8(EquipChannelLayout.offRecKind)) ?? .unknown,
            qualityRaw: u8(EquipChannelLayout.offRecQuality),
            boardRow: u8(EquipChannelLayout.offRecBoardRow),
            boardColumn: u8(EquipChannelLayout.offRecBoardColumn),
            boardSlotRaw: u16(EquipChannelLayout.offRecBoardSlot),
            shapeMask: u32(EquipChannelLayout.offRecShapeMask),
            maskAnchorRow: u8(EquipChannelLayout.offRecMaskAnchorRow),
            maskAnchorColumn: u8(EquipChannelLayout.offRecMaskAnchorColumn),
            level: i32(EquipChannelLayout.offRecLevel),
            maxLevel: i32(EquipChannelLayout.offRecMaxLevel),
            breakthrough: i32(EquipChannelLayout.offRecBreakthrough),
            experience: i32(EquipChannelLayout.offRecExperience),
            gridCount: i32(EquipChannelLayout.offRecGridCount),
            amount: u32(EquipChannelLayout.offRecAmount),
            arenaUsed: u32(EquipChannelLayout.offRecArenaUsed),
            mainStats: mainStats,
            subStats: subStats,
            recordFlags: u8(EquipChannelLayout.offRecRecordFlags))
    }

    private static func readStat(_ base: UnsafeMutableRawPointer, slotBase: Int) -> EquipStatSlot {
        EquipStatSlot(
            attrID: base.load(fromByteOffset: slotBase + EquipChannelLayout.offAttrID, as: UInt64.self),
            value: base.load(fromByteOffset: slotBase + EquipChannelLayout.offAttrValue, as: Float.self),
            maxValue: base.load(fromByteOffset: slotBase + EquipChannelLayout.offAttrMaxValue, as: Float.self),
            goldValue: base.load(fromByteOffset: slotBase + EquipChannelLayout.offAttrGoldValue, as: Float.self),
            isPercent: base.load(fromByteOffset: slotBase + EquipChannelLayout.offAttrPercent, as: UInt8.self) != 0,
            source: EquipAttrSource(rawValue: base.load(
                fromByteOffset: slotBase + EquipChannelLayout.offAttrSource, as: UInt8.self)) ?? .unknown,
            flags: base.load(fromByteOffset: slotBase + EquipChannelLayout.offAttrFlags, as: UInt8.self))
    }

    /// 读一个文本字段。非法区间一律当空串 —— 绝不越过记录去读别的记录的字节。
    private static func readText(_ base: UnsafeMutableRawPointer, recordBase: Int,
                                 off: UInt16, len: UInt16) -> String {
        guard len > 0, isTextRangeValid(offset: off, length: len) else { return "" }
        var bytes = [UInt8](repeating: 0, count: Int(len))
        for k in 0..<Int(len) {
            bytes[k] = base.load(fromByteOffset: recordBase + Int(off) + k, as: UInt8.self)
        }
        return decodeUTF8(bytes)
    }

    /// 读头部诊断文本（`status_text`，256 字节，UTF-8、NUL 结尾、可截断）。
    private static func readStatusText(_ base: UnsafeMutableRawPointer) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(EquipChannelLayout.statusTextBytes)
        for k in 0..<EquipChannelLayout.statusTextBytes {
            let byte = base.load(fromByteOffset: EquipChannelLayout.offStatusText + k, as: UInt8.self)
            if byte == 0 { break }
            bytes.append(byte)
        }
        return decodeUTF8(bytes)
    }

    /// 把可能被截断的 UTF-8 字节序列修成合法字符串。
    ///
    /// 为什么需要：写端按字节上限截断时可能正好切在多字节字符中间，Swift 的
    /// `String(decoding:as:)` 会把这些坏字节替换成 U+FFFD（显示成「一坨问号」）。
    /// 这里从尾部逐字节回退到合法边界再解码（与 ESP 通道同款处理）。
    static func decodeUTF8(_ bytes: [UInt8]) -> String {
        var slice = bytes
        if let nul = slice.firstIndex(of: 0) { slice = Array(slice[..<nul]) }
        // 最多回退 3 字节（UTF-8 单字符最长 4 字节）
        for _ in 0..<4 {
            if let s = String(bytes: slice, encoding: .utf8) { return s }
            guard !slice.isEmpty else { return "" }
            slice.removeLast()
        }
        return ""
    }

    // ────────────────────────────────────────────────────────────────────
    // MARK: 内部
    // ────────────────────────────────────────────────────────────────────

    private func fail(_ status: EquipStatus, _ diagnostic: String) {
        lastAttachFailure = status
        lastAttachDiagnostic = diagnostic
        equipLog("attach 失败 [\(status.shortName)] \(diagnostic)")
    }
}

// ============================================================================
// MARK: - 工具
// ============================================================================

/// 装备通道日志（仅在 `AURORA_EQUIP_DIAG=1` 时输出，避免刷屏）。
func equipLog(_ message: String) {
    guard AuroraFlags.equipDiag else { return }
    print("[EQUIP] \(message)")
    fflush(stdout)
}
