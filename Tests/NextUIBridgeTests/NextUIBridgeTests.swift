// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NextUIBridgeTests.swift — 桥接层最小验证（task-25 验收第 4 条）
//
//  【为什么用测试 target 而不是独立可执行】
//    `DriveState` 是 internal 类型，只有 `@testable import` 的测试 target 能看见。
//    而主 target 是 executableTarget，SwiftPM 不允许它被别人依赖，所以
//    "另起一个可执行程序"这条路走不通。
//
//  【验证什么】
//    1. adapter 读到的是 DriveState 的真实值，不是 NXModel 的 Mock 默认值
//       （Mock: speedLimit=60 / region="新赫兰德"；真实: 120 / "未知区域"）
//    2. `-1` 哨兵 → nil 的语义正确（引擎未连接时 speedKmh 必须为 nil）
//    3. stateRevision 只在字段真的变化时自增
//    4. 限速写操作走后端 20…200 范围（不是 UI 原来的 20…120）
//    5. NXLogTap 能正确解析 dlog 的 `HH:MM:SS [tag] text` 格式
//    6. perceptionModeCapability 如实报告，不假装可用
//
//  ⚠️ 本测试会构造 `DriveState.shared`：其 init 里的 HUD / ESP 浮层都有
//     `NSApp != nil` / 开关默认关 的守卫，在测试进程里不会创建窗口。

import XCTest
import Foundation
@testable import AuroraDrive
@testable import AuroraNextUI
import SwiftUI

@MainActor
final class NextUIBridgeTests: XCTestCase {

    func testESPPanelTogglePersistsWithoutWaitingForPoll() throws {
        let suite = "AuroraDrive.ESPTest.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let overlay = ESPOverlayWindow(defaults: defaults)
        let hooks = NXPanelHooks.shared
        let oldRead = hooks.espStatusSnapshot
        let oldWrite = hooks.setESPDisplayEnabled
        defer {
            hooks.espStatusSnapshot = oldRead
            hooks.setESPDisplayEnabled = oldWrite
        }
        hooks.espStatusSnapshot = { overlay.statusSnapshot() }
        hooks.setESPDisplayEnabled = { overlay.setDisplayEnabled($0) }
        var snapshot: NXESPStatusSnapshot?
        let toggle = hooks.espToggleBinding(snapshot: Binding(get: { snapshot }, set: { snapshot = $0 }))
        XCTAssertTrue(toggle.wrappedValue, "The first render must not wait for the half-second timer")
        for enabled in [false, true, false, true] {
            toggle.wrappedValue = enabled
            XCTAssertEqual(toggle.wrappedValue, enabled)
            XCTAssertEqual(snapshot?.displayEnabled, enabled)
            XCTAssertEqual(defaults.object(forKey: "aurora.esp.displayEnabled") as? Bool, enabled)
            let freshDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            XCTAssertEqual(ESPOverlayWindow(defaults: freshDefaults).statusSnapshot().displayEnabled, enabled)
            snapshot = hooks.espStatusSnapshot?()
            XCTAssertEqual(toggle.wrappedValue, enabled, "Polling should not revert the switch")
            if !enabled {
                XCTAssertEqual(snapshot?.channelMapped, false)
                XCTAssertNil(overlay.collisionObservation)
                XCTAssertEqual(overlay.currentEntityCount, 0)
            }
        }
        XCTAssertFalse(overlay.isInstalled)
    }

    func testESPReadBudget() {
        XCTAssertEqual(AuroraFlags.all.first { $0.key == "AURORA_ESP_REFRESH_HZ" }?.defaultValue, "5")
        XCTAssertGreaterThan(AuroraFlags.espRefreshHz, 0)
        XCTAssertLessThanOrEqual(AuroraFlags.espRefreshHz, 5)
        var gate = ESPRefreshGate()
        let times = (0..<1200).map { Double($0) / 120 }.filter { gate.admit(now: $0) }
        print("ESP 120Hz input, 10s: \(times.count) polls, configured \(AuroraFlags.espRefreshHz)Hz")
        XCTAssertEqual(times.first, 0)
        XCTAssertLessThanOrEqual(times.count, 50)
        if AuroraFlags.espRefreshHz == 5 { XCTAssertGreaterThanOrEqual(times.count, 48) }
        for (prev, current) in zip(times, times.dropFirst()) {
            XCTAssertGreaterThanOrEqual(current - prev, 0.2)
        }
    }

    // MARK: - 1. 读真实值（不是 Mock）

    func testAdapterReadsRealDriveStateNotMock() {
        let adapter = NXDriveSourceAdapter(state: DriveState.shared)

        print("[VERIFY] stateRevision = \(adapter.stateRevision)")
        print("[VERIFY] speedKmh      = \(String(describing: adapter.speedKmh))")
        print("[VERIFY] isDriving     = \(adapter.isDriving)")
        print("[VERIFY] speedLimitKmh = \(adapter.speedLimitKmh)")
        print("[VERIFY] regionName    = \(adapter.regionName)")
        print("[VERIFY] driveMode     = \(adapter.driveMode.rawValue)")
        print("[VERIFY] engineConnected = \(adapter.engineConnected)")
        print("[VERIFY] perceptionModeCapability = \(adapter.perceptionModeCapability)")

        // 起始版本号必须是 0（还没有任何 refresh）。
        XCTAssertEqual(adapter.stateRevision, 0)

        // 真实值与 Mock 默认值不同 —— 这两条是"拿到了真值"的核心证据。
        XCTAssertEqual(adapter.speedLimitKmh, 120.0, accuracy: 0.001,
                       "DriveState.speedLimit 默认 120；若拿到 60 说明读的是 NXModel 的 Mock")
        XCTAssertEqual(adapter.regionName, "未知区域",
                       "未定位时 DriveState.regionLabel 是「未知区域」；Mock 是「新赫兰德」")

        // 驾驶状态初始为 false。
        XCTAssertFalse(adapter.isDriving)

        // 引擎未连接 → EngineClient.isActive == false → speedKmh 读 speedOCR（-1 哨兵）
        // → 适配层必须转成 nil，而不是把 -1 当真实速度显示。
        XCTAssertNil(adapter.speedKmh,
                     "speedKmh 为 -1（未上报）时必须返回 nil，不能返回 -1")
    }

    // MARK: - 2. 版本号只随真实变化自增

    func testStateRevisionIncrementsOnlyOnChange() {
        let state = DriveState.shared
        let adapter = NXDriveSourceAdapter(state: state)

        let baseline = adapter.stateRevision

        // 无变化 → 不自增。
        adapter.refreshRevision()
        XCTAssertEqual(adapter.stateRevision, baseline, "字段没变时不应自增版本号")

        // 改一个进入指纹的字段 → 自增一次。
        let originalLimit = state.speedLimit
        state.speedLimit = originalLimit == 150 ? 151 : 150
        adapter.refreshRevision()
        XCTAssertEqual(adapter.stateRevision, baseline + 1, "限速变化后应自增 1")

        // 再 refresh 一次（值没再变）→ 不再自增。
        adapter.refreshRevision()
        XCTAssertEqual(adapter.stateRevision, baseline + 1, "值未变时不应重复自增")

        state.speedLimit = originalLimit
    }

    // MARK: - 3. 限速写操作使用后端 20…200 范围

    func testSetSpeedLimitUsesBackendRange() {
        let state = DriveState.shared
        let adapter = NXDriveSourceAdapter(state: state)
        let original = state.speedLimit

        adapter.setSpeedLimit(150)
        XCTAssertEqual(state.speedLimit, 150.0, accuracy: 0.001,
                       "150 属于后端合法范围（20…200），必须能设置")

        adapter.setSpeedLimit(250)
        XCTAssertEqual(state.speedLimit, 200.0, accuracy: 0.001,
                       "超上限应被后端 clamp 到 200")

        adapter.setSpeedLimit(10)
        XCTAssertEqual(state.speedLimit, 20.0, accuracy: 0.001,
                       "低于下限应被后端 clamp 到 20")

        state.speedLimit = original
    }

    // MARK: - 4. 日志旁路解析

    func testLogTapParsesDlogFormat() {
        let tap = NXLogTap.shared
        let before = tap.count

        tap.ingest(Data("21:44:09 [V3] infer 4.8ms · 24f · conf 0.91\n".utf8))

        XCTAssertEqual(tap.count, before + 1, "每 ingest 一条应计数 +1")
        guard let entry = tap.recentEntries.last else {
            return XCTFail("ingest 后应有日志条目")
        }
        print("[VERIFY] log entry = time:\(entry.time) tag:\(entry.tag) text:\(entry.text)")
        XCTAssertEqual(entry.time, "21:44:09")
        XCTAssertEqual(entry.tag, "V3")
        XCTAssertEqual(entry.text, "infer 4.8ms · 24f · conf 0.91")

        // 无时间前缀的行也要能兜住，不能丢。
        tap.ingest(Data("bare message without prefix\n".utf8))
        guard let bare = tap.recentEntries.last else {
            return XCTFail("ingest 后应有日志条目")
        }
        XCTAssertEqual(bare.time, "")
        XCTAssertEqual(bare.tag, "LOG")
        XCTAssertEqual(bare.text, "bare message without prefix")
    }

    // MARK: - 5. 感知档能力如实上报

    func testPerceptionCapabilityIsHonest() {
        let adapter = NXDriveSourceAdapter(state: DriveState.shared)

        print("[VERIFY] perceptionModeCapability = \(adapter.perceptionModeCapability)")
        print("[VERIFY] engineConnected = \(adapter.engineConnected)")

        // 测试进程没有连引擎 → 必须报告 blocked（"引擎未连接"），
        // 绝不能报告 available 来假装能切。
        if case .blocked(let reason) = adapter.perceptionModeCapability {
            XCTAssertFalse(reason.isEmpty, "blocked 必须给出可读原因")
        } else {
            XCTFail("引擎未连接时应为 .blocked，实际为 \(adapter.perceptionModeCapability)")
        }
    }
}
