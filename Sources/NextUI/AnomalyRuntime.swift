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
    private var equipReadTracker = NXEquipReadTracker()
    private var charReadTracker = NXCharReadTracker()

    public init() {}

    public func start() {
        guard timer == nil else { return }
        // 首次立即读通道，不等 slowProbe（否则刚创建的 UI 会短暂显示"未连接"）
        pollUI()
        pollEquip()
        pollChar()
        pollESP()
        schedulePoll()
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
        let next = NXEspProbe.readState()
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
            case .unavailable, .waiting, .gone, .incompatible:
                if !uiWindows.isEmpty { uiWindows = [] }
                if uiDataAge != nil { uiDataAge = nil }
                if uiState != st { uiState = st }
            }
        }
    }

    private func pollEquip() {
        switch equipReadTracker.update(NXEquipReader.read()) {
        case .frame(let s):
            if equipCount != s.count { equipCount = s.count }
            equipItems = s.items
            if equipState != s.state { equipState = s.state }
            if s.generation != equipGeneration {
                // 换代：整份快照作废重读（不做增量合并）
                equipGeneration = s.generation
            }
            if equipDropped != s.dropped { equipDropped = s.dropped }
            if equipAttrErrors != s.attrErrors { equipAttrErrors = s.attrErrors }
            if equipTruncated != s.truncated { equipTruncated = s.truncated }
        case .drop(let st):
            if equipCount != nil { equipCount = nil }
            switch st {
            case .invalidFrame, .dataStale:
                if equipState != st { equipState = st }
            case .ready:
                break
            case .unavailable, .waiting, .gone, .incompatible, .stale:
                if !equipItems.isEmpty { equipItems = [] }
                if equipDropped != 0 { equipDropped = 0 }
                if equipAttrErrors != 0 { equipAttrErrors = 0 }
                if equipTruncated { equipTruncated = false }
                if equipState != st { equipState = st }
            }
        }
    }

    private func pollChar() {
        switch charReadTracker.update(NXCharReader.read()) {
        case .frame(let s):
            charRecords = s.records
            if charState != s.state { charState = s.state }
            if s.generation != charGeneration { charGeneration = s.generation }
            if charDropped != s.dropped { charDropped = s.dropped }
            if charNameErrors != s.nameErrors { charNameErrors = s.nameErrors }
            if charTruncated != s.truncated { charTruncated = s.truncated }
        case .drop(let st):
            switch st {
            case .invalidFrame:
                if charState != st { charState = st }        // 保留上一帧（撕裂是瞬态）
            case .ready:
                break
            case .unavailable, .waiting, .gone, .incompatible, .stale, .dataStale:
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
