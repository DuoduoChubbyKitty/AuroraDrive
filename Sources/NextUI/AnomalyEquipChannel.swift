// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  AnomalyEquipChannel.swift — `/aurora_equip_v1` 只读解析（装备库存）
//
//  【契约来源】Anomaly/.local/equip-shm-interface.md（1354 行）§3.1 偏移表 / §4 记录结构
//  【一致性】seq 偶奇 + 前后复读；payload_bytes 与 count*stride 交叉校验；
//    generation 变化 = 整份快照作废（换角色/重进场景），不与旧数据逐条合并。

import Foundation
import Darwin

enum NXEquipProto {
    static let name = "/aurora_equip_v1"
    static let magic: UInt32 = 0x41455150      // "AEQP"
    static let version: UInt32 = 1
    static let headerSize = 4096
    static let capacity = 4096
    static let stride = 512
    // 原 `dataStaleAfter = 2.0`（built_at 新鲜度预算）已移除：built_at 只反映
    // 「内容变过」，写端 ReadIfDirty 在库存不变时不刷新它，拿它当故障阈值必然误报。
    // 通道状态只看心跳；built_at 的年龄仍保留在 `NXEquipSnapshot.dataAge` 里。
    static let totalSize = 2_101_248

    static let flagInvalid: UInt32 = 0x1
    static let flagReady: UInt32 = 0x2
    static let flagTruncated: UInt32 = 0x4
    static let flagStatsPartial: UInt32 = 0x8
    static let flagEmpty: UInt32 = 0x10
    static let errorWriterGone: UInt32 = 6    // AEQ_ERR_WRITER_GONE

    static let recordFlagPlaced: UInt8 = 0x01
    static let recordFlagLocked: UInt8 = 0x02
    static let recordFlagDiscarded: UInt8 = 0x04
    static let recordFlagEquipped: UInt8 = 0x08
    static let recordFlagNameTruncated: UInt8 = 0x10
    static let recordFlagStatsTruncated: UInt8 = 0x20
    static let recordFlagStatsIncomplete: UInt8 = 0x40

    static let attrOffset = 96
    static let attrStride = 24
    static let maxMain = 2
    static let maxSub = 8
    static let arenaOffset = 336
}

public struct NXEquipAttr: Identifiable {
    public let id: String
    public let attrID: UInt64
    public let value: Float
    public let maxValue: Float
    public let goldValue: Float
    public let percent: Bool

    /// 展示文本：百分比乘 100；NaN 视为"无此概念"
    public var display: String {
        if value.isNaN { return "—" }
        let v = percent ? value * 100 : value
        let num = percent ? String(format: "%.1f%%", v) : String(format: v == v.rounded() ? "%.0f" : "%.1f", v)
        return "词条#\(attrID) \(num)"
    }
}

public struct NXEquipItem: Identifiable {
    public let id: String
    public let name: String
    public let suit: String
    public let shape: String
    public let itemType: Int
    public let kind: Int              // 1 core / 2 module
    public let quality: Int
    public let level: Int
    public let maxLevel: Int
    public let gridCount: Int
    public let boardRow: Int
    public let boardColumn: Int
    public let mainStats: [NXEquipAttr]
    public let subStats: [NXEquipAttr]
    public let equipped: Bool
    public let locked: Bool
    public let discarded: Bool

    // ── 2026-12-11 补齐：这些字段协议里一直有，但原解析器整段丢弃 ──
    //
    // 【为什么要补】装备树状面板要显示 uid / item_key / 棋盘坐标 / 形状掩码 /
    //   突破 / 数量，缺一项就有一整行只能写「—」，等于面板自欺。
    // 【口径】全部按 `Core/EquipIpc.swift:144-176` 的偏移直读，不做任何推测换算。
    /// uid_slot@0 —— 与 `uidSerial` 共同构成协议内的物品唯一标识。
    public let uidSlot: UInt32
    /// uid_serial@4
    public let uidSerial: UInt32
    /// item_key@8 —— 64 位资产键（服务端/客户端共享的静态 id）。
    public let itemKey: UInt64
    /// owner_slot@16 / owner_serial@20：0:0 = 无归属（未穿戴到任何角色）。
    public let ownerSlot: UInt32
    public let ownerSerial: UInt32
    /// board_slot@42：0..24 = 上阵格位；0xFFFF = 未上阵。
    public let boardSlot: Int
    /// shape_mask@48 —— 占格位掩码（与 shape 名称互补的机器可读形式）。
    public let shapeMask: UInt32
    /// breakthrough@60
    public let breakthrough: Int
    /// experience@64
    public let experience: Int
    /// amount@72
    public let amount: Int
    /// arena_used@76 != 0
    public let arenaUsed: Bool
    /// record_flags@82 原始字节：位定义见 `NXEquipProto.recordFlag*`。
    public let recordFlags: UInt8
    /// 上阵标志（record_flags bit0）。与 `boardSlot != 0xFFFF` 相互印证，
    /// 两者不一致时以 record_flags 为准并在面板里如实同时显示。
    public let placed: Bool

    /// 协议里 `board_slot` 的「未上阵」哨兵值。
    public static let boardSlotUnplaced = 0xFFFF

    public var isCore: Bool { kind == 1 }
    public var qualityName: String {
        switch quality {
        case 0: "白"; case 1: "绿"; case 2: "蓝"
        case 3: "紫"; case 4: "金"; case 5: "红"
        case 6: "未知"; default: "—"
        }
    }

    /// 角色标识文本：`owner_slot:owner_serial`。0:0 表示无归属。
    public var ownerID: String { "\(ownerSlot):\(ownerSerial)" }
    /// 是否已归属到某个角色（0:0 视为无归属）。
    public var hasOwner: Bool { ownerSlot != 0 || ownerSerial != 0 }
    /// 棋盘格位文本：未上阵显式写「未上阵」，不写 0 冒充坐标。
    public var boardSlotText: String {
        boardSlot == Self.boardSlotUnplaced ? "未上阵" : "\(boardSlot)"
    }
    /// 棋盘坐标文本：行/列 + 格位。未上阵时行列无意义，如实标出。
    public var boardPositionText: String {
        guard boardSlot != Self.boardSlotUnplaced else { return "未上阵" }
        return "行\(boardRow) 列\(boardColumn) 格\(boardSlot)"
    }
}

public struct NXEquipSnapshot {
    let revision: NXTableRevision
    public let items: [NXEquipItem]
    public let state: NXChannelState
    public let count: Int
    public let dropped: Int
    public let attrErrors: Int
    public var generation: UInt64 { revision.generation }
    public let heartbeatAge: Double
    public let dataAge: Double
    public let errorCode: UInt32
    public let truncated: Bool
}

public enum NXEquipReadOutcome {
    case frame(NXEquipSnapshot)
    case drop(NXChannelState)
}

// 每个消费端持有自己的历史；坏帧不能无限保留“已连接”的上一帧。
struct NXEquipReadTracker {
    private var invalidSince: Double?
    private var sawChannel = false

    mutating func update(_ outcome: NXEquipReadOutcome, now: Double = NXClock.now) -> NXEquipReadOutcome {
        switch outcome {
        case .frame:
            sawChannel = true
            invalidSince = nil
        case .drop(.invalidFrame):
            sawChannel = true
            let since = invalidSince ?? now
            invalidSince = since
            if now - since >= NXChannelTiming.invalidFrameBudget {
                return .drop(.stale(age: now - since))
            }
        case .drop(.unavailable):
            invalidSince = nil
            return .drop(sawChannel ? .gone : .unavailable)
        case .drop:
            sawChannel = true
            invalidSince = nil
        }
        return outcome
    }
}

public enum NXEquipReader {

    public static func read() -> NXEquipReadOutcome {
        read(reusing: [], revision: nil)
    }

    static func read(reusing cached: [NXEquipItem], revision previous: NXTableRevision?) -> NXEquipReadOutcome {
        guard let base = NXShm.map(name: NXEquipProto.name, minSize: NXEquipProto.totalSize) else {
            return .drop(.unavailable)
        }
        defer { NXShm.unmap(base, size: NXEquipProto.totalSize) }

        guard nxU32(base, 0) == NXEquipProto.magic,
              nxU32(base, 4) == NXEquipProto.version,
              nxU32(base, 8) == UInt32(NXEquipProto.headerSize),
              nxU32(base, 12) == UInt32(NXEquipProto.capacity),
              nxU32(base, 16) == UInt32(NXEquipProto.stride) else {
            return .drop(.incompatible)
        }

        // heartbeat 独立更新；即使发布停在奇数 seq，也必须能判死。
        let age = NXClock.now - nxF64(base, 40)
        if NXChannelTiming.isGone(age: age) {
            return .drop(.gone)
        }
        // 进程已经退出时立即判失联；kill(pid, 0) 只查询存在性，不发送信号。
        let writerPID = nxU32(base, 28)
        if writerPID > 0, writerPID <= UInt32(Int32.max),
           kill(pid_t(writerPID), 0) != 0, errno == ESRCH {
            return .drop(.gone)
        }

        let seqBefore = nxU64(base, 32)
        guard seqBefore % 2 == 0 else { return .drop(.invalidFrame) }
        OSMemoryBarrier()

        let flags = nxU32(base, 20)
        let count = Int(nxU32(base, 24))
        let generation = nxU64(base, 48)
        let payloadBytes = Int(nxU32(base, 56))
        let errorCode = nxU32(base, 60)
        let builtAt = nxF64(base, 72)
        let dropped = Int(nxU32(base, 80))
        let attrErrors = Int(nxU32(base, 84))

        guard count <= NXEquipProto.capacity else { return .drop(.invalidFrame) }

        // Close() 先写 WRITER_GONE，再 unlink；不受 INVALID 位影响。
        if errorCode == NXEquipProto.errorWriterGone { return .drop(.gone) }
        if flags & NXEquipProto.flagInvalid != 0 { return .drop(.invalidFrame) }

        // 未就绪：写端还没读到库存（未进场景属正常瞬态；写端约定 NOT_READY
        // + flags=0 读作「还没就绪」，真出错走 AEQ_ERR_IO → INVALID → 坏帧路径）。
        // 与角色通道不同：这里 NOT_READY 的 status_text（如 "inventory not
        // ready"）是正常等待的一部分，不能据此判定初始化失败。
        guard flags & NXEquipProto.flagReady != 0 || flags & NXEquipProto.flagEmpty != 0 else {
            return .drop(.waiting)
        }

        let dataAge = NXClock.now - builtAt
        guard builtAt > 0, dataAge.isFinite, dataAge >= -NXChannelTiming.futureTolerance else {
            return .drop(.invalidFrame)
        }

        // payload 交叉校验（发现"count 写了但数据没写"）
        if count > 0 && payloadBytes != count * NXEquipProto.stride {
            return .drop(.invalidFrame)
        }

        let revision = NXTableRevision(writerPID: writerPID, seq: seqBefore, generation: generation,
                                       builtAt: builtAt, count: count)
        let items = revision == previous ? cached : decodeItems(base, count: count)
        OSMemoryBarrier()
        guard nxU64(base, 32) == seqBefore else { return .drop(.invalidFrame) }

        // Only the heartbeat determines liveness; builtAt can be old on a healthy channel.
        return .frame(NXEquipSnapshot(
            revision: revision,
            items: items,
            state: age > NXChannelTiming.staleAfter ? .stale(age: age) : .ready,
            count: count,
            dropped: dropped,
            attrErrors: attrErrors,
            heartbeatAge: age,
            dataAge: max(0, dataAge),
            errorCode: errorCode,
            truncated: flags & NXEquipProto.flagTruncated != 0
        ))
    }

    private static func decodeItems(_ base: UnsafeRawPointer, count: Int) -> [NXEquipItem] {
        var items: [NXEquipItem] = []
        items.reserveCapacity(count)

        for i in 0..<count {
            let r = NXEquipProto.headerSize + i * NXEquipProto.stride
            let uidSlot = nxU32(base, r + 0)
            let uidSerial = nxU32(base, r + 4)
            let itemKey = nxU64(base, r + 8)
            let ownerSlot = nxU32(base, r + 16)
            let ownerSerial = nxU32(base, r + 20)
            let nameOff = Int(nxU16(base, r + 24))
            let nameLen = Int(nxU16(base, r + 26))
            let suitOff = Int(nxU16(base, r + 28))
            let suitLen = Int(nxU16(base, r + 30))
            let shapeOff = Int(nxU16(base, r + 32))
            let shapeLen = Int(nxU16(base, r + 34))
            let itemType = Int(nxU8(base, r + 36))
            let kind = Int(nxU8(base, r + 37))
            let quality = Int(nxU8(base, r + 38))
            let row = Int(nxU8(base, r + 40))
            let column = Int(nxU8(base, r + 41))
            let boardSlot = Int(nxU16(base, r + 42))
            let shapeMask = nxU32(base, r + 48)
            let level = Int(nxI32(base, r + 52))
            let maxLevel = Int(nxI32(base, r + 56))
            let breakthrough = Int(nxI32(base, r + 60))
            let experience = Int(nxI32(base, r + 64))
            let gridCount = Int(nxI32(base, r + 68))
            let amount = Int(nxU32(base, r + 72))
            let arenaUsed = nxU32(base, r + 76) != 0
            let mainCount = Int(nxU8(base, r + 80))
            let subCount = Int(nxU8(base, r + 81))
            let recordFlags = nxU8(base, r + 82)

            guard itemType == 1 else { continue }   // 只收装备记录（防御）

            func text(_ off: Int, _ len: Int) -> String {
                guard len > 0, off >= NXEquipProto.arenaOffset, off + len <= NXEquipProto.stride else { return "" }
                return nxString(base, r + off, len)
            }

            func attrs(base offset: Int, count n: Int, limit: Int) -> [NXEquipAttr] {
                guard n > 0 else { return [] }
                var out: [NXEquipAttr] = []
                out.reserveCapacity(min(n, limit))
                for k in 0..<min(n, limit) {
                    let a = r + offset + k * NXEquipProto.attrStride
                    let attrID = nxU64(base, a + 0)
                    if attrID == 0 { continue }
                    out.append(NXEquipAttr(
                        id: "\(i)-\(offset)-\(k)",
                        attrID: attrID,
                        value: nxF32(base, a + 8),
                        maxValue: nxF32(base, a + 12),
                        goldValue: nxF32(base, a + 16),
                        percent: nxU8(base, a + 20) != 0
                    ))
                }
                return out
            }

            items.append(NXEquipItem(
                id: "\(uidSlot)-\(uidSerial)",
                name: text(nameOff, nameLen),
                suit: text(suitOff, suitLen),
                shape: text(shapeOff, shapeLen),
                itemType: itemType,
                kind: kind,
                quality: quality,
                level: level,
                maxLevel: maxLevel,
                gridCount: gridCount,
                boardRow: row,
                boardColumn: column,
                mainStats: attrs(base: NXEquipProto.attrOffset, count: mainCount, limit: NXEquipProto.maxMain),
                subStats: attrs(base: NXEquipProto.attrOffset + NXEquipProto.maxMain * NXEquipProto.attrStride,
                                count: subCount, limit: NXEquipProto.maxSub),
                equipped: recordFlags & NXEquipProto.recordFlagEquipped != 0,
                locked: recordFlags & NXEquipProto.recordFlagLocked != 0,
                discarded: recordFlags & NXEquipProto.recordFlagDiscarded != 0,
                uidSlot: uidSlot,
                uidSerial: uidSerial,
                itemKey: itemKey,
                ownerSlot: ownerSlot,
                ownerSerial: ownerSerial,
                boardSlot: boardSlot,
                shapeMask: shapeMask,
                breakthrough: breakthrough,
                experience: experience,
                amount: amount,
                arenaUsed: arenaUsed,
                recordFlags: recordFlags,
                placed: recordFlags & NXEquipProto.recordFlagPlaced != 0
            ))
        }

        return items
    }
}
