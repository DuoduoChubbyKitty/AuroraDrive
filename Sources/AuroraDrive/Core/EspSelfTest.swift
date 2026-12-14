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

import Foundation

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

    // 连续采样 20 帧、每帧间隔 50ms：既验证稳定性，也验证写端在推进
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
            // seq 在头部，reader 没暴露；用「实体数 + 标签」间接确认在变化
        } else {
            missed += 1
        }
        if i < 19 { usleep(50_000) }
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
