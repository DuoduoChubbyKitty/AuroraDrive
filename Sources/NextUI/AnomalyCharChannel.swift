// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  AnomalyCharChannel.swift — `/aurora_char_v1` 只读解析（上阵角色）
//
//  【契约来源】Anomaly/plugins/EquipmentManager/char_channel.hpp（v1）
//  【一致性】seq 偶奇 + 前后复读；payload_bytes 与 count*stride 交叉校验；
//    generation 变化 = 整份快照作废（换队伍/重进场景），不与旧数据逐条合并。
//
//  【这条通道回答什么问题】「现在**上阵**的是谁」。它不是「我拥有谁」：
//    背包名册（装备通道的 characters[]）实测 7 个配了装备的角色，而世界里
//    真正被生成出来的 HTPlayerCharacter actor 只有 4 个。后者才是队伍。
//    所以本通道**不提供装备列表**，装备仍在库存 sheet 的「已穿戴角色」视图里。
//
//  【为什么不照抄 AnomalyEquipChannel 的 built_at 判陈旧】
//    写端走 dirty-check：队伍不变时只续心跳、不刷 built_at。若拿 built_at
//    当故障阈值，静置几秒后 badge 就会永久显示「数据未更新」，把「没变」
//    误报成「坏了」。这里与 AnomalyEquipChannel 的现行口径保持一致：
//    **只用心跳判活**，built_at 的年龄仅作中性信息保留在 dataAge。

import Foundation
import Darwin

enum NXCharProto {
    static let name = "/aurora_char_v1"
    static let magic: UInt32 = 0x4163_6872      // "Achr"
    static let version: UInt32 = 1
    static let headerSize = 4096
    static let capacity = 512
    static let stride = 256
    static let totalSize = 135_168              // 4096 + 512*256

    static let flagInvalid: UInt32 = 0x1
    static let flagReady: UInt32 = 0x2
    static let flagTruncated: UInt32 = 0x4
    static let flagNamesPartial: UInt32 = 0x8
    static let flagEmpty: UInt32 = 0x10
    static let errorWriterGone: UInt32 = 6

    // 契约 char_channel.hpp：ACHR_OFF_STATUS_TEXT / status_text[256]。
    // 写端建链时写 "starting"，失败诊断（Load 失败 / 前置服务不可用）走
    // PublishNotReady 的原文。error_code 恒为 NOT_READY，两者同码。
    static let statusTextOffset = 128
    static let statusTextLength = 256

    static let recordFlagIdentityComplete: UInt32 = 0x01
    static let recordFlagNameEmpty: UInt32 = 0x02
    static let recordFlagNameTruncated: UInt32 = 0x04
    static let recordFlagIdentityIncomplete: UInt32 = 0x08
    static let recordFlagLocalPlayer: UInt32 = 0x10
    static let recordFlagNameRawToken: UInt32 = 0x20

    static let verifiedHp: UInt8 = 0x01
    static let verifiedMaxHp: UInt8 = 0x02
    static let verifiedDead: UInt8 = 0x04
    static let verifiedLevel: UInt8 = 0x08
    static let verifiedIdentity: UInt8 = 0x10

    static let arenaOffset = 64
}

public struct NXCharRecord: Identifiable {
    public let id: String
    /// 枚举序号（0 起）。身份未解析时 UI 用它显示「角色 #N」。
    public let actorIndex: UInt32
    /// 与装备通道 owner_slot/owner_serial 同编码；未解析时均为 0。
    public let uidSlot: UInt32
    public let uidSerial: UInt32
    /// 官方角色编号（静态表 key）；未解析时 0。
    public let characterID: UInt64
    /// 角色等级；未解析时 0。
    public let level: Int
    /// 通道里的显示名（写端解析成功才有；否则空串）。
    public let name: String
    /// 世界坐标（UE 厘米）。用于证明这是世界里的活 actor。
    public let worldX: Float
    public let worldY: Float
    public let worldZ: Float
    /// 当前生命值 / 生命上限。未验证时为 nil（写端写的是 NaN）。
    public let hp: Float?
    public let maxHp: Float?
    /// 已验证字段位掩码（NXCharProto.verified*）。
    public let verifiedMask: UInt8
    /// 写端是否已把该 actor 与背包名册 join 成功。
    public let identityResolved: Bool
    /// 是否是本地玩家本人（服务端 LOCAL_PLAYER 标志）。
    public let localPlayer: Bool
    public let recordFlags: UInt32

    /// `uid_slot:uid_serial`，与 `NXEquipItem.ownerID` 同一格式，可直接 join。
    public var ownerID: String { "\(uidSlot):\(uidSerial)" }
    public var hasUid: Bool { uidSlot != 0 || uidSerial != 0 }

    /// 展示名。**绝不编造**：
    ///   ① 写端给了非空 name → 直接用（已是游戏表里的中文）；
    ///   ② 否则按 character_id 查 26 条中文表；
    ///   ③ 再否则显示「角色 #<actor_index>（未解析）」。
    /// - Parameter table: `recommended_weights.json` 的 id→中文（1003→早雾 …）。
    /// 是否是对象名里的**原始 token**（如 "shinku"），不是游戏表译名。
    /// token 有出处但不是正式中文名，显示优先级排在 cid→中文 表之后。
    public var nameIsRawToken: Bool { recordFlags & NXCharProto.recordFlagNameRawToken != 0 }

    /// 显示名优先级（用户要求 UI 永不空白，cid 表是**主要**回退）：
    ///   ① 插件从游戏角色表读到的正式名（非 token）
    ///   ② cid → 静态中文表（recommended_weights.json 的 26 条，Swift 侧唯一有出处的全量表）
    ///   ③ 原始 token（有出处但非译名，如 "shinku"）
    ///   ④ 角色#<cid>
    ///   ⑤ 角色 #<actorIndex>（未解析）
    public func displayName(table: [String: String]) -> String {
        if !name.isEmpty && !nameIsRawToken { return name }
        if characterID != 0, let chinese = table[String(characterID)], !chinese.isEmpty {
            return chinese
        }
        if !name.isEmpty { return name }          // 原始 token 兜底
        if characterID != 0 { return "角色#\(characterID)" }
        return "角色 #\(actorIndex)（未解析）"
    }

    /// 等级文本。未解析时如实写「等级 —」，不写 0 冒充 1 级。
    public var levelText: String {
        identityResolved && level > 0 ? "Lv.\(level)" : "等级 —"
    }

    /// 血量是否由写端真正读到（而不是缺失）。
    public var hasVerifiedHp: Bool { (verifiedMask & NXCharProto.verifiedHp) != 0 }
    public var hasVerifiedMaxHp: Bool { (verifiedMask & NXCharProto.verifiedMaxHp) != 0 }

    /// 生命值展示。**读不到就写「不可得」，绝不显示 0 冒充满血或空血。**
    public var hpText: String {
        guard hasVerifiedHp, let hp else { return "生命 —" }
        if hasVerifiedMaxHp, let maxHp {
            return String(format: "生命 %.0f / %.0f", hp, maxHp)
        }
        return String(format: "生命 %.0f", hp)
    }

    /// 生命条比例（0…1）。缺少任一端时返回 nil，由 UI 决定画不画。
    public var hpFraction: Double? {
        guard hasVerifiedHp, hasVerifiedMaxHp, let hp, let maxHp, maxHp > 0 else { return nil }
        return min(1, max(0, Double(hp) / Double(maxHp)))
    }
}

public struct NXCharSnapshot {
    let revision: NXTableRevision
    public let records: [NXCharRecord]
    public let state: NXChannelState
    public let count: Int
    public let dropped: Int
    public let nameErrors: Int
    public var generation: UInt64 { revision.generation }
    public let heartbeatAge: Double
    public let dataAge: Double
    public let errorCode: UInt32
    public let truncated: Bool
}

public enum NXCharReadOutcome {
    case frame(NXCharSnapshot)
    case drop(NXChannelState)
}

// 每个消费端持有自己的历史；坏帧不能无限保留「已连接」的上一帧。
struct NXCharReadTracker {
    private var invalidSince: Double?
    private var sawChannel = false

    mutating func update(_ outcome: NXCharReadOutcome, now: Double = NXClock.now) -> NXCharReadOutcome {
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

public enum NXCharReader {

    public static func read() -> NXCharReadOutcome {
        read(reusing: [], revision: nil)
    }

    static func read(reusing cached: [NXCharRecord], revision previous: NXTableRevision?) -> NXCharReadOutcome {
        guard let base = NXShm.map(name: NXCharProto.name, minSize: NXCharProto.totalSize) else {
            return .drop(.unavailable)
        }
        defer { NXShm.unmap(base, size: NXCharProto.totalSize) }

        guard nxU32(base, 0) == NXCharProto.magic,
              nxU32(base, 4) == NXCharProto.version,
              nxU32(base, 8) == UInt32(NXCharProto.headerSize),
              nxU32(base, 12) == UInt32(NXCharProto.capacity),
              nxU32(base, 16) == UInt32(NXCharProto.stride) else {
            return .drop(.incompatible)
        }

        // heartbeat 独立更新；即使发布停在奇数 seq，也必须能判死。
        let age = NXClock.now - nxF64(base, 40)
        if NXChannelTiming.isGone(age: age) {
            return .drop(.gone)
        }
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
        let builtAt = nxF64(base, 64)
        let dropped = Int(nxU32(base, 80))
        let nameErrors = Int(nxU32(base, 84))

        guard count <= NXCharProto.capacity else { return .drop(.invalidFrame) }

        if errorCode == NXCharProto.errorWriterGone { return .drop(.gone) }
        if flags & NXCharProto.flagInvalid != 0 { return .drop(.invalidFrame) }

        guard flags & NXCharProto.flagReady != 0 || flags & NXCharProto.flagEmpty != 0 else {
            // 未就绪分两种：写端刚建链还在初始化（status_text == "starting"），
            // 或写端发布了明确的失败诊断（如 Profile 符号解析失败）。
            // 二者 error_code 同为 NOT_READY，只有 status_text 能区分——
            // 把失败诊断折叠成 .waiting 会让「初始化失败」永远显示成「正在连接」。
            let raw = UnsafeRawBufferPointer(start: base.advanced(by: NXCharProto.statusTextOffset),
                                             count: NXCharProto.statusTextLength)
            let status = String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            // 读完诊断后复核 seq：撕裂帧的文本不可信，按坏帧丢弃。
            OSMemoryBarrier()
            guard nxU64(base, 32) == seqBefore else { return .drop(.invalidFrame) }
            return status.isEmpty || status == "starting"
                ? .drop(.waiting)
                : .drop(.initFailed(status))
        }

        let dataAge = NXClock.now - builtAt
        guard builtAt > 0, dataAge.isFinite, dataAge >= -NXChannelTiming.futureTolerance else {
            return .drop(.invalidFrame)
        }

        // payload 交叉校验（发现「count 写了但数据没写」）
        if count > 0 && payloadBytes != count * NXCharProto.stride {
            return .drop(.invalidFrame)
        }

        let revision = NXTableRevision(writerPID: writerPID, seq: seqBefore, generation: generation,
                                       builtAt: builtAt, count: count)
        let records = revision == previous ? cached : decodeRecords(base, count: count)
        OSMemoryBarrier()
        guard nxU64(base, 32) == seqBefore else { return .drop(.invalidFrame) }

        return .frame(NXCharSnapshot(
            revision: revision,
            records: records,
            state: age > NXChannelTiming.staleAfter ? .stale(age: age) : .ready,
            count: count,
            dropped: dropped,
            nameErrors: nameErrors,
            heartbeatAge: age,
            dataAge: max(0, dataAge),
            errorCode: errorCode,
            truncated: flags & NXCharProto.flagTruncated != 0
        ))
    }

    private static func decodeRecords(_ base: UnsafeRawPointer, count: Int) -> [NXCharRecord] {
        var records: [NXCharRecord] = []
        records.reserveCapacity(count)

        for i in 0..<count {
            let r = NXCharProto.headerSize + i * NXCharProto.stride
            let uidSlot = nxU32(base, r + 0)
            let uidSerial = nxU32(base, r + 4)
            let characterID = nxU64(base, r + 8)
            let level = Int(nxI32(base, r + 16))
            let actorIndex = nxU32(base, r + 20)
            let nameOff = Int(nxU16(base, r + 24))
            let nameLen = Int(nxU16(base, r + 26))
            let recordFlags = nxU32(base, r + 28)
            let worldX = nxF32(base, r + 32)
            let worldY = nxF32(base, r + 36)
            let worldZ = nxF32(base, r + 40)
            let identityResolved = nxU8(base, r + 44) != 0
            let verifiedMask = nxU8(base, r + 45)
            let rawHp = nxF32(base, r + 48)
            let rawMaxHp = nxF32(base, r + 52)
            let hp: Float? = (verifiedMask & NXCharProto.verifiedHp) != 0 && rawHp.isFinite ? rawHp : nil
            let maxHp: Float? = (verifiedMask & NXCharProto.verifiedMaxHp) != 0 && rawMaxHp.isFinite ? rawMaxHp : nil

            func text(_ off: Int, _ len: Int) -> String {
                guard len > 0, off >= NXCharProto.arenaOffset, off + len <= NXCharProto.stride else { return "" }
                return nxString(base, r + off, len)
            }

            records.append(NXCharRecord(
                id: "\(actorIndex)-\(uidSlot)-\(uidSerial)",
                actorIndex: actorIndex,
                uidSlot: uidSlot,
                uidSerial: uidSerial,
                characterID: characterID,
                level: level,
                name: text(nameOff, nameLen),
                worldX: worldX,
                worldY: worldY,
                worldZ: worldZ,
                hp: hp,
                maxHp: maxHp,
                verifiedMask: verifiedMask,
                identityResolved: identityResolved,
                localPlayer: recordFlags & NXCharProto.recordFlagLocalPlayer != 0,
                recordFlags: recordFlags
            ))
        }

        return records
    }
}
