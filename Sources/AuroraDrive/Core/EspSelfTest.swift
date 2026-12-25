// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later

// ============================================================================
//  EspSelfTest.swift — ESP 通道 + 浮层几何自检（--esp-selftest）
//
//  【为什么必须能在「没有游戏、没有 Anomaly」的情况下跑】
//  这条链路的三个组成部分（写端 = 注入游戏的 C++ Runtime，读端 = 本 Swift 进程，
//  浮层 = AppKit 窗口）里，只有后两者能在这台机器上独立验证。如果自检必须先
//  启动游戏，那它永远不会被执行 —— 而 ESP 最典型的故障（坐标上下颠倒、字段
//  错位、seq 撕裂）恰恰都是「不需要游戏就能测出来」的纯逻辑问题。
//
//  本自检覆盖四类，全部基于**可观测行为**，不做源码字符串匹配：
//    A. 布局：手写偏移表自洽（不重叠、不越界、stride 对齐）
//    B. 往返：写端 → 共享内存 → 读端，字段逐一还原（含中文标签截断）
//    C. 坐标：归一化（左上原点）→ 屏幕（左下原点）的翻转
//    D. 降级：无通道时读端必须返回 nil；碰撞三态映射必须正确
//
//  运行：
//    AURORA_UI_LOCAL=1 ./AuroraDriveUI --esp-selftest
// ============================================================================

import AppKit
import AuroraNextUI
import Foundation
import SwiftUI
import QuartzCore

/// Read existing channels only. A live heartbeat alone is not a published frame.
@MainActor
func runAnomalyChannelCheck() -> Bool {
    let panel = NXAnomalyRuntime()
    let reader = EspChannelReader()
    defer { reader.detach() }
    var previous: (pid: Int, seq: UInt64)?
    var advancing = false
    for sample in 1...3 {
        panel.pollPanelChannels()
        print("[\(sample)] party=\(panel.charState) records=\(panel.charRecords.count) " +
              "equipment=\(panel.equipState) items=\(panel.equipItems.count) ui=\(panel.uiState)")
        let now = ProcessInfo.processInfo.systemUptime
        reader.attachIfNeeded(now: now)
        advancing = false
        if let frame = reader.readFrame(now: now),
           let header = reader.channelDiagnostics(now: ProcessInfo.processInfo.systemUptime) {
            let age = String(format: "%.1f", header.heartbeatAge * 1000)
            print("[\(sample)] esp pid=\(header.writerPid) seq=\(header.seq) " +
                  "count=\(frame.entities.count) heartbeat_ms=\(age) invalid=\(frame.isInvalid)")
            if !frame.heartbeatStale && !frame.isInvalid && !frame.entities.isEmpty {
                if let previous {
                    advancing = previous.pid == header.writerPid && header.seq > previous.seq
                }
                previous = (header.writerPid, header.seq)
            }
        } else {
            print("[\(sample)] esp no stable frame (\(reader.debugState))")
        }
        if sample < 3 { Thread.sleep(forTimeInterval: 1.1) }
    }
    for diagnostic in panel.pendingChannelDiagnostics { print(diagnostic) }
    let partyReady = panel.charState == .ready && !panel.charRecords.isEmpty
    let equipmentReady = panel.equipState == .ready
    print("party_ready=\(partyReady) equipment_ready=\(equipmentReady) esp_advancing=\(advancing)")
    return partyReady && equipmentReady && advancing
}

/// ESP 通道自检。返回失败项数（0 = 全过）。
///
/// `@MainActor`：`EspChannelReader` / `EspChannelWriter` / `ESPOverlayModel`
/// 都是主 actor 隔离的，自检必须跑在与生产完全相同的隔离域里。
@MainActor
func runEspSelfTest() -> Int {
    var pass = 0
    var fail = 0
    func ok(_ cond: Bool, _ name: String, _ detail: String = "") {
        if cond { pass += 1; print("  ✓ \(name)\(detail.isEmpty ? "" : " — \(detail)")") }
        else { fail += 1; print("  ✗ \(name)\(detail.isEmpty ? "" : " — \(detail)")") }
    }
    func section(_ t: String) { print("\n── \(t) ──") }

    print("═══ ESP 通道自检（--esp-selftest）═══")

    // 【外部通道只读模式】`AURORA_ESP_READ_EXISTING=1` 时跳过「自己创建通道」，
    // 改为读**别人（测试写端 / Anomaly）已经建好的**通道。
    //
    // 为什么需要这个模式：自检默认流程是 writer.create() → 读 → writer.destroy()，
    // 而 `create()` 内部会 `shm_unlink` —— 如果此时真有写端在跑，通道会被自检
    // 删掉，读端读到的就是刚被清空的内容。验证「外部写端 → 产品读端」时必须绕开
    // 创建流程，用一个**纯消费者**身份去读，才能证明生产路径对真实写端有效。
    if AuroraFlags.espReadExisting {
        return runEspReadExistingPass()
    }

    // ══════════════════════════════════════════════════════════════════
    // A. 布局自洽
    // ══════════════════════════════════════════════════════════════════
    section("A. 共享内存布局自洽")
    if let mismatch = EspChannelLayout.selfCheck() {
        ok(false, "A1 布局自检", mismatch)
    } else {
        ok(true, "A1 布局自检通过（字段不重叠、标签不越界）",
           "total=\(EspChannelLayout.totalSize)B stride=\(EspChannelLayout.entityStride)B")
    }
    ok(EspChannelLayout.totalSize == EspChannelLayout.headerSize
        + EspChannelLayout.maxEntities * EspChannelLayout.entityStride,
       "A2 总大小 = 头 + 槽位×stride")
    ok(EspChannelLayout.entLabelEnd <= EspChannelLayout.entityStride,
       "A3 标签区不越过单条记录",
       "labelEnd=\(EspChannelLayout.entLabelEnd) ≤ stride=\(EspChannelLayout.entityStride)")

    // ══════════════════════════════════════════════════════════════════
    // B. 写 → 读往返
    // ══════════════════════════════════════════════════════════════════
    section("B. 写端 → 共享内存 → 读端 往返")
    let writer = EspChannelWriter()
    guard writer.create() else {
        ok(false, "B0 创建共享内存失败", "shm_open/ftruncate/mmap 任一失败，见日志")
        print("\n═══ 结果：\(pass) 通过 / \(fail) 失败 ═══")
        return fail
    }
    // 自检结束必须清掉 shm 对象，否则 UI 会连到一个「假通道」并一直读到空帧
    defer { writer.destroy() }

    let reader = EspChannelReader(channelName: EspChannelLayout.selfTestName)
    let now = ProcessInfo.processInfo.systemUptime
    ok(reader.attachIfNeeded(now: now), "B1 读端能映射刚创建的通道", reader.debugState)

    // 三条实体：普通载具 / 自车 / 带中文标签的危险目标
    let sample: [EspEntity] = [
        EspEntity(x: 0.10, y: 0.20, width: 0.05, height: 0.08,
                  red: 1, green: 0, blue: 0, alpha: 1, category: .vehicle, label: "car"),
        EspEntity(x: 0.40, y: 0.50, width: 0.02, height: 0.04,
                  red: 0, green: 1, blue: 0, alpha: 0.5, category: .selfVehicle, label: ""),
        EspEntity(x: 0.70, y: 0.10, width: 0.03, height: 0.03,
                  red: 1, green: 1, blue: 0, alpha: 1, category: .hazard, label: "危险目标-测试"),
    ]
    writer.publish(sample, flags: EspChannelFlags.reflectionReady,
                   collision: .hit, heartbeat: now)
    let frame = reader.readFrame(now: now)
    ok(frame != nil, "B2 读端读到了刚发布的一帧")
    if let frame {
        ok(frame.entities.count == sample.count, "B3 实体数量一致",
           "写 \(sample.count) → 读 \(frame.entities.count)")
        ok(frame.collision == .hit, "B4 碰撞三态保留", "读到 \(frame.collision)")
        ok(frame.isReflectionReady, "B5 reflectionReady 标志保留")
        if frame.entities.count == sample.count {
            let back = frame.entities[0]
            ok(abs(back.x - 0.10) < 1e-6 && abs(back.y - 0.20) < 1e-6
               && abs(back.width - 0.05) < 1e-6 && abs(back.height - 0.08) < 1e-6,
               "B6 第一条包围盒逐字段还原")
            ok(back.category == .vehicle && back.label == "car", "B7 类别/标签还原")
            let selfCar = frame.entities[1]
            ok(abs(selfCar.alpha - 0.5) < 0.01, "B8 alpha 半透明还原",
               "写 0.5 → 读 \(selfCar.alpha)")
            let hazard = frame.entities[2]
            ok(hazard.label == "危险目标-测试", "B9 中文标签完整还原（UTF-8 边界）",
               "读到「\(hazard.label)」")
        }
    }

    // B10：超长中文标签必须被**字符边界**截断，不能产生乱码/半个字符
    let longChinese = String(repeating: "测试", count: 30)   // 180 字节 > 40 字节上限
    writer.publish([EspEntity(x: 0, y: 0, width: 0.1, height: 0.1,
                              red: 1, green: 1, blue: 1, label: longChinese)],
                   flags: 0, heartbeat: now)
    let truncated = reader.readFrame(now: now)?.entities.first?.label ?? ""
    ok(!truncated.isEmpty && !truncated.contains("\u{FFFD}"),
       "B10 超长中文标签按字符边界截断，无替换符",
       "\(truncated.utf8.count) 字节：\(truncated)")
    ok(longChinese.hasPrefix(truncated), "B11 截断结果是原串的合法前缀")

    // B12：invalid 标志必须让实体归零（而不是保留上一帧）
    writer.publish(sample, flags: EspChannelFlags.invalid, heartbeat: now)
    let invalidFrame = reader.readFrame(now: now)
    ok(invalidFrame?.entities.isEmpty == true, "B12 invalid 帧不携带实体（浮层会清空）")

    // B13：空帧（count=0）应正常返回空数组而不是 nil
    writer.publish([], flags: EspChannelFlags.reflectionReady, heartbeat: now)
    let emptyFrame = reader.readFrame(now: now)
    ok(emptyFrame != nil && emptyFrame?.entities.isEmpty == true,
       "B13 count=0 返回空数组而非 nil（区分「没数据」与「通道不通」）")

    // B14：NaN / 负尺寸的坏实体必须被丢弃，不能污染 Canvas
    writer.publish([EspEntity(x: .nan, y: 0, width: 0.1, height: 0.1, red: 1, green: 0, blue: 0),
                    EspEntity(x: 0, y: 0, width: -0.1, height: 0.1, red: 1, green: 0, blue: 0),
                    EspEntity(x: 0.1, y: 0.1, width: 0.1, height: 0.1, red: 1, green: 0, blue: 0)],
                   flags: 0, heartbeat: now)
    let saneFrame = reader.readFrame(now: now)
    ok(saneFrame?.entities.count == 1, "B14 非有限/负尺寸实体被丢弃，只留合法那条",
       "读到 \(saneFrame?.entities.count ?? -1) 条")

    // B15：碰撞三态映射
    ok(EspCollisionState.unknown.observation == nil, "B15a unknown → nil（RL 回落推断）")
    ok(EspCollisionState.clear.observation == false, "B15b clear → false（抑制推断）")
    ok(EspCollisionState.hit.observation == true, "B15c hit → true（采信观测）")

    // A cached payload must not freeze either timestamp or freshness.
    let seq = reader.channelDiagnostics(now: now)?.seq
    let repeatFrame = reader.readFrame(now: now + 0.75)
    ok(repeatFrame?.entities == saneFrame?.entities && repeatFrame?.readAtUptime == now + 0.75 &&
       repeatFrame?.heartbeatStale == false, "B16 同代复读更新时刻，0.75s 仍新鲜")
    ok(reader.readFrame(now: now + 0.76)?.heartbeatStale == true &&
       reader.readFrame(now: now + 1.25)?.heartbeatStale == true,
       "B17 同代复读仍会过期，1.25s 未断开")
    ok(reader.readFrame(now: now + 1.26) == nil && !reader.isOpen &&
       reader.channelDiagnostics(now: now + 1.26) == nil, "B18 超时解映射并丢弃诊断缓存")
    writer.publish(sample, flags: 0, heartbeat: now + 1.3)
    reader.resetBackoff()
    ok(reader.attachIfNeeded(now: now + 1.3) && reader.readFrame(now: now + 1.3)?.entities.count == sample.count &&
       reader.channelDiagnostics(now: now + 1.3)?.seq != seq, "B19 重连获得新一代帧")

    // 【冻结回归】真实写端（Anomaly esp_writer）有独立心跳线程：发布停止时
    // heartbeat 仍被刷新，只有 seq 停止前进。构造这个形态验证读端能识别
    // 「通道活着但数据冻结」，而不是把最后一帧永远当健康帧复用。
    writer.refreshHeartbeat(now + 2.06)
    let frozen = reader.readFrame(now: now + 2.06)
    ok(frozen?.heartbeatStale == false && frozen?.generationStale == true &&
       frozen?.entities.count == sample.count,
       "B20 心跳仍新鲜但世代冻结 → generationStale（浮层清空判据）")
    writer.publish(sample, flags: 0, heartbeat: now + 2.1)
    ok(reader.readFrame(now: now + 2.1)?.generationStale == false,
       "B21 新世代发布后解除冻结标记")

    // ══════════════════════════════════════════════════════════════════
    // C. 坐标转换
    // ══════════════════════════════════════════════════════════════════
    section("C. 归一化（左上原点）→ 屏幕（左下原点）")
    let screen = CGSize(width: 1920, height: 1080)

    // C1：占满全屏的框 → 应该正好是整块屏
    let full = ESPOverlayGeometry.screenRect(
        for: EspEntity(x: 0, y: 0, width: 1, height: 1, red: 1, green: 1, blue: 1),
        in: screen)
    ok(full == CGRect(x: 0, y: 0, width: 1920, height: 1080),
       "C1 全屏框映射为整屏矩形", "\(full)")

    // C2：屏幕**顶部**（normY=0）在 macOS 坐标里应是 y 大的那一侧
    let top = ESPOverlayGeometry.screenRect(
        for: EspEntity(x: 0, y: 0, width: 0.5, height: 0.1, red: 1, green: 1, blue: 1),
        in: screen)
    ok(abs(top.maxY - 1080) < 1e-6, "C2 归一化顶部贴屏幕顶边（y 翻转正确）",
       "maxY=\(top.maxY) 应为 1080")

    // C3：屏幕**底部**（normY=0.9, h=0.1）应贴 y=0
    let bottom = ESPOverlayGeometry.screenRect(
        for: EspEntity(x: 0, y: 0.9, width: 0.5, height: 0.1, red: 1, green: 1, blue: 1),
        in: screen)
    ok(abs(bottom.minY) < 1e-6, "C3 归一化底部贴屏幕底边", "minY=\(bottom.minY) 应为 0")

    // C4：x 方向不翻转（左还是左）
    let left = ESPOverlayGeometry.screenRect(
        for: EspEntity(x: 0.25, y: 0.5, width: 0.1, height: 0.1, red: 1, green: 1, blue: 1),
        in: screen)
    ok(abs(left.minX - 480) < 1e-6, "C4 x 方向不做翻转", "minX=\(left.minX) 应为 480")

    // C5：过小的框不画
    ok(!ESPOverlayGeometry.isVisible(
        entity: EspEntity(x: 0, y: 0, width: 0.001, height: 0.001, red: 1, green: 1, blue: 1)),
       "C5 过小框不参与绘制（避免噪点线）")
    ok(ESPOverlayGeometry.isVisible(
        entity: EspEntity(x: 0, y: 0, width: 0.05, height: 0.05, red: 1, green: 1, blue: 1)),
       "C6 正常大小框参与绘制")

    // ══════════════════════════════════════════════════════════════════
    // D. 降级行为
    // ══════════════════════════════════════════════════════════════════
    section("D. 降级：没有通道时必须安静地返回 nil")
    reader.detach()
    ok(!reader.isOpen, "D1 detach 后 isOpen=false")
    ok(reader.readFrame(now: now) == nil, "D2 未映射时 readFrame 返回 nil（调用方据此降级，不画残留）")

    // D3：模型层「先比后写」——相同内容重复 update 不应增加 revision
    let model = ESPOverlayModel()
    let one = [EspEntity(x: 0.1, y: 0.1, width: 0.1, height: 0.1, red: 1, green: 0, blue: 0)]
    model.update(entities: one, state: "测试")
    let rev1 = model.revision
    model.update(entities: one, state: "测试")
    ok(model.revision == rev1, "D3 相同数据重复 update 不增加 revision（避免白刷 Canvas）",
       "rev=\(model.revision)")
    model.update(entities: [], state: "测试")
    ok(model.revision == rev1 + 1, "D4 数据变化时 revision 恰好 +1")

    // D5：默认开关必须是关的（红线：全屏尺寸窗口不默认创建）。
    //     断言的是「环境变量未设时的**默认值**」—— 直接查自描述表，而不是
    //     查 `espOverlay` 的运行值：自检可能被用户带着 `AURORA_ESP_OVERLAY=1` 跑，
    //     那样查运行值就永远为真，等于没断言。
    let overlaySpec = AuroraFlags.all.first { $0.key == "AURORA_ESP_OVERLAY" }
    ok(overlaySpec != nil, "D5 AURORA_ESP_OVERLAY 已登记进 --flags-help 全表")
    ok(overlaySpec?.defaultValue == "0",
       "D6 ESP 浮层默认关（红线：不默认创建全屏尺寸窗口）",
       "default=\(overlaySpec?.defaultValue ?? "缺失")")

    // ══════════════════════════════════════════════════════════════════
    // E. 冻结回归：位置变化 → revision → Canvas 重绘
    //    （2026-12-23 实测症状：通道 seq 前进、count 恒定，但框停在初始位置
    //     不跟角色。这组测试逐环验证「位置变了 → 模型感知 → 视图重画」。）
    // ══════════════════════════════════════════════════════════════════
    section("E. 冻结回归：位置变化 → revision → Canvas 重绘")

    // E1：模型层——只有位置（x/y）变化、数量/颜色/标签全相同，revision 也必须 +1。
    //     直接对应「角色移动 → 框要跟着动」：Equatable 是编译器合成的逐字段比较，
    //     位置变了数组就不等。若这里失败，Canvas 不重绘是模型层先比后写挡掉的。
    let posA = [EspEntity(x: 0.10, y: 0.10, width: 0.05, height: 0.08,
                          red: 0, green: 1, blue: 1, category: .selfVehicle, label: "SELF")]
    let posB = [EspEntity(x: 0.30, y: 0.45, width: 0.05, height: 0.08,
                          red: 0, green: 1, blue: 1, category: .selfVehicle, label: "SELF")]
    let moveModel = ESPOverlayModel()
    moveModel.update(entities: posA, state: "测试")
    let moveRev1 = moveModel.revision
    moveModel.update(entities: posA, state: "测试")
    ok(moveModel.revision == moveRev1, "E1a 数据完全相同 → revision 不变（先比后写）")
    moveModel.update(entities: posB, state: "测试")
    ok(moveModel.revision == moveRev1 + 1, "E1b 仅位置变化 → revision +1",
       "rev \(moveRev1) → \(moveModel.revision)")

    // E2：全链路——写端发布 A → 共享内存 → 读端 → 模型；再发布 B（仅坐标不同），
    //     读端必须解码出新坐标且模型 revision 再 +1。这条覆盖「写端在推进 seq、
    //     但读端可能拿旧帧」的整条读链路。
    reader.resetBackoff()
    ok(reader.attachIfNeeded(now: now + 3.0), "E2a 读端重连自检通道", reader.debugState)
    let followModel = ESPOverlayModel()
    writer.publish(posA, flags: EspChannelFlags.reflectionReady, heartbeat: now + 3.0)
    let frameA = reader.readFrame(now: now + 3.0)
    ok(frameA != nil, "E2b 读到位置 A 的帧")
    followModel.update(entities: frameA?.entities ?? [], state: "测试")
    let followRev1 = followModel.revision
    writer.publish(posB, flags: EspChannelFlags.reflectionReady, heartbeat: now + 3.1)
    let frameB = reader.readFrame(now: now + 3.1)
    ok(frameB != nil, "E2c 读到位置 B 的帧")
    followModel.update(entities: frameB?.entities ?? [], state: "测试")
    let movedX = frameB?.entities.first?.x ?? -1
    ok(abs(movedX - 0.30) < 1e-6, "E2d 新帧实体坐标已变为 B",
       "x=\(movedX)（应 0.30）")
    ok(followModel.revision == followRev1 + 1, "E2e 位置变化穿透读链路 → revision +1",
       "rev \(followRev1) → \(followModel.revision)")

    // E3：渲染层——生产同款 NSHostingView + ESPOverlayCanvas 离屏出图对比。
    //     观察链（@Observable revision → body 重算 → Canvas 闭包重画）只有
    //     真出图才能验证：空模型、位置 A、位置 B 三张图必须两两不同。
    //     若 A/B 两图相同 = 位置变化没有触发重绘（渲染层 bug，正是冻结症状）。
    let renderModel = ESPOverlayModel()
    let host = NSHostingView(rootView: ESPOverlayCanvas(model: renderModel)
        .ignoresSafeArea()
        .allowsHitTesting(false))
    host.frame = NSRect(x: 0, y: 0, width: 160, height: 120)
    func drainMainRunLoop(_ seconds: Double) {
        let limit = Date().addingTimeInterval(seconds)
        while Date() < limit {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }
    func espRenderSnapshotPDF() -> Data {
        // dataWithPDF 强制视图走一次完整绘制（不依赖窗口上屏），
        // SwiftUI 的 body 重算先靠 runloop 泵一拍落地。
        drainMainRunLoop(0.15)
        return host.dataWithPDF(inside: host.bounds)
    }
    let emptyPDF = espRenderSnapshotPDF()
    renderModel.update(entities: posA, state: "测试")
    let renderPDF1 = espRenderSnapshotPDF()
    renderModel.update(entities: posB, state: "测试")
    let renderPDF2 = espRenderSnapshotPDF()
    ok(!emptyPDF.isEmpty && emptyPDF != renderPDF1,
       "E3a 空模型与位置 A 出图不同（离屏渲染管线真实出图）",
       "\(emptyPDF.count)B vs \(renderPDF1.count)B")
    ok(renderPDF1 != renderPDF2,
       "E3b 位置 A→B 之后 Canvas 出图改变（观察链真实触发重绘）",
       "\(renderPDF1.count)B vs \(renderPDF2.count)B")

    // E3c/E3d：**自然重绘**（不走 dataWithPDF 的强制完整绘制）。
    //
    // ⚠️【教训 2026-12-25】旧版只有 E3a/E3b，而 dataWithPDF 会强制整树绘制，
    //    把「revision 登记了观察、body 也重算了，但新建的 Canvas 与上一帧被判
    //    相等 → 绘制闭包 0 次调用、像素停在首帧」的冻结掩盖成了绿灯。
    //    这里改走 NSHostingView 自己的缓存显示路径（与窗口上屏同一套）：
    //    清空 → 重新喂 A → 移到 B，像素必须真的跟着变；若 `ESPOverlayCanvas.body`
    //    不把 revision 带进 `.id`，这几帧恒为 0 像素（已用合成数据复现）。
    func espNaturalFrame() -> (count: Int, minX: Int) {
        drainMainRunLoop(0.15)
        let w = 160, h = 120
        guard let bmp = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return (0, -1)
        }
        bmp.setFillColor(gray: 0.1, alpha: 1)
        bmp.fill(CGRect(x: 0, y: 0, width: w, height: h))
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            if let img = rep.cgImage {
                bmp.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        let p = bmp.data!.assumingMemoryBound(to: UInt8.self)
        var count = 0, minX = w
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                if p[i+1] > 120 && p[i+2] > 120 && p[i] < 80 {
                    count += 1
                    if x < minX { minX = x }
                }
            }
        }
        return (count, count == 0 ? -1 : minX)
    }
    let naturalB1 = espNaturalFrame()
    renderModel.clear(state: "测试")
    let naturalCleared = espNaturalFrame()
    renderModel.update(entities: posA, state: "测试")
    let naturalA = espNaturalFrame()
    renderModel.update(entities: posB, state: "测试")
    let naturalB2 = espNaturalFrame()
    ok(naturalB1.count > 0 && naturalA.count > 0 && naturalB2.count > 0,
       "E3c 自然重绘：清空后重新喂数据，Canvas 绘制闭包真的被调用（不只是 body 重算）",
       "B=\(naturalB1.count)px, 清空后喂A=\(naturalA.count)px, 再B=\(naturalB2.count)px")
    ok(naturalCleared.count == 0 && naturalA.minX != naturalB2.minX && naturalA.count > 0,
       "E3d 自然重绘：A→B 框的像素位置真的移动、清空后归零",
       "清空=\(naturalCleared.count)px, minX A=\(naturalA.minX) B=\(naturalB2.minX)")

    print("\n═══ 结果：\(pass) 通过 / \(fail) 失败 ═══")
    return fail
}
// ============================================================================
// MARK: - 外部通道只读探针（AURORA_ESP_READ_EXISTING=1）
// ============================================================================

/// 读**已经存在**的 ESP 通道，验证「外部写端 → 产品读端」这条真实链路。
///
/// 与默认自检的区别：完全不创建、不销毁共享内存，纯消费者身份。这样才能
/// 在测试写端（或 Anomaly）正在运行时验证，而不会把对方的通道删掉。
///
/// 判据（任一失败即说明链路有问题）：
///   · 通道能映射（magic/version/stride 全对）
///   · 连续 N 帧都能读到，且 seq 单调递增（写端确实在推进）
///   · 实体数量 > 0，包围盒在 [0,1] 合理范围，标签非空
///   · 心跳在刷新（写端还活着）
@MainActor
private func runEspReadExistingPass() -> Int {
    var pass = 0
    var fail = 0
    func ok(_ cond: Bool, _ name: String, _ detail: String = "") {
        if cond { pass += 1; print("  ✓ \(name)\(detail.isEmpty ? "" : " — \(detail)")") }
        else { fail += 1; print("  ✗ \(name)\(detail.isEmpty ? "" : " — \(detail)")") }
    }

    print("── 外部通道只读探针（不自建通道）──")
    let reader = EspChannelReader()
    let t0 = ProcessInfo.processInfo.systemUptime
    guard reader.attachIfNeeded(now: t0) else {
        ok(false, "R1 能映射外部 ESP 通道", reader.debugState + "（写端没跑？）")
        print("\n═══ 结果：\(pass) 通过 / \(fail) 失败 ═══")
        return fail
    }
    ok(true, "R1 已映射外部通道", reader.debugState)

    // 外部只读检查同样遵守读取上限。写端可以更慢，允许连续读到同一代。
    var observedCounts: [Int] = []
    var observedSeqs: [UInt64] = []
    var sampleLabels: [String] = []
    var firstFrameEntities: [EspEntity] = []
    var collisionStates: Set<UInt32> = []
    var missed = 0
    for i in 0..<20 {
        let now = ProcessInfo.processInfo.systemUptime
        if let frame = reader.readFrame(now: now) {
            observedCounts.append(frame.entities.count)
            if firstFrameEntities.isEmpty { firstFrameEntities = frame.entities }
            collisionStates.insert(frame.collision.rawValue)
            for e in frame.entities where !e.label.isEmpty {
                if sampleLabels.count < 3 { sampleLabels.append(e.label) }
            }
            if let header = reader.channelDiagnostics(now: now) { observedSeqs.append(header.seq) }
        } else {
            missed += 1
        }
        if i < 19 { Thread.sleep(forTimeInterval: 1 / AuroraFlags.espRefreshHz) }
    }
    ok(missed == 0, "R2 连续 20 次读取全部成功", "失败 \(missed) 次")
    ok(observedCounts.allSatisfy { $0 > 0 }, "R3 每帧实体数都 > 0",
       "实到 \(observedCounts.min() ?? 0)~\(observedCounts.max() ?? 0) 条")

    // 包围盒合理性：归一化坐标必须落在 [-0.2, 1.2]（允许轻微越界，超出即坐标错）
    let outOfRange = firstFrameEntities.filter {
        !($0.x > -0.2 && $0.x < 1.2 && $0.y > -0.2 && $0.y < 1.2
          && $0.width > 0 && $0.width < 1.5 && $0.height > 0 && $0.height < 1.5)
    }
    ok(outOfRange.isEmpty, "R4 所有包围盒坐标在合理范围",
       "越界 \(outOfRange.count) 条")

    ok(!sampleLabels.isEmpty, "R5 实体带标签（中文/英文均可）", "样例：\(sampleLabels)")
    ok(!firstFrameEntities.isEmpty, "R6 至少读到一条实体，可交给浮层绘制")
    ok(observedSeqs.count == 20 && observedSeqs.first != observedSeqs.last &&
       zip(observedSeqs, observedSeqs.dropFirst()).allSatisfy { $0 <= $1 },
       "R7 写端 seq 前进且不倒退")

    // 打印前几条，便于人工核对（这是「读到的确实是我写的那几条」的直接证据）
    for (i, e) in firstFrameEntities.prefix(5).enumerated() {
        let cat = e.category
        print(String(format: "     [%d] (%.3f, %.3f) %.3fx%.3f cat=%d label=%@",
                     i, e.x, e.y, e.width, e.height, cat.rawValue, e.label))
    }

    reader.detach()
    print("\n═══ 结果：\(pass) 通过 / \(fail) 失败 ═══")
    return fail
}
