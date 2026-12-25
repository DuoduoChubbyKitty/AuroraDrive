// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  LocateChannel.swift — 定位通道 /aurora_locate_v1 读端（NextUI 侧）
//
//  【这一层是什么】把主 target 写进共享内存的真实定位快照（13056 大地图像素 +
//    模式 + 降级标志）读出来，投影到 `NXMiniMapPlayer.shared.position`，
//    供 `NXRealMiniMap` 绘制真实位置。
//
//  【为什么复用 AnomalyShm 的 NXShm 而不是 import ShmBridge】
//    `AuroraNextUI` target 的 dependencies 为空（Package.swift 不改，lead 已拍板）。
//    `NXShm.map` 是同模块内的**只读两参数** `shm_open` 桥，已有实测安全背书
//    （AnomalyShm.swift:8-9：只读不创建、mode 不参与，两参数签名安全）。
//    硬约束：本文件**只读**，绝不创建/写入/unlink；写路径由主 target 的 C 写端负责。
//
//  【为什么是 4Hz 轮询而不是每帧】参考 AnomalyRuntime 的模式：UI 展示不需要
//    15Hz 级别的定位刷新；4Hz 足够顺滑且把 shm 读取成本压到 1/4。
//    映射**常驻**（每次 poll 不重新 shm_open），通道缺失时 1s 才重试一次。
//
//  【心跳基准】用 `ProcessInfo.systemUptime`（= mach 绝对秒，见 NXClock.now）。
//    绝不用 CLOCK_MONOTONIC（计入休眠，会让 age 恒为负 → 判活永久失效，P0）。
//
//  【坐标系】x/y 是 13056 大地图像素，直接交给 NXMiniMapPlayer，零转换。

import Foundation
import CoreGraphics
import Observation

// MARK: - 通道布局（C 侧 locate_channel.h 的 Swift 镜像）
//
// ⚠️ 两侧偏移必须逐字段一致。改任何一侧都要同步另一侧并升 version，
//    读端遇到版本不匹配会返回 `.incompatible`（拒绝猜布局）。

enum NXLocateChannelLayout {
    static let name = "/aurora_locate_v1"
    static let magic: UInt32 = 0x414C_4F43          // 'ALOC'
    static let version: UInt32 = 1
    static let headerSize: UInt32 = 4096
    static let capacity: UInt32 = 1
    static let stride: UInt32 = 128
    /// 4096 + 1×128。macOS shm 按 16KB 页取整，fstat 会报 16384 —— 用 >= 校验。
    static let totalSize = 4224

    // 头部偏移
    static let offMagic = 0
    static let offVersion = 4
    static let offHeaderSize = 8
    static let offCapacity = 12
    static let offStride = 16
    static let offFlags = 20
    static let offCount = 24
    static let offWriterPid = 28
    static let offErrorCode = 32
    static let offSeq = 40
    static let offHeartbeat = 48
    static let offRecordSeq = 56

    // 记录偏移（记录区起点 4096）
    static let recordOffset = 4096
    static let recOffX = 0
    static let recOffY = 8
    static let recOffScore = 16
    static let recOffHeading = 24
    static let recOffPitch = 32
    static let recOffMode = 40
    static let recOffFixFlags = 44
    static let recOffFixTime = 48

    // 位域
    static let flagFallbackActive: UInt32 = 1 << 0
    static let fixHasFix: UInt32 = 1 << 0
    static let fixCoordStale: UInt32 = 1 << 1

    // 心跳阈值（秒）——与 NXChannelState 的档位一致
    static let heartbeatReadyMax: Double = 2.0
    static let heartbeatStaleMax: Double = 5.0
}

// MARK: - 模式

/// 定位模式。与 C 侧 `LOC_MODE_*` 一一对应（见 locate_channel.h）。
public enum NXLocateMode: String, Sendable, Equatable {
    case none, network, stale, visual, notReady, gameOffline, noData

    static func from(code: UInt32) -> NXLocateMode {
        switch code {
        case 1: return .network
        case 2: return .stale
        case 3: return .visual
        case 4: return .notReady
        case 5: return .gameOffline
        case 6: return .noData
        default: return .none
        }
    }
}

// MARK: - 快照

public struct NXLocateSnapshot: Equatable, Sendable {
    /// 13056 大地图像素（不是 UE5 世界坐标）。
    public let x: Double
    public let y: Double
    public let score: Double
    /// 单位未确证（度/弧度）。为 nil 时不画箭头，只画点。
    public let heading: Double?
    public let pitch: Double
    public let mode: NXLocateMode
    public let hasFix: Bool
    public let coordStale: Bool
    public let fallbackActive: Bool
    /// 本帧心跳年龄（秒）。
    public let heartbeatAge: Double
}

/// 读取结果。注：不带 Sendable —— `NXChannelState` 未声明 Sendable，
/// 而该类型在 AnomalyShm.swift（不属本轮可改范围），不为此扩大改动面。
public struct NXLocateResult {
    public let state: NXChannelState
    public let snapshot: NXLocateSnapshot?
}

// MARK: - 读取器（纯读，无状态）

public enum NXLocateReader {

    /// 一次性读取（映射→读→解映射）。适合自检/低频诊断；常规轮询用
    /// `NXLocateRuntime`（常驻映射，避免 4Hz 重复 shm_open）。
    public static func readOnce() -> NXLocateResult {
        guard let p = NXShm.map(name: NXLocateChannelLayout.name,
                                minSize: NXLocateChannelLayout.totalSize) else {
            return NXLocateResult(state: .unavailable, snapshot: nil)
        }
        defer { NXShm.unmap(p, size: NXLocateChannelLayout.totalSize) }
        return decode(p)
    }

    /// 从已映射指针解码一次。校验项（顺序）：
    /// ① magic ② version ③ header_size ④ capacity ⑤ stride ⑥ count
    /// ⑦ seq 偶奇（奇=写入中，复读最多 3 次）⑧ seq 前后一致
    /// ⑨ heartbeat 判活（0=waiting，≤2s ready，≤5s stale，>5s gone）
    static func decode(_ p: UnsafeRawPointer) -> NXLocateResult {
        // ①-⑥ 几何/身份校验：任一不符 → incompatible（拒绝猜布局）
        guard nxU32(p, NXLocateChannelLayout.offMagic) == NXLocateChannelLayout.magic else {
            return NXLocateResult(state: .incompatible, snapshot: nil)
        }
        guard nxU32(p, NXLocateChannelLayout.offVersion) == NXLocateChannelLayout.version,
              nxU32(p, NXLocateChannelLayout.offHeaderSize) == NXLocateChannelLayout.headerSize,
              nxU32(p, NXLocateChannelLayout.offCapacity) == NXLocateChannelLayout.capacity,
              nxU32(p, NXLocateChannelLayout.offStride) == NXLocateChannelLayout.stride,
              nxU32(p, NXLocateChannelLayout.offCount) == NXLocateChannelLayout.capacity else {
            return NXLocateResult(state: .incompatible, snapshot: nil)
        }

        // ⑦⑧ seq 奇偶 + 前后一致：读到撕裂帧就复读，最多 3 次
        for _ in 0..<3 {
            let seqBefore = nxU64(p, NXLocateChannelLayout.offSeq)
            if seqBefore & 1 == 1 { continue }   // 写入中，重试
            OSMemoryBarrier()
            let hb = nxF64(p, NXLocateChannelLayout.offHeartbeat)
            let age = NXClock.now - hb
            let snap = decodeRecord(p, heartbeatAge: hb > 0 ? max(0, age) : .infinity)
            OSMemoryBarrier()
            guard nxU64(p, NXLocateChannelLayout.offSeq) == seqBefore else { continue }

            // Use the heartbeat from the committed record, not from a subsequent write.
            guard hb.isFinite, hb >= 0, age >= -NXChannelTiming.futureTolerance else {
                return NXLocateResult(state: .invalidFrame, snapshot: nil)
            }
            if hb == 0 { return NXLocateResult(state: .waiting, snapshot: nil) }
            if age > NXLocateChannelLayout.heartbeatStaleMax {
                return NXLocateResult(state: .gone, snapshot: nil)
            }
            if snap.hasFix && !NXMapViewport.contains(x: snap.x, y: snap.y) {
                return NXLocateResult(state: .invalidFrame, snapshot: nil)
            }
            if age <= NXLocateChannelLayout.heartbeatReadyMax {
                return NXLocateResult(state: .ready, snapshot: snap)
            }
            return NXLocateResult(state: .stale(age: age), snapshot: snap)
        }
        return NXLocateResult(state: .invalidFrame, snapshot: nil)
    }

    private static func decodeRecord(_ p: UnsafeRawPointer, heartbeatAge: Double) -> NXLocateSnapshot {
        let flags = nxU32(p, NXLocateChannelLayout.offFlags)
        let fixFlags = nxU32(p, NXLocateChannelLayout.recordOffset + NXLocateChannelLayout.recOffFixFlags)
        return NXLocateSnapshot(
            x: nxF64(p, NXLocateChannelLayout.recordOffset + NXLocateChannelLayout.recOffX),
            y: nxF64(p, NXLocateChannelLayout.recordOffset + NXLocateChannelLayout.recOffY),
            score: nxF64(p, NXLocateChannelLayout.recordOffset + NXLocateChannelLayout.recOffScore),
            // 原样透传供诊断；单位未确证（度/弧度），投影到 player 时仍置 nil 不画箭头。
            heading: nxF64(p, NXLocateChannelLayout.recordOffset + NXLocateChannelLayout.recOffHeading),
            pitch: nxF64(p, NXLocateChannelLayout.recordOffset + NXLocateChannelLayout.recOffPitch),
            mode: NXLocateMode.from(code: nxU32(p, NXLocateChannelLayout.recordOffset + NXLocateChannelLayout.recOffMode)),
            hasFix: (fixFlags & NXLocateChannelLayout.fixHasFix) != 0,
            coordStale: (fixFlags & NXLocateChannelLayout.fixCoordStale) != 0,
            fallbackActive: (flags & NXLocateChannelLayout.flagFallbackActive) != 0,
            heartbeatAge: heartbeatAge
        )
    }
}

// MARK: - 轮询运行时（4Hz，常驻映射）

/// 定位通道的 4Hz 轮询器。把读到的有效定位投影到
/// `NXMiniMapPlayer.shared.position`（13056 地图像素），供 NXRealMiniMap 绘制。
///
/// 【投影规则（lead 定案）】
///   - network / visual / stale 且 hasFix → 写 position，旧坐标降权显示
///   - 其余模式 / 无定位 → position = nil（组件显示「等待定位」）
///   - 通道 gone/unavailable/incompatible → position = nil
///
/// 【为什么常驻映射】4Hz × 每次 shm_open+mmap+munmap = 每秒 8 次系统调用，
///   纯浪费。映射一次持有，直到通道消失才重开（缺失时 1s 重试一次）。
@MainActor
@Observable
public final class NXLocateRuntime {
    public static let shared = NXLocateRuntime()

    /// 最近一次通道状态（诊断/UI 标注用）。
    public private(set) var state: NXChannelState = .unavailable
    /// 最近一次快照（无定位时为 nil）。
    public private(set) var snapshot: NXLocateSnapshot?

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var mapped: UnsafeRawPointer?

    private init() {}

    public func start() {
        guard timer == nil else { return }
        poll()   // 首次立即读，避免刚打开时短暂显示「等待定位」
        schedulePoll()
    }

    private func schedulePoll() {
        let interval: TimeInterval
        if mapped == nil {
            interval = 1
        } else {
            interval = snapshot?.hasFix == true ? 0.25 : 0.5
        }
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate()
        let t = Timer(fire: NXClock.nextBoundary(interval), interval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.poll()
                self?.schedulePoll()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        unmap()
        state = .unavailable
        snapshot = nil
        clearPlayerPosition()
    }

    deinit { timer?.invalidate() }

    private func poll() {
        if mapped == nil {
            mapped = NXShm.map(name: NXLocateChannelLayout.name,
                               minSize: NXLocateChannelLayout.totalSize)
            guard mapped != nil else {
                if state != .unavailable { state = .unavailable }
                if snapshot != nil { snapshot = nil }
                clearPlayerPosition()
                return
            }
        }
        guard let p = mapped else { return }

        let result = NXLocateReader.decode(p)
        let previous = state
        if previous != result.state { state = result.state }
        if snapshot != result.snapshot { snapshot = result.snapshot }

        switch result.state {
        case .gone, .unavailable, .incompatible:
            // 通道死了/版本不符：释放映射，下次 poll 重开；清掉玩家位置。
            unmap()
            clearPlayerPosition()
        case .waiting, .invalidFrame, .initFailed:
            // A writer can exit before the first heartbeat or with an odd seq. An
            // unlinked mapping never sees the replacement writer under the same name.
            if previous == .waiting || previous == .invalidFrame { unmap() }
            clearPlayerPosition()
        case .ready, .stale, .dataStale:
            applyToPlayer(result.snapshot)
        }
    }

    func applyToPlayer(_ snap: NXLocateSnapshot?) {
        guard let snap, snap.hasFix,
              snap.mode == .network || snap.mode == .visual || snap.mode == .stale,
              NXMapViewport.contains(x: snap.x, y: snap.y) else {
            clearPlayerPosition()
            return
        }
        // 13056 大地图像素——直接给，零转换。
        let player = NXMiniMapPlayer.shared
        let point = CGPoint(x: snap.x, y: snap.y)
        let stale = snap.coordStale || snap.mode == .stale || snap.heartbeatAge > NXLocateChannelLayout.heartbeatReadyMax
        if player.isStale != stale { player.isStale = stale }
        if player.position != point { player.position = point }
        // heading 单位未确证 → 保持 nil（只画点不画箭头）。
        if player.heading != nil { player.heading = nil }
    }

    private func clearPlayerPosition() {
        if NXMiniMapPlayer.shared.isStale { NXMiniMapPlayer.shared.isStale = false }
        if NXMiniMapPlayer.shared.position != nil {
            NXMiniMapPlayer.shared.position = nil
        }
        if NXMiniMapPlayer.shared.heading != nil {
            NXMiniMapPlayer.shared.heading = nil
        }
    }

    private func unmap() {
        if let p = mapped {
            NXShm.unmap(p, size: NXLocateChannelLayout.totalSize)
            mapped = nil
        }
    }
}
