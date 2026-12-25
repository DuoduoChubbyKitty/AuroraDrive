// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  AnomalyRuntime.swift — 三条通道的轮询运行时
//
//  · UI 通道：4Hz 读取（发布侧 30–50Hz；UI 展示不需要更高，省 CPU）
//  · 装备通道：同一节拍读取
//  · 通道不存在时降为 1s 重试一次 shm_open（文档：别每帧试，白烧 syscall）
//  · 装备坏帧立即标不可用，最多保留 2s；gone/incompatible 时清空
//  【只读】运行时不写任何共享内存。

import Foundation
import Observation

@Observable
public final class NXAnomalyRuntime {
    // UI 通道
    public var uiState: NXChannelState = .unavailable
    public var uiWindows: [NXPluginWindow] = []
    public var uiDroppedControls = 0
    public var uiDroppedWindows = 0
    /// 内容静置秒数（built_at 年龄）。nil = 年龄未知（通道刚建/写端还没发布内容）。
    /// 与 uiState（心跳判活）正交：这里大不代表坏了，只代表插件界面没变化。
    public var uiDataAge: Double?

    // 上阵角色通道（/aurora_char_v1）
    public var charState: NXChannelState = .unavailable
    public var charRecords: [NXCharRecord] = []
    public var charGeneration: UInt64 = 0
    public var charDropped = 0
    public var charNameErrors = 0
    public var charTruncated = false

    // 装备通道
    public var equipState: NXChannelState = .unavailable
    public var equipItems: [NXEquipItem] = []
    public var equipGeneration: UInt64 = 0
    public var equipDropped = 0
    public var equipAttrErrors = 0
    public var equipTruncated = false

    private(set) var equipCount: Int?
    private(set) var espState: NXESPState = .missing

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var tick = 0
    @ObservationIgnored private var equipReadTracker = NXEquipReadTracker()
    @ObservationIgnored private var charReadTracker = NXCharReadTracker()
    @ObservationIgnored private var equipRevision: NXTableRevision?
    @ObservationIgnored private var charRevision: NXTableRevision?
    @ObservationIgnored private var lastStandaloneProbe = -Double.infinity

    public init() {}

    public func start() {
        guard timer == nil else { return }
        // 首次立即读通道，不等 slowProbe（否则刚创建的 UI 会短暂显示"未连接"）
        pollPanelChannels()
        pollESP()
        schedulePoll()
    }

    // The command-line check has its own ESP reader. Do not start a timer or probe ESP twice.
    package func pollPanelChannels() {
        pollUI()
        pollEquip()
        pollChar()
    }

    private func schedulePoll() {
        func absent(_ state: NXChannelState) -> Bool { state == .unavailable || state == .gone }
        let missing = espState == .missing && absent(uiState) && absent(equipState) && absent(charState)
        let interval: TimeInterval = missing ? 1 : 0.25
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate()
        tick = 0
        let t = Timer(fire: NXClock.nextBoundary(interval), interval: interval, repeats: true) { [weak self] _ in
            self?.poll()
            self?.schedulePoll()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    // The v1 party and equipment headers share the same diagnostic fields.
    // Read them on demand only; a waiting frame has no consumable payload.
    package var pendingChannelDiagnostics: [String] {
        func notReady(_ state: NXChannelState) -> Bool {
            if case .waiting = state { return true }
            if case .initFailed = state { return true }
            return false
        }
        func detail(_ name: String, _ magic: UInt32, _ version: UInt32, _ size: Int) -> String? {
            guard let p = NXShm.map(name: name, minSize: size) else { return nil }
            defer { NXShm.unmap(p, size: size) }
            guard nxU32(p, 0) == magic, nxU32(p, 4) == version, nxU32(p, 8) == size else { return nil }
            let seq = nxU64(p, 32)
            guard seq.isMultiple(of: 2) else { return nil }
            OSMemoryBarrier()
            let pid = nxU32(p, 28)
            let error = nxU32(p, 60)
            let text = UnsafeRawBufferPointer(start: p.advanced(by: 128), count: 256)
            let message = String(decoding: text.prefix { $0 != 0 }, as: UTF8.self)
            OSMemoryBarrier()
            guard seq == nxU64(p, 32), error != 0 else { return nil }
            return "\(name) pid=\(pid) seq=\(seq) error=\(error) detail=\(message.debugDescription)"
        }
        return [
            notReady(charState) ? detail(NXCharProto.name, NXCharProto.magic, NXCharProto.version, NXCharProto.headerSize) : nil,
            notReady(equipState) ? detail(NXEquipProto.name, NXEquipProto.magic, NXEquipProto.version, NXEquipProto.headerSize) : nil
        ].compactMap { $0 }
    }

    deinit { timer?.invalidate() }

    // MARK: 轮询

    private func poll() {
        tick += 1
        let slowProbe = timer?.timeInterval == 1 || tick % 4 == 0

        if espState != .missing || slowProbe { pollESP() }

        if uiState != .unavailable && uiState != .gone {
            pollUI()
        } else if slowProbe {
            pollUI()
        }

        if equipState != .unavailable && equipState != .gone {
            pollEquip()
        } else if slowProbe {
            pollEquip()
        }

        if charState != .unavailable && charState != .gone {
            pollChar()
        } else if slowProbe {
            pollChar()
        }
    }

    // A missing channel is retried every second. Keep that retry invisible to
    // Observation until the state actually changes or stale content is cleared.
    private func pollESP() {
        // The app already polls ESP for the HUD. Only standalone clients need a second mapping.
        let snapshot = Thread.isMainThread
            ? MainActor.assumeIsolated { NXPanelHooks.shared.espStatusSnapshot?() } : nil
        let next: NXESPState
        if let snapshot {
            if snapshot.displayEnabled, snapshot.channelMapped,
               let age = snapshot.heartbeatAgeSeconds, !NXChannelTiming.isGone(age: age),
               let count = snapshot.entityCount {
                next = age > NXChannelTiming.staleAfter ? .stale(count: count) : .ready(count: count)
            } else {
                next = .missing
            }
        } else {
            let now = NXClock.now
            guard now - lastStandaloneProbe >= 0.2 else { return }
            lastStandaloneProbe = now
            next = NXEspProbe.readState()
        }
        if espState != next { espState = next }
    }

    private func pollUI() {
        switch NXUIReader.read() {
        case .frame(let s):
            uiWindows = s.windows
            if uiState != s.state { uiState = s.state }
            if uiDroppedControls != s.droppedControls { uiDroppedControls = s.droppedControls }
            if uiDroppedWindows != s.droppedWindows { uiDroppedWindows = s.droppedWindows }
            // 每秒级变化才写，避免 Observation 每帧都通知（4Hz 读、50Hz 写端）
            let roundedAge = s.dataAge.map { $0.rounded() }
            if uiDataAge.map({ $0.rounded() }) != roundedAge { uiDataAge = s.dataAge }
        case .drop(let st):
            switch st {
            case .invalidFrame:
                break                       // 保留上一帧（撕裂/不可用是瞬态）
            case .ready:
                break
            case .stale, .dataStale:
                if uiState != st { uiState = st }
            case .unavailable, .waiting, .gone, .incompatible, .initFailed:
                if !uiWindows.isEmpty { uiWindows = [] }
                if uiDataAge != nil { uiDataAge = nil }
                if uiState != st { uiState = st }
            }
        }
    }

    private func pollEquip() {
        let result = NXEquipReader.read(reusing: equipItems, revision: equipRevision)
        switch equipReadTracker.update(result) {
        case .frame(let s):
            if equipCount != s.count { equipCount = s.count }
            if equipRevision != s.revision {
                equipItems = s.items
                equipRevision = s.revision
            }
            if equipState != s.state { equipState = s.state }
            if s.generation != equipGeneration {
                // 换代：整份快照作废重读（不做增量合并）
                equipGeneration = s.generation
            }
            if equipDropped != s.dropped { equipDropped = s.dropped }
            if equipAttrErrors != s.attrErrors { equipAttrErrors = s.attrErrors }
            if equipTruncated != s.truncated { equipTruncated = s.truncated }
        case .drop(let st):
            equipRevision = nil
            if equipCount != nil { equipCount = nil }
            switch st {
            case .invalidFrame, .dataStale:
                if equipState != st { equipState = st }
            case .ready:
                break
            case .unavailable, .waiting, .gone, .incompatible, .stale, .initFailed:
                if !equipItems.isEmpty { equipItems = [] }
                if equipDropped != 0 { equipDropped = 0 }
                if equipAttrErrors != 0 { equipAttrErrors = 0 }
                if equipTruncated { equipTruncated = false }
                if equipState != st { equipState = st }
            }
        }
    }

    private func pollChar() {
        let result = NXCharReader.read(reusing: charRecords, revision: charRevision)
        switch charReadTracker.update(result) {
        case .frame(let s):
            if charRevision != s.revision {
                charRecords = s.records
                charRevision = s.revision
            }
            if charState != s.state { charState = s.state }
            if s.generation != charGeneration { charGeneration = s.generation }
            if charDropped != s.dropped { charDropped = s.dropped }
            if charNameErrors != s.nameErrors { charNameErrors = s.nameErrors }
            if charTruncated != s.truncated { charTruncated = s.truncated }
        case .drop(let st):
            charRevision = nil
            switch st {
            case .invalidFrame:
                if charState != st { charState = st }        // 保留上一帧（撕裂是瞬态）
            case .ready:
                break
            case .unavailable, .waiting, .gone, .incompatible, .stale, .dataStale, .initFailed:
                if !charRecords.isEmpty { charRecords = [] }
                if charDropped != 0 { charDropped = 0 }
                if charNameErrors != 0 { charNameErrors = 0 }
                if charTruncated { charTruncated = false }
                if charState != st { charState = st }
            }
        }
    }

    // MARK: 分组（按 plugin_id，顺序稳定排序）

    public var pluginGroups: [NXPluginGroup] {
        var dict: [String: [NXPluginWindow]] = [:]
        for w in uiWindows {
            dict[w.pluginID, default: []].append(w)
        }
        return dict.keys.sorted().map { key in
            let wins = (dict[key] ?? []).sorted { $0.title < $1.title }
            let display = wins.first?.pluginDisplay ?? key
            return NXPluginGroup(id: key, display: display, windows: wins)
        }
    }
}

public struct NXPluginGroup: Identifiable {
    public let id: String
    public let display: String
    public let windows: [NXPluginWindow]
}
