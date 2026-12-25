// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later

// ============================================================================
//  ESPOverlayWindow.swift — 游戏画面上的实时框框（ESP 浮层）
//
//  【本文件要解决的问题】
//  用户的核心需求：「在游戏画面上实时显示框框」，而且反复强调**画在游戏屏幕上，
//  不是画在 AuroraDrive 的预览框里**。所以这不是一个 SwiftUI 视图，而是一个
//  **独立的全屏透明窗口**，压在游戏窗口之上。
//
//  【为什么复用 GameHUDWindow 的机制，而不是另造一套】
//  `App/GameHUDWindow.swift` 已经把「窗口能盖在全屏游戏上」这件事摸透了：
//    · `level = .screenSaver`        —— 压过游戏的全屏窗口
//    · `.fullScreenAuxiliary`        —— 跟着游戏进入全屏 Space（否则全屏即消失）
//    · `ignoresMouseEvents = true`   —— 绝不拦截游戏操作
//    · `CGDisplayBounds(CGMainDisplayID())` 定位 —— 不受 app 激活状态影响
//  这四条任何一条写错，浮层就是「看不见」或「挡住游戏」。本文件照抄它们，
//  只在「内容」上做文章：GameHUDWindow 放的是一个 NSTextField，这里放
//  `NSHostingView` 包一层 SwiftUI Canvas。
//
//  【⚠️ 硬红线：绝不创建不透明/全屏黑遮罩】
//  项目有过一次事故 —— 用一个 layer=125 的全屏不透明黑窗盖住用户两块屏幕，
//  造成实际损失。所以本文件的窗口必须同时满足：
//    ① `isOpaque = false`
//    ② `backgroundColor = .clear`（**不是** 半透明黑 —— 那是 HUD 的写法，
//        HUD 只有 168×46 一小块，本窗口是整屏尺寸，铺黑底等于遮蔽屏幕）
//    ③ `ignoresMouseEvents = true`
//    ④ 只在 `AuroraFlags.espOverlay == 1` 时才创建（默认关，见开关注释）
//  四条缺一不可。任何人想改这里，先读这一段。
//
//  【为什么用 NSHostingView + Canvas，而不是自定义 NSView.draw】
//  ① 项目里所有 SwiftUI 绘制都是 Canvas（`MinimapGuideOverlay` /
//     `MaskOverlay` 等），新写一套 NSView 绘制会引入第二种坐标约定；
//  ② Canvas 的 `context.stroke(Path)` 对「几十个矩形」的开销可忽略，
//     且天然支持圆角/虚线/文字，不需要自己处理 CGContext 状态。
//  ③ 关键：**增量刷新**靠的是「只更新 @Observable 里的数组 + 只重绘 Canvas」，
//     而不是重建整个窗口/视图树（见 `ESPOverlayModel.frames` 的注释）。
//
//  【坐标转换】
//  写端（Anomaly/UE5）给的是**视口内归一化坐标**，原点左上、y 向下；
//  macOS 屏幕坐标原点左下、y 向上。转换只有一处，见
//  `ESPOverlayGeometry.screenRect` —— 所有绘制必须走它，不要在别处手写转换。
// ============================================================================

import SwiftUI
import AppKit
import AuroraNextUI

// ============================================================================
// MARK: - 坐标几何
// ============================================================================

/// 归一化视口坐标 → 屏幕坐标的唯一转换点。
///
/// 为什么单独抽出来：坐标翻转是这类浮层**最常见**的错误来源（框上下颠倒、
/// 整体偏移一个屏幕高度），而且它错了以后「看起来只是位置不对」，
/// 很容易被当成「数据不准」去排查上游。集中到一处 + 自检断言，
/// 让这类错误在 `--esp-selftest` 里立刻暴露。
enum ESPOverlayGeometry {

    /// 把一条归一化实体转成窗口内坐标（窗口原点左下，尺寸为屏幕点尺寸）。
    ///
    /// - Parameters:
    ///   - entity: 归一化包围盒（左上原点，y 向下，范围 [0,1]）
    ///   - size: 窗口尺寸（点）
    /// - Returns: 窗口内矩形（原点左下，y 向上）。越界部分会被 SwiftUI 自动裁掉。
    static func screenRect(for entity: EspEntity, in size: CGSize) -> CGRect {
        // ① 归一化 → 窗口像素（左上原点）
        let px = entity.x * size.width
        let py = entity.y * size.height
        let pw = entity.width * size.width
        let ph = entity.height * size.height
        // ② y 翻转：左上原点 → 左下原点
        //    左上原点的 top=py，对应左下原点的 y = size.height - py - ph
        let flippedY = size.height - py - ph
        return CGRect(x: px, y: flippedY, width: pw, height: ph)
    }

    /// 是否值得画（太小/太扁的框在屏幕上就是一条噪点线，画了反而干扰视线）。
    static func isVisible(entity: EspEntity) -> Bool {
        guard entity.width > 0, entity.height > 0 else { return false }
        // 宽或高小于 0.3% 屏幕的框：在 4K 屏上约 12px，再小就没有识别价值
        return entity.width >= 0.003 && entity.height >= 0.003
    }
}

// ============================================================================
// MARK: - 数据模型（@Observable，只驱动 Canvas 重绘）
// ============================================================================

/// 浮层的数据源。
///
/// 【性能关键：为什么不把 entities 塞进 DriveState】
/// `DriveState` 是 `@Observable` 的巨型状态对象，任何字段变化都会让**整个
/// 主窗口的视图树**重新求值。ESP 更新不应触发主窗口重算。
/// 这里用一个**独立的小 @Observable 对象**，只有它自己的 `revision` 变化，
/// 而唯一读它的视图是浮层里那个 Canvas —— 重绘范围被限制在浮层内。
@MainActor
@Observable
final class ESPOverlayModel {

    /// 当前要画的实体（归一化坐标）。
    ///
    /// 【为什么用 revision 而不是直接观察 entities】
    /// `entities` 是数组，频繁赋新值会让 SwiftUI 每帧比较整个数组。
    /// 用 `revision: UInt64` 单调递增做「有变化」的信号，Canvas 只依赖
    /// revision，成本是 O(1) 的整数比较；数组本身是普通存储属性，
    /// 绘制时直接读（同一次主线程 tick 内不会变）。
    private(set) var revision: UInt64 = 0
    @ObservationIgnored private(set) var entities: [EspEntity] = []

    /// 通道健康状态（用于诊断显示，不影响绘制）
    private(set) var channelState: String = "未连接"

    /// 更新一帧。
    ///
    /// **先比后写**（项目通用约定）：内容没变就不动 revision，
    /// 避免「游戏暂停但通道还在发同样数据」时白刷 Canvas。
    func update(entities newEntities: [EspEntity], state: String) {
        if channelState != state { channelState = state }
        guard newEntities != entities else { return }
        entities = newEntities
        revision &+= 1
    }

    /// 清空（通道断开 / 数据过期 / 游戏退出）。
    func clear(state: String) {
        if channelState != state { channelState = state }
        guard !entities.isEmpty else { return }
        entities = []
        revision &+= 1
    }
}

// ============================================================================
// MARK: - 绘制视图（Canvas）
// ============================================================================

/// 浮层的唯一内容：一块铺满窗口的透明 Canvas，画所有框。
///
/// 【为什么整个视图树只有一个 Canvas】
/// 每条实体画成独立 SwiftUI 视图（ForEach + Rectangle）会在实体数上产生
/// N 个视图标识和 N 次布局 —— 30Hz 下这是纯浪费。Canvas 一个视图、一次
/// 绘制回调里画完所有框，实体数只影响绘制循环次数，不影响视图树规模。
struct ESPOverlayCanvas: View {

    /// 数据源。用 `@Bindable` 只为观察 `revision`。
    var model: ESPOverlayModel

    var body: some View {
        // revision 在这里被读取 → SwiftUI 建立观察依赖，值变化时 body 会重算。
        //
        // ⚠️【为什么还必须把它带进 .id】SwiftUI 比较重新产出的视图值时，不看
        //    Canvas 绘制闭包的内容：body 重算后新建的 Canvas 与上一帧被判相等，
        //    重绘被跳过、闭包一次都不再调用（合成数据实测：body 每次重算 1 次，
        //    draw 闭包 0 次，面板永远停在第一帧的框）。把 revision 作为视图身份
        //    附带进去，身份值一变 SwiftUI 才会重建并重绘该画布。
        let revision = model.revision
        Canvas { context, size in
            // 每次重绘时取**快照**：绘制过程中数据被替换也不会画出一半新一半旧
            let entities = model.entities
            for entity in entities where ESPOverlayGeometry.isVisible(entity: entity) {
                draw(entity: entity, in: &context, size: size)
            }
        }
        // 双保险：即使窗口 ignoresMouseEvents 因某种原因失效，视图也不能吃事件
        .allowsHitTesting(false)
        .id(revision)
    }

    /// 画一个框 + 它的标签。
    private func draw(entity: EspEntity, in context: inout GraphicsContext, size: CGSize) {
        let rect = ESPOverlayGeometry.screenRect(for: entity, in: size)
        let color = Color(.sRGB, red: entity.red, green: entity.green,
                          blue: entity.blue, opacity: entity.alpha)

        // 自车用更粗的线（一眼区分「我」和「别人」）
        let lineWidth: CGFloat = entity.category == .selfVehicle ? 2.5 : 1.5
        // 危险目标加一圈外发光：画两遍（外粗内细）是最便宜的"描边"做法，
        // 不需要 shadow 滤镜（Canvas 的滤镜在 30Hz 下开销量不可忽略）
        if entity.category == .hazard {
            context.stroke(Path(rect),
                           with: .color(color.opacity(0.35)),
                           style: StrokeStyle(lineWidth: lineWidth + 3, lineCap: .round))
        }
        context.stroke(Path(rect),
                       with: .color(color),
                       style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))

        guard !entity.label.isEmpty else { return }
        // 标签画在框的上方外侧；框顶贴到屏幕顶部时改画到框内，避免被裁掉
        let labelText = Text(entity.label)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(color)
        let labelY = rect.maxY + 2 <= size.height ? rect.maxY + 2 : rect.minY + 2
        context.draw(labelText, at: CGPoint(x: rect.minX, y: labelY), anchor: .bottomLeading)
    }
}

// ============================================================================
// MARK: - 浮层窗口
// ============================================================================

/// A toggle must not reset this clock: repeated off/on events still share one read budget.
struct ESPRefreshGate {
    private var last = -Double.infinity

    mutating func admit(now: Double) -> Bool {
        guard now - last >= 1 / AuroraFlags.espRefreshHz else { return false }
        last = now
        return true
    }
}

/// ESP 浮层窗口管理器（生命周期、窗口层级、数据拉取）。
///
/// 与 `GameHUDWindow` 并列存在、互不干扰：
///   · GameHUDWindow —— 168×46 的帧率 HUD（半透明黑底，可读性优先）
///   · 本类 —— 整屏透明的框框层（**不能有底色**，见文件头红线）
@MainActor
final class ESPOverlayWindow {

    static let shared = ESPOverlayWindow()

    private var window: NSWindow?
    private let model = ESPOverlayModel()
    private let reader = EspChannelReader()
    private var refreshGate = ESPRefreshGate()
    /// [esp-refresh-diag] 临时诊断打点（根因定位后整段删除）。
    /// 为什么 print 到 stdout 而不用 espLog：espLog 受 AURORA_ESP_DIAG 门控且
    /// 只进内存环形缓冲，部署环境不保证开；这里要求 run log 一定拿得到。
    private var diagEntryAt: Double = 0
    private var diagFrameAt: Double = 0
    private var diagGateStreak = 0
    private var lastFrameAt: Double = 0
    private var hasFrame = false
    /// 【写端数据冻结诊断】新世代（seq 前进）连续携带同一份实体 = 写端在复读
    /// 同一份快照（esp_tool 的一次性 JSON / 探针快照冻结 / 双写端抢通道）。
    /// 此时模型「先比后写」跳过重绘是正确行为，但用户看到的就是「框不动」——
    /// 必须在面板日志里显式区分「渲染层坏」与「写端数据冻结」，否则会像
    /// 2026-12-23 那样被误判成渲染层问题（E 组自检已证明渲染链路正常）。
    private var lastPayloadSeq: UInt64 = 0
    private var lastPayload: [EspEntity] = []
    private var frozenPayloadSince: Double = 0
    private var frozenPayloadLogged = false
    /// 嵌入模式：画布挂在帧率 HUD 的同一个 NSWindow 里（不新建全屏窗）。
    private var embeddedHost: GameHUDWindow?
    /// 用户开关（运行时可切，持久化在 UserDefaults）。关 = 完全停止读通道。
    private let defaults: UserDefaults
    private var displayEnabled: Bool
    static let kDisplayEnabledKey = "aurora.esp.displayEnabled"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        displayEnabled = defaults.object(forKey: Self.kDisplayEnabledKey) as? Bool ?? true
    }
    /// ESP 专属日志环形缓冲（面板显示用；主线程写、主线程读，无需锁）。
    private var logRing: [String] = []
    private let logRingCapacity = 200
    /// 最近一帧快照（诊断面板用）。
    private(set) var lastFrame: EspFrame?

    private func espLog(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        logRing.append("\(stamp.suffix(12)) \(line)")
        if logRing.count > logRingCapacity { logRing.removeFirst(logRing.count - logRingCapacity) }
    }
    /// 面板读取日志的入口（返回拷贝）。
    var recentLogs: [String] { logRing }

    /// 诊断面板的实时状态快照。
    func statusSnapshot() -> NXESPStatusSnapshot {
        let mapped = reader.isOpen
        let frame = lastFrame
        let diag = frame == nil ? nil : reader.channelDiagnostics(now: ProcessInfo.processInfo.systemUptime)
        return NXESPStatusSnapshot(
            displayEnabled: displayEnabled,
            channelMapped: mapped,
            channelName: EspChannelLayout.name,
            writerPid: diag?.writerPid ?? 0,
            entityCount: frame?.entities.count,
            heartbeatAgeSeconds: diag?.heartbeatAge,
            frameInvalid: frame?.isInvalid ?? false,
            reflectionReady: frame?.isReflectionReady ?? false,
            collisionState: frame.map { $0.collisionObservation == nil ? "unknown" : ($0.collisionObservation! ? "hit" : "clear") } ?? "unknown",
            lastSeq: diag?.seq,
            refreshHz: AuroraFlags.espRefreshHz,
            renderPath: displayEnabled
                ? (isEmbedded ? "HUD 嵌入（同一窗口）" : (window != nil ? "独立全屏浮层" : "未安装"))
                : "已关闭")
    }

    /// 运行时开关（由诊断面板/设置注入）。关 = 停读、清画布、收窗；
    /// 开 = 恢复读、展开。持久化在 UserDefaults（重启后生效）。
    func setDisplayEnabled(_ on: Bool) {
        guard displayEnabled != on else { return }
        displayEnabled = on
        defaults.set(on, forKey: Self.kDisplayEnabledKey)
        espLog(on ? "ESP 显示已开启（恢复通道读取）" : "ESP 显示已关闭（停读、清画布、收窗）")
        if !on {
            model.clear(state: "已关闭")
            hasFrame = false
            lastFrame = nil
            collisionObservation = nil
            window?.orderOut(nil)
            embeddedHost?.setESPExpanded(false)
            reader.detach()
        } else {
            reader.resetBackoff()
            refresh(now: ProcessInfo.processInfo.systemUptime)
        }
    }

    /// 浮层是否已安装
    var isInstalled: Bool { window != nil || embeddedHost != nil }
    /// 是否处于「并入帧率 HUD」模式（用户要求的默认形态）。
    var isEmbedded: Bool { embeddedHost != nil }
    /// 诊断字符串（日志/自检用）
    var debugState: String {
        guard let w = window else { return "未安装 channel=\(reader.debugState)" }
        return "visible=\(w.isVisible) level=\(w.level.rawValue) frame=\(w.frame) "
            + "entities=\(model.entities.count) channel=\(model.channelState)"
    }
    /// 最近一次成功读到的实体数（自检断言用）
    var currentEntityCount: Int { model.entities.count }

    /// 安装浮层（幂等）。
    ///
    /// 返回 Bool 而不是静默失败：调用方（DriveState）需要知道「为什么没装」，
    /// 日志里要能看出是「开关没开 / 引擎进程 / 无 NSApp」哪一种。
    @discardableResult
    func install() -> Bool {
        if window != nil || embeddedHost != nil { return true }
        // 开关默认关：全屏尺寸窗口不默认创建（见 AuroraFlags.espOverlay 注释）
        guard AuroraFlags.espOverlay else {
            print("[ESP] AURORA_ESP_OVERLAY 未开启（默认关）→ 跳过浮层安装")
            return false
        }
        // 与 GameHUDWindow 同一条自我保护：引擎进程（--engine）没有 NSApplication
        // 上下文，在其中建 NSWindow 会触发 AppKit 断言崩溃
        // （NSViewSetCurrentlyBuildingLayerTreeForDisplay）。这条教训在 HUD 与
        // MapWindow 里都记过，这里必须照抄。
        guard NSApp != nil else {
            print("[ESP] 无 NSApplication 上下文（引擎进程）→ 跳过浮层安装")
            return false
        }

        // 窗口铺满主屏。为什么用 CGDisplayBounds 而不是 NSScreen.frame：
        // app 未激活 / 从 shell 启动时 NSScreen.main 会返回异常值（项目已两次踩坑）。
        let display = CGDisplayBounds(CGMainDisplayID())
        let win = PassThroughHUDWindow(contentRect: display,
                           styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered,
                           defer: false)
        // NSPanel 必须：不因 app 失活而隐藏 + 不抢 key（游戏全屏时我们不是前台）
        win.hidesOnDeactivate = false
        win.becomesKeyOnlyIfNeeded = true
        win.isFloatingPanel = true
        // 与 HUD 同款标识：主窗口置前逻辑会跳过所有带 AuroraAux 前缀的窗口
        win.identifier = NSUserInterfaceItemIdentifier("AuroraAuxESP")
        // ⚠️ 红线三条：不透明=false、底色=全透明、不吃鼠标事件
        win.isOpaque = false
        win.backgroundColor = .clear
        win.ignoresMouseEvents = true
        win.hasShadow = false
        win.isMovable = false
        // 浮层不该出现在截图/录屏里抢镜 —— 但也不能用 sharingType = .none，
        // 否则 ScreenCaptureKit 抓不到游戏时会影响别的判断。保持默认（参与合成）。
        win.level = .screenSaver                       // ★ 压过全屏游戏（同 GameHUDWindow:69）
        win.collectionBehavior = [.canJoinAllSpaces,   // 所有 Space 都跟随
                                  .stationary,         // 不随 Space 切换移动
                                  .ignoresCycle,       // 不进 Cmd+Tab 循环
                                  .fullScreenAuxiliary] // ★ 跟随游戏进入全屏 Space
        // 贴上 SwiftUI 内容。`ignoresSafeArea` 让 Canvas 铺满整屏（含刘海/菜单栏区域），
        // 否则坐标系原点会偏离 CGDisplayBounds，所有框整体错位。
        let host = NSHostingView(rootView: ESPOverlayCanvas(model: model)
            .ignoresSafeArea()
            .allowsHitTesting(false))
        host.autoresizingMask = [.width, .height]
        win.contentView = host
        // 显式设一次 frame：contentRect 传入的分辨率在带刘海/外接屏上偶尔会被
        // 系统按 safe area 缩进，setFrame 到 display bounds 保证坐标系与屏幕一致。
        win.setFrame(display, display: false)
        if displayEnabled { win.orderFrontRegardless() }
        window = win

        print("[ESP] 浮层已安装（screenSaver + fullScreenAuxiliary + clear + no-mouse，"
              + "\(Int(display.width))×\(Int(display.height)) @ \(Int(display.minX)),\(Int(display.minY))）")
        return true
    }

    /// 把 ESP 画布并入帧率 HUD 的同一窗口（用户要求：不要再开全屏透明窗）。
    ///
    /// 与 `install()` 的区别：
    ///   · 不创建任何 NSWindow；画布是 `GameHUDWindow` 的子视图。
    ///   · 无 ESP 数据时 HUD 保持 168×46；只有收到帧才展开到主屏（透明背景）。
    ///   · 通道断开/过期时自动收回，避免留下常驻透明全屏层。
    ///
    /// 输入穿透由 HUD 窗口保证：`ignoresMouseEvents = true`、
    /// `PassThroughHUDWindow.canBecomeKey = false`，且从不 `makeKey`。
    @discardableResult
    func installEmbedded(in hud: GameHUDWindow) -> Bool {
        if embeddedHost != nil || window != nil { return true }
        guard AuroraFlags.espInHUD else {
            print("[ESP] AURORA_ESP_IN_HUD 未开启 → 跳过嵌入式 ESP")
            return false
        }
        guard NSApp != nil else {
            print("[ESP] 无 NSApplication 上下文（引擎进程）→ 跳过嵌入式 ESP")
            return false
        }
        guard hud.isInstalled else {
            print("[ESP] 帧率 HUD 未安装 → 跳过嵌入式 ESP")
            return false
        }
        // 与独立全屏浮层（install()）同款 ignoresSafeArea：展开成主屏尺寸时
        // safe area 会把 Canvas 原点推离 CGDisplayBounds，框整体错位。
        let canvas = NSHostingView(rootView: ESPOverlayCanvas(model: model)
            .ignoresSafeArea()
            .allowsHitTesting(false))
        canvas.autoresizingMask = [.width, .height]
        guard hud.attachESPContent(canvas) else {
            print("[ESP] 挂载到帧率 HUD 失败 → 跳过嵌入式 ESP")
            return false
        }
        embeddedHost = hud
        print("[ESP] 已并入帧率 HUD 同一窗口（无数据时保持 168×46；有帧时展开并透明画框）")
        return true
    }

    /// 卸载（关窗 + 解映射通道）
    func uninstall() {
        window?.orderOut(nil)
        window = nil
        embeddedHost?.detachESPContent()
        embeddedHost = nil
        reader.detach()
        model.clear(state: "已卸载")
        hasFrame = false
        lastFrame = nil
        collisionObservation = nil
    }

    /// 最近一次成功读到的碰撞观测（nil = 无可靠观测）。
    ///
    /// 为什么缓存在这里而不是让 DriveState 直接读共享内存：
    ///   读通道是浮层的职责（seq 撕裂保护、过期判定都在 `refresh` 里），
    ///   DriveState 只消费**已判活**的结果。两条独立的读路径会产生两种
    ///   「新鲜度」判断，是典型的静默不一致来源。
    private(set) var collisionObservation: Bool? = nil

    /// 主线程 tick 调用：拉取最新 ESP 数据并驱动 Canvas 重绘。
    ///
    /// 【为什么不在后台线程读】
    /// 共享内存读是纯内存拷贝（≤20KB），纳秒级。开后台线程只会引入一次
    /// 跨线程投递 + 一份双缓冲 + 一套生命周期，收益为零。见 `EspChannelReader`
    /// 类注释里的完整理由。
    ///
    /// 【为什么自己限频而不是靠 Timer】
    /// 主循环 tick 的频率会随模式变化（引擎模式 15Hz / 本地 30Hz），
    /// 用 tick 内的时间闸门比再挂一个 Timer 更简单，也不会与主循环失同步。
    func refresh(now: Double) {
        // [esp-refresh-diag] 链路①（入口）：证明 tick 确实在调 refresh + 各道门状态。
        // 一行都打不出来 = tick/调用链死（与读端无关）。
        if now - diagEntryAt >= 0.5 {
            diagEntryAt = now
            let diag = reader.channelDiagnostics(now: now)
            print("[esp-refresh-diag] call now=\(String(format: "%.2f", now)) disp=\(displayEnabled) "
                + "inst=\(isInstalled) emb=\(embeddedHost != nil) open=\(reader.isOpen) "
                + "gateStreak=\(diagGateStreak) rev=\(model.revision) hasFrame=\(hasFrame) "
                + "seq=\(diag.map { String($0.seq) } ?? "-") "
                + "hbAge=\(diag.map { String(format: "%.2f", $0.heartbeatAge) } ?? "-")")
            fflush(stdout)
        }
        // 用户开关关闭时零开销早退：setDisplayEnabled(false) 已把 reader
        // detach、画布清空、窗口收回 —— 这里不做任何读/写/计数。
        guard displayEnabled else {
            collisionObservation = nil
            return
        }
        // 注意这里**没有** `guard let win = window else { return }`：
        // 窗口没装（开关没开 / 引擎进程）时也要走到下面把 collisionObservation
        // 归零 —— 否则一次读数会永久留在 DriveState 里，让 RL 一直信一个
        // 早就不存在的观测。win 只在真正触碰窗口的地方解包。
        guard isInstalled else {
            collisionObservation = nil
            return
        }
        // 限频：按 `AURORA_ESP_REFRESH_HZ` 换算最小间隔
        // [esp-refresh-diag] gateStreak：连续被限频门挡下的次数（15Hz tick /
        // 10Hz 门下正常波动 0~2；持续增长 = now 时钟或门状态异常）。
        guard refreshGate.admit(now: now) else {
            diagGateStreak &+= 1
            return
        }
        diagGateStreak = 0

        // 通道重连（写端可能比 UI 晚起来）
        guard reader.attachIfNeeded(now: now) else {
            // 没通道：如果之前有过数据，清掉 —— 否则游戏退出后会留一屏残框
            if hasFrame {
                model.clear(state: "通道断开")
                hasFrame = false
                espLog("通道断开（attach 失败）→ 清空画布、收回窗口")
            }
            lastFrame = nil
            embeddedHost?.setESPExpanded(false)
            collisionObservation = nil
            return
        }
        guard let frame = reader.readFrame(now: now) else {
            // [esp-refresh-diag] 链路③（读帧失败）：具体原因由 EspChannelReader
            // 内的 readFrame=nil reason=... 打点给出。
            if now - diagFrameAt >= 0.5 {
                diagFrameAt = now
                print("[esp-refresh-diag] frame=nil open=\(reader.isOpen) hasFrame=\(hasFrame) rev=\(model.revision)")
                fflush(stdout)
            }
            if !reader.isOpen {
                if hasFrame { model.clear(state: "通道断开") }
                hasFrame = false
                lastFrame = nil
                espLog("读帧失败：通道已断开")
                embeddedHost?.setESPExpanded(false)
                collisionObservation = nil
                return
            }
            // 读失败（撕裂/版本失配）：保持上一帧，不闪。
            // 唯一的例外是长时间读不到 —— 由下面的新鲜度检查兜底。
            if hasFrame, now - lastFrameAt > AuroraFlags.espStaleSeconds {
                model.clear(state: "数据过期")
                hasFrame = false
                lastFrame = nil
                espLog("数据过期（\(AuroraFlags.espStaleSeconds)s 无新帧）→ 清空")
                embeddedHost?.setESPExpanded(false)
            }
            // 读失败时观测必须作废：留着上一帧的 hit 会让同一帧被重复罚分
            if !hasFrame { collisionObservation = nil }
            return
        }

        // 数据冻结：写端心跳线程还活着，但同一世代超过 staleAfter 没有新帧
        // （相机失败 continue / 空扫描 return 0 / 后端预算暂停都会让发布停
        // 而心跳继续刷）。此时实体是旧位置的「尸体」，继续喂给 Canvas 就是
        // 「框出现一次后冻死在初始位置」的回归 —— 按数据过期同路清空；
        // 写端恢复发布后新世代自然解除冻结并重画。
        if frame.generationStale {
            // [esp-refresh-diag] 世代冻结路径（触发即清屏 —— 与「框冻住」症状相斥，
            // 打点用于确认它没在触发）。
            if now - diagFrameAt >= 0.5 {
                diagFrameAt = now
                print("[esp-refresh-diag] genStale=true → clear（hasFrame=\(hasFrame)）")
                fflush(stdout)
            }
            if hasFrame {
                model.clear(state: "数据冻结")
                hasFrame = false
                lastFrame = nil
                espLog("数据冻结（\(NXChannelTiming.staleAfter)s 无新世代，心跳仍新鲜）→ 清空画布")
                embeddedHost?.setESPExpanded(false)
            }
            // 冻结帧的碰撞观测同样作废：它与「读失败」一样是在复用旧数据
            collisionObservation = nil
            return
        }

        lastFrameAt = now
        hasFrame = true
        lastFrame = frame
        let connection = frame.isReflectionReady ? "反射就绪" : "已连接(反射未就绪)"
        let diagRevBefore = model.revision
        model.update(entities: frame.entities, state: frame.heartbeatStale ? "数据过期" : connection)
        // [esp-refresh-diag] 链路②（读帧成功）：帧内容 + 先比后写前后的 revision。
        // seq 前进而 first 不动 = 写端复读；first 动而 rev 不动 = 先比后写误判；
        // first 动且 rev 动但屏幕不动 = 渲染侧（canvas/宿主窗）问题。
        if now - diagFrameAt >= 0.5 {
            diagFrameAt = now
            let first = frame.entities.first
                .map { String(format: "(%.4f,%.4f,%.4f,%.4f)", $0.x, $0.y, $0.width, $0.height) } ?? "-"
            let seq = reader.channelDiagnostics(now: now).map { String($0.seq) } ?? "-"
            print("[esp-refresh-diag] frame seq=\(seq) ents=\(frame.entities.count) first=\(first) "
                + "genStale=\(frame.generationStale) hbStale=\(frame.heartbeatStale) "
                + "rev=\(diagRevBefore)→\(model.revision)")
            fflush(stdout)
        }
        // 写端数据冻结诊断：只在新世代（seq 前进）判定。同一份非空实体连续
        // 出现超过 2s（写端 5Hz 周期的 10 倍）→ 写端在复读同一份快照。只记
        // 一次，避免每拍刷屏；payload 一变立即解除。
        if let diag = reader.channelDiagnostics(now: now), diag.seq != lastPayloadSeq {
            if !frame.entities.isEmpty, frame.entities == lastPayload {
                if frozenPayloadSince == 0 {
                    frozenPayloadSince = now
                } else if !frozenPayloadLogged, now - frozenPayloadSince > 2.0 {
                    espLog("数据冻结：seq 前进但实体内容 \(String(format: "%.1f", now - frozenPayloadSince))s 未变（写端在复读同一份快照；渲染链路正常，问题在写端）")
                    frozenPayloadLogged = true
                }
            } else {
                frozenPayloadSince = 0
                frozenPayloadLogged = false
            }
            lastPayloadSeq = diag.seq
            lastPayload = frame.entities
        }
        // 碰撞三态直接透传给 RL；unknown 会变成 nil 让 RL 回落到速度骤降推断
        collisionObservation = frame.collisionObservation

        if let embeddedHost {
            // 嵌入模式：只有确实有框要画时才展开 HUD，避免常驻透明全屏层。
            embeddedHost.setESPExpanded(!frame.entities.isEmpty)
            // 展开态下显示器分辨率/热插拔变化时重新贴边（框不能整体偏半屏）。
            embeddedHost.syncExpandedFrameIfNeeded()
        } else if let win = window {
            // 独立全屏窗模式（AURORA_ESP_OVERLAY=1 且 AURORA_ESP_IN_HUD=0）：
            // 窗口几何漂移校正（分辨率变化 / 显示器热插拔 / 全屏切换后）。
            // 为什么每帧都查：`frame` 比较是 O(1)，而漏检的后果是「框整体偏半屏」，
            // 那种错误用户只会描述成"框位置全错了"，排查成本极高。
            let display = CGDisplayBounds(CGMainDisplayID())
            if win.frame != display { win.setFrame(display, display: false) }

            // 窗口被系统移出（Space 切换 / 被其他 app 强占层级）时补回
            if !win.isVisible { win.orderFrontRegardless() }
        }
    }
}
