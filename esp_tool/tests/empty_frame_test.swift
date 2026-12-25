// empty_frame_test.swift — 「空 ESP 帧 ⇒ 零矩形」不变量回归测试（无头、不开任何窗口）
//
// 【被测不变量】以下任一条件成立时，画布必须零矩形（模型清空 + HUD 收回 168×46）：
//   ① count=0（有效但为空的帧）
//   ② 帧带 invalid 标记（写端声明本帧坐标不可信）
//   ③ 无通道（shm_open 失败）
//   ④ 心跳过期（age > goneAfter=1.25s，写端已死）
//   ⑤ 用户开关 OFF（displayEnabled=false，经真实 setDisplayEnabled）
//
// 另有三个补充用例：
//   ⑥ 0.75s < age < 1.25s 防闪烁窗口 —— 旧实体**有意**保留（设计内行为，见 5c）
//   ⑦ 4a 旧心跳通道的**第一次** readFrame 就必须 nil（不产生旧实体瞬时绘制）
//   ⑧ G1 文档化缺口 —— 绕过 setDisplayEnabled 直接翻 flag 时，refresh 早退不清模型
//
// 【真实产品类型】EspChannelWriter / EspChannelReader / EspFrame / EspEntity
// （Sources/AuroraDrive/Core/EspIpc.swift）、ESPOverlayModel（ESPOverlayWindow.swift:103-136）、
// ESPOverlayWindow（:206，用例⑥调真实 setDisplayEnabled / refresh / statusSnapshot）。
//
// 【为什么用 RefreshMirror 而不是直接调 ESPOverlayWindow.refresh()】
// refresh() 在 ESPOverlayWindow.swift:428 有 `guard isInstalled` —— 必须先创建
// NSWindow（install / installEmbedded）；而「装窗 + 发一帧有效数据」会把 HUD 展开成
// 全屏（GameHUDWindow.setESPExpanded(true)），踩任务红线「不建全屏浮层窗口」。
// 因此通道/模型层的分支逻辑由 RefreshMirror 逐分支转写 ESPOverlayWindow.swift:417-506
// （产品行号标注在注释里，两处刻意差异见 refresh() 的文档注释）；窗口层
// （168×46 收缩）由代码审计覆盖：GameHUDWindow.setESPExpanded(false) →
// placeWindowCompact（GameHUDWindow.swift:203-222、239-246）。
//
// 【通道隔离】测试只用独立通道名（下方 testChannel / probeChannel / ghost 名），
// 不碰生产通道 /aurora_esp_v1 与自检通道 /aurora_esp_selftest_v1（教训见
// EspIpc.swift:57-68：unlink 错通道会杀掉正在跑的真实写端）。测试结束
// writer.destroy() 清掉全部 shm 对象。
//
// 【用户偏好隔离】用例⑥会写真实 UserDefaults 键 aurora.esp.displayEnabled
// （ESPOverlayWindow.kDisplayEnabledKey，:221）——进入时保存原值、退出时恢复。
//
// 构建（与 esp_tool/tests/run_e2e.sh 同一套手工 swiftc 配方）。与单文件版
// （run_e2e.sh 只编 AnomalyShm.swift）的两点差异：
//   ① 模块侧要装下整个 Sources/NextUI（ESPOverlayWindow 需要 NextPanels.swift 的
//     NXESPStatusSnapshot，而它引用模块内其余类型）—— 多输入文件时
//     `-emit-module -emit-object -o` 会报 "multiple output files"，必须加
//     `-wmo -Onone` 让它变成单前端调用；
//   ② `-disable-sandbox`：ESPOverlayModel 是 @Observable（ESPOverlayWindow.swift:102），
//     宏展开要 spawn swift-plugin-server；在 DSH 会话沙盒里外层 sandbox-exec 被拒
//     （"sandbox_apply: Operation not permitted" / "malformed response"），加此开关
//     绕过（与 swift build --disable-sandbox 同源；普通终端不需要）。
//   WORK=/tmp/esp_eft_build && mkdir -p "$WORK/modulecache"
//   clang -c -O2 -I Sources/ShmBridge/include Sources/ShmBridge/shm_bridge.c -o "$WORK/shm_bridge.o"
//   swiftc -disable-sandbox -swift-version 5 -parse-as-library -wmo -Onone \
//       -emit-module -emit-object -module-name AuroraNextUI -package-name aurora.esp.emptyframe \
//       -module-cache-path "$WORK/modulecache" \
//       -o "$WORK/AuroraNextUI.o" -emit-module-path "$WORK/AuroraNextUI.swiftmodule" \
//       Sources/NextUI/*.swift
//   swiftc -O -disable-sandbox -swift-version 5 -parse-as-library -package-name aurora.esp.emptyframe \
//       -module-cache-path "$WORK/modulecache" -I Sources/ShmBridge/include -I "$WORK" \
//       Sources/AuroraDrive/App/ESPOverlayWindow.swift \
//       Sources/AuroraDrive/App/GameHUDWindow.swift \
//       Sources/AuroraDrive/Core/EspIpc.swift \
//       Sources/AuroraDrive/Core/AuroraFlags.swift \
//       esp_tool/tests/empty_frame_test.swift \
//       "$WORK/AuroraNextUI.o" "$WORK/shm_bridge.o" -o /tmp/esp_empty_frame_test
//   /tmp/esp_empty_frame_test    # 全过退出 0；任一断言失败退出 1

import Foundation
import AuroraNextUI

// ============================================================================
// MARK: - 断言工具（样式对齐 esp_tool/tests/protocol_test.cpp 的 PASS/FAIL 输出）
// ============================================================================

var g_pass = 0
var g_fail = 0

func check(_ condition: Bool, _ name: String, _ detail: String = "") {
    if condition {
        g_pass += 1
        print("  PASS \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    } else {
        g_fail += 1
        print("  FAIL \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    }
}

func section(_ title: String) { print("\n── \(title) ──") }

/// 当前 mach 绝对秒（与产品同一时间基准，见 EspIpc.swift:28-32 的约定）。
func uptimeNow() -> Double { ProcessInfo.processInfo.systemUptime }

/// 每次驱动 mirror.refresh 前等一拍：跨过 30Hz 限频闸门
/// （AuroraFlags.espRefreshHz 默认 30 → 最小间隔 33.3ms；留 80ms 余量）。
func tick() { Thread.sleep(forTimeInterval: 0.08) }

// ============================================================================
// MARK: - RefreshMirror：ESPOverlayWindow.refresh() 的无头转写
// ============================================================================

/// 逐分支转写 ESPOverlayWindow.refresh()（Sources/AuroraDrive/App/ESPOverlayWindow.swift:417-506）。
///
/// 与产品的两处刻意差异（其余分支一一对应，行号标注在注释）：
///   ① 跳过 L428 `guard isInstalled` —— 无头环境无法安全装窗（见文件头说明），
///     本镜像测的是「已安装形态」下 L433 之后的通道/模型决策；
///   ② 独立全屏窗的几何校正分支（L495-505）不适用 —— 镜像只有嵌入形态。
/// 另省略两处纯诊断代码：L453 lastDiag、各处 espLog（不影响绘制语义）。
@MainActor
final class RefreshMirror {

    /// 真实产品模型（ESPOverlayWindow.swift:103-136）。
    let model = ESPOverlayModel()
    /// 真实产品读端（EspIpc.swift:326）。
    let reader: EspChannelReader
    /// 镜像 ESPOverlayWindow.displayEnabled（:217-220；产品版每次现读 UserDefaults）。
    var displayEnabled = true

    /// 镜像 embeddedHost.setESPExpanded(...)（产品调用点 :449/:462/:470/:492）。
    /// true == HUD 展开成主屏尺寸；false == 收回 168×46
    /// （GameHUDWindow.swift:203-222 placeWindowCompact → :57 compactSize）。
    private(set) var espExpanded = false

    private var lastRefresh: Double = 0    // :211
    private var lastFrameAt: Double = 0    // :212
    private var hasFrame = false           // :213
    /// 最近一帧快照（:226，诊断面板用；断言「通道断开时不再引用旧帧」时用到）。
    private(set) var lastFrame: EspFrame?
    /// 碰撞观测（:405；早退/断开分支必须归零，否则 RL 会信一个不存在的观测）。
    private(set) var collisionObservation: Bool? = nil

    init(channelName: String) {
        reader = EspChannelReader(channelName: channelName)
    }

    func refresh(now: Double) {
        // L420-423：开关关 → 零开销早退。注意产品这里【不】清模型 ——
        // 清模型的责任全在 setDisplayEnabled(false)（:266），见 G1 用例。
        guard displayEnabled else {
            collisionObservation = nil
            return
        }
        // L433-435：按 AuroraFlags.espRefreshHz 限频（默认 30Hz）。
        let minGap = AuroraFlags.espRefreshHz > 0 ? 1.0 / AuroraFlags.espRefreshHz : 0
        guard now - lastRefresh >= minGap else { return }
        lastRefresh = now

        // L438-451：通道未挂上（shm_open 失败 / 1s 退避中）→ 清已画帧 + 收窗。
        guard reader.attachIfNeeded(now: now) else {
            if hasFrame {
                model.clear(state: "通道断开")        // L441
                hasFrame = false                       // L442
            }
            if lastFrame != nil { lastFrame = nil }     // L445-448
            espExpanded = false                         // L449 setESPExpanded(false)
            collisionObservation = nil                  // L450
            return
        }

        // L455-478：读一份稳定快照。
        guard let frame = reader.readFrame(now: now) else {
            if !reader.isOpen {                        // L456：读端自行 detach（含 isGone 判死）
                if hasFrame { model.clear(state: "通道断开") }   // L457
                hasFrame = false
                lastFrame = nil
                espExpanded = false                    // L462
                collisionObservation = nil
                return
            }
            // L466-475：撕裂/版本失配 → 保持上一帧不闪；超过 espStaleSeconds 才清。
            if hasFrame, now - lastFrameAt > AuroraFlags.espStaleSeconds {
                model.clear(state: "数据过期")          // L469
                hasFrame = false
                lastFrame = nil
                espExpanded = false                    // L474
            }
            if !hasFrame { collisionObservation = nil } // L477
            return
        }

        // L481-488：成功读到 → 更新模型。count=0 / invalid 帧也走这里 ——
        // readFrame 对这两种情况返回【空实体数组而非 nil】（EspIpc.swift:488-491、
        // 504-546），model.update(空数组) 即清空画布。
        lastFrameAt = now
        hasFrame = true
        lastFrame = frame
        let connection = frame.isReflectionReady ? "反射就绪" : "已连接(反射未就绪)"  // L485
        model.update(entities: frame.entities,
                    state: frame.heartbeatStale ? "数据过期" : connection)             // L486
        collisionObservation = frame.collisionObservation                             // L488

        // L490-494（嵌入形态）：只有确实有框才展开 HUD；无框收回 168×46。
        espExpanded = !frame.entities.isEmpty          // L492
    }
}

// ============================================================================
// MARK: - 测试主体
// ============================================================================

/// 两条样例实体（尺寸远超可见阈值 0.003，ESPOverlayWindow.swift:81-85）。
let sampleEntities: [EspEntity] = [
    EspEntity(x: 0.10, y: 0.20, width: 0.30, height: 0.25,
              red: 1, green: 0.2, blue: 0.2, category: .vehicle, label: "car-01"),
    EspEntity(x: 0.55, y: 0.45, width: 0.25, height: 0.30,
              red: 0.2, green: 0.9, blue: 1, category: .hazard, label: "危险目标"),
]

@MainActor
func runTests() -> Int {
    print("═══ 空 ESP 帧 ⇒ 零矩形 · 不变量回归（empty_frame_test）═══")
    print("产品常量：staleAfter=\(NXChannelTiming.staleAfter) goneAfter=\(NXChannelTiming.goneAfter) "
        + "espStaleSeconds=\(AuroraFlags.espStaleSeconds) refreshHz=\(AuroraFlags.espRefreshHz)")

    // ── 用户偏好隔离：用例⑥要写真实 UserDefaults 键，先存原值、退出恢复 ──
    let defaults = UserDefaults.standard
    let toggleKey = ESPOverlayWindow.kDisplayEnabledKey      // "aurora.esp.displayEnabled"（:221）
    let savedToggle = defaults.object(forKey: toggleKey)
    defer {
        if let savedToggle { defaults.set(savedToggle, forKey: toggleKey) }
        else { defaults.removeObject(forKey: toggleKey) }
    }

    let testChannel = "/aurora_esp_emptyframe_test_v1"
    let writer = EspChannelWriter(channelName: testChannel)
    guard writer.create() else {
        print("FATAL 测试通道创建失败（shm_open/ftruncate/mmap），无法继续")
        return 1
    }
    // 测试结束必须清掉 shm 对象（纪律同 EspSelfTest.swift:79-80），供 Part 3 清理核对。
    defer { writer.destroy() }

    let mirror = RefreshMirror(channelName: testChannel)

    // ════════════════════════════════════════════════════════════════════
    section("0. 正向对照：有效帧 → 2 个实体被画出（后续负例的前提：管线本来能画）")
    tick()
    writer.publish(sampleEntities, flags: EspChannelFlags.reflectionReady, heartbeat: uptimeNow())
    mirror.refresh(now: uptimeNow())
    check(mirror.model.entities.count == 2, "0a 有效帧后 model.entities == 2",
          "实到 \(mirror.model.entities.count)")
    check(mirror.espExpanded, "0b 嵌入 HUD 展开（有框才展开，ESPOverlayWindow.swift:492）")

    // ════════════════════════════════════════════════════════════════════
    section("① count=0（有效但为空）→ 零实体 + 收窗")
    tick()
    writer.publish([], flags: EspChannelFlags.reflectionReady, heartbeat: uptimeNow())
    if let emptyFrame = mirror.reader.readFrame(now: uptimeNow()) {
        check(emptyFrame.entities.isEmpty,
              "①a readFrame 返回空数组（非 nil）— EspIpc.swift:504-546（safeCount=0）",
              "count=\(emptyFrame.entities.count)")
        check(!emptyFrame.isInvalid, "①b 空帧不带 invalid 标记（与条件②语义区分）")
    } else {
        check(false, "①a readFrame 返回 nil（应为非 nil 的空实体帧）")
    }
    tick()
    mirror.refresh(now: uptimeNow())
    check(mirror.model.entities.isEmpty,
          "①c model.entities 清空（model.update(空数组)，ESPOverlayWindow.swift:486）",
          "剩 \(mirror.model.entities.count)")
    check(!mirror.espExpanded, "①d HUD 收回 168×46（setESPExpanded(false)，:492）")

    // ════════════════════════════════════════════════════════════════════
    section("② invalid 标记 → readFrame 返回空实体（非 nil、非旧数据）→ 清空")
    // 前置：重新画上 2 实体（①已清空，负例必须有「可被清掉的东西」）
    tick()
    writer.publish(sampleEntities, flags: EspChannelFlags.reflectionReady, heartbeat: uptimeNow())
    mirror.refresh(now: uptimeNow())
    check(mirror.model.entities.count == 2, "②前置 重新画上 2 实体",
          "实到 \(mirror.model.entities.count)")
    tick()
    writer.publish(sampleEntities, flags: EspChannelFlags.invalid, heartbeat: uptimeNow())
    if let invalidFrame = mirror.reader.readFrame(now: uptimeNow()) {
        check(invalidFrame.isInvalid, "②a 读端看到 invalid 标记（EspIpc.swift:481）")
        check(invalidFrame.entities.isEmpty,
              "②b invalid 帧实体为空 — EspIpc.swift:488-491 返回 entities: []（非 nil、非旧值）；"
              + "写端侧 EspIpc.swift:668-673 同步把 count 写 0",
              "count=\(invalidFrame.entities.count)")
    } else {
        check(false, "②a/②b readFrame 返回 nil（应为非 nil 的空实体帧）")
    }
    tick()
    mirror.refresh(now: uptimeNow())
    check(mirror.model.entities.isEmpty, "②c model.entities 清空", "剩 \(mirror.model.entities.count)")
    check(!mirror.espExpanded, "②d HUD 收回 168×46")

    // ════════════════════════════════════════════════════════════════════
    section("③ 无通道（shm_open 失败）→ 清已画帧 + 收窗")
    tick()
    writer.publish(sampleEntities, flags: EspChannelFlags.reflectionReady, heartbeat: uptimeNow())
    mirror.refresh(now: uptimeNow())
    check(mirror.model.entities.count == 2, "③前置 重新画上 2 实体",
          "实到 \(mirror.model.entities.count)")
    // 模拟「写端干净退出」终态：unlink + 读端判死后 detach。
    // 产品里的完整序列是 isGone(>1.25s) → readFrame 内 detach（EspIpc.swift:476-479）
    // → 下一拍 attachIfNeeded 失败 → 本分支清空（ESPOverlayWindow.swift:438-451）；
    // 那条 isGone 路径由用例④单独覆盖，这里直接落位到它的下一拍。
    writer.destroy()
    mirror.reader.detach()
    tick()
    mirror.refresh(now: uptimeNow())
    check(mirror.model.entities.isEmpty,
          "③a 已画实体被清（model.clear(\"通道断开\")，ESPOverlayWindow.swift:441）",
          "剩 \(mirror.model.entities.count)")
    check(!mirror.espExpanded, "③b HUD 收回（:449）")
    check(!mirror.reader.isOpen, "③c 读端未挂上通道")
    check(mirror.lastFrame == nil, "③d 旧帧引用不再保留（:445-448）")
    // 从未存在过的通道：readFrame 直接 nil（EspIpc.swift:460 的 guard）。
    let ghostReader = EspChannelReader(channelName: "/aurora_esp_emptyframe_ghost_v1")
    check(ghostReader.readFrame(now: uptimeNow()) == nil,
          "③e 无通道 readFrame == nil（调用方据此降级，不画残留）")
    // 重建通道供后续用例；resetBackoff 让下一拍立即重挂
    //（产品里 setDisplayEnabled(true) 同款调用，ESPOverlayWindow.swift:274）。
    guard writer.create() else {
        print("FATAL 重建测试通道失败")
        return 1
    }
    mirror.reader.resetBackoff()

    // ════════════════════════════════════════════════════════════════════
    section("④ 心跳过期（age > goneAfter=\(NXChannelTiming.goneAfter)s）")
    print("  ④a 从未读过的通道 + 5s 前的心跳 → 第一次 readFrame 就必须 nil")
    let probeChannel = "/aurora_esp_emptyframe_probe_v1"
    let probeWriter = EspChannelWriter(channelName: probeChannel)
    guard probeWriter.create() else {
        print("FATAL probe 通道创建失败")
        return 1
    }
    defer { probeWriter.destroy() }
    // 模拟写端 5s 前死亡：最后一帧的心跳冻结在过去（读端只看得见头部心跳，
    // EspIpc.swift:474-475 —— 用的是写端时间戳，不存在「永远新鲜」的漏洞）。
    probeWriter.publish(sampleEntities, flags: EspChannelFlags.reflectionReady,
                        heartbeat: uptimeNow() - 5.0)
    let probeReader = EspChannelReader(channelName: probeChannel)
    check(probeReader.attachIfNeeded(now: uptimeNow()),
          "④a-1 attach 成功（挂载只校验 magic/version/尺寸，不查心跳 — EspIpc.swift:379-428）")
    check(probeReader.readFrame(now: uptimeNow()) == nil,
          "④a-2 首次 readFrame == nil（isGone 立即触发 — EspIpc.swift:476-479，"
          + "不产生旧实体的瞬时绘制）")
    check(!probeReader.isOpen, "④a-3 读端已自行 detach（EspIpc.swift:477）")

    print("  ④b 先有成功帧（已画），再心跳过期 → refresh 清掉已画帧")
    tick()
    writer.publish(sampleEntities, flags: EspChannelFlags.reflectionReady, heartbeat: uptimeNow())
    mirror.refresh(now: uptimeNow())
    check(mirror.model.entities.count == 2, "④b 前置 重新画上 2 实体",
          "实到 \(mirror.model.entities.count)")
    tick()
    writer.publish(sampleEntities, flags: EspChannelFlags.reflectionReady,
                   heartbeat: uptimeNow() - 5.0)
    mirror.refresh(now: uptimeNow())
    check(mirror.model.entities.isEmpty,
          "④b-1 已画的帧被清空（isGone → readFrame nil+detach → model.clear，"
          + "ESPOverlayWindow.swift:456-462 ← EspIpc.swift:476-479）",
          "剩 \(mirror.model.entities.count)")
    check(!mirror.espExpanded, "④b-2 HUD 收回（:462）")
    check(!mirror.reader.isOpen, "④b-3 读端已 detach")
    check(mirror.collisionObservation == nil, "④b-4 碰撞观测归零（:463，防 RL 信旧观测）")

    // ════════════════════════════════════════════════════════════════════
    section("⑤ staleAfter < age < goneAfter 防闪烁窗口 → 旧实体仍返回/仍画（设计内行为）")
    mirror.reader.resetBackoff()
    tick()
    writer.publish(sampleEntities, flags: EspChannelFlags.reflectionReady, heartbeat: uptimeNow())
    mirror.refresh(now: uptimeNow())
    check(mirror.model.entities.count == 2, "⑤前置 重新画上 2 实体",
          "实到 \(mirror.model.entities.count)")
    tick()
    // 取两个阈值的中点（当前 1.0s：> staleAfter=0.75 且 < goneAfter=1.25）。
    let windowAge = (NXChannelTiming.staleAfter + NXChannelTiming.goneAfter) / 2
    writer.publish(sampleEntities, flags: EspChannelFlags.reflectionReady,
                   heartbeat: uptimeNow() - windowAge)
    if let windowFrame = mirror.reader.readFrame(now: uptimeNow()) {
        check(windowFrame.entities.count == 2,
              "⑤a 窗口内帧非 nil 且带旧实体（EspIpc.swift:474-479 只拦 isGone，不拦 stale）",
              "count=\(windowFrame.entities.count)")
        check(windowFrame.heartbeatStale,
              "⑤b heartbeatStale=true（age \(String(format: "%.2f", windowAge))s > staleAfter "
              + "\(NXChannelTiming.staleAfter)s，EspIpc.swift:490/547）")
    } else {
        check(false, "⑤a 窗口内帧不应为 nil（防闪烁窗口的既定行为）")
    }
    tick()
    mirror.refresh(now: uptimeNow())
    check(mirror.model.entities.count == 2,
          "⑤c 旧框仍画（设计内防闪烁：model.update 保留旧实体，状态标「数据过期」，"
          + "ESPOverlayWindow.swift:486）—— 根代理审计问题的可执行证明",
          "实到 \(mirror.model.entities.count)")
    check(mirror.espExpanded, "⑤d HUD 保持展开（:492 entities 非空）—— 窗口内全屏态延续")

    // ════════════════════════════════════════════════════════════════════
    section("⑥ 用户开关 OFF（真实 ESPOverlayWindow.setDisplayEnabled(false)）")
    // 无头构造 ESPOverlayWindow：不 install → 不创建任何窗口
    // （install 需 AURORA_ESP_OVERLAY=1 + NSApp，见 :296-350）。
    let overlay = ESPOverlayWindow()
    // 旁边放一个活通道（新帧在发）——开关关闭后 refresh 必须连它都不碰：
    // 早退分支在 attachIfNeeded 之前（:420 早于 :438）。
    tick()
    writer.publish(sampleEntities, flags: EspChannelFlags.reflectionReady, heartbeat: uptimeNow())

    overlay.setDisplayEnabled(false)      // 真实产品方法（ESPOverlayWindow.swift:262-276）
    let snapshotOff = overlay.statusSnapshot()
    check(snapshotOff.displayEnabled == false, "⑥a 开关状态持久化为 false（:263）")
    check(overlay.currentEntityCount == 0,
          "⑥b 模型为空（model.clear(\"已关闭\") :266 → currentEntityCount :289；"
          + "无头环境无法先画帧，清空语义由 0-⑤ 在模型层覆盖）")
    check(snapshotOff.renderPath == "已关闭", "⑥c 渲染路径 = 已关闭（:255-257）")
    check(snapshotOff.channelMapped == false, "⑥d 读端已 detach（:271，停读）")

    overlay.refresh(now: uptimeNow())    // 真实 refresh：开关关 → 零开销早退（:420-423）
    check(overlay.collisionObservation == nil, "⑥e 早退分支清掉碰撞观测（:421）")
    check(overlay.statusSnapshot().channelMapped == false,
          "⑥f 活通道存在也不重挂（早退在 attachIfNeeded 之前，:420 < :438）")
    overlay.setDisplayEnabled(true)      // 恢复（同时 resetBackoff，:274）
    check(overlay.statusSnapshot().displayEnabled == true, "⑥g 开关状态恢复为 true")

    // ════════════════════════════════════════════════════════════════════
    section("⑧ G1 文档化缺口：绕过 setDisplayEnabled 直接翻 flag → refresh 早退不清模型")
    // 前置：⑤结束时 model 恰好有 2 个实体。直接翻 displayEnabled（模拟外部
    // `defaults write` 或未来新增的直写入口），不经过 setDisplayEnabled。
    check(mirror.model.entities.count == 2, "⑧前置 model 仍有 2 实体（来自⑤）",
          "实到 \(mirror.model.entities.count)")
    mirror.displayEnabled = false
    tick()
    mirror.refresh(now: uptimeNow())
    check(mirror.model.entities.count == 2,
          "G1 旧实体存活于开关早退分支（:420-423 不清模型；清模型唯一入口是 "
          + "setDisplayEnabled :266）—— 现状文档化，非产品缺陷：进程内唯一写 "
          + "flag 的入口是 NextUIBridge.swift:680 → setDisplayEnabled")
    check(mirror.espExpanded, "G2 HUD 保持展开态（同因）")
    mirror.displayEnabled = true

    print("\n═══ empty_frame_test: \(g_pass) passed, \(g_fail) failed ═══")
    return g_fail
}

@main
struct EmptyFrameTestMain {
    static func main() async {
        // exit() 必须放在 runTests 返回之后 —— runTests 内部用 defer 清理
        // （writer.destroy / UserDefaults 恢复），exit 会跳过 defer。
        let failures = await MainActor.run { runTests() }
        exit(failures == 0 ? 0 : 1)
    }
}
