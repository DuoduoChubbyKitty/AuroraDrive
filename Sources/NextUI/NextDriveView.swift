// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NextDriveView.swift — 自动驾驶子页面
//
//  从开始界面进入后的大画面：返回 / 状态胶囊 / 预览画面（小地图·速度·接管横幅）/ 控制条。
//  录制与接管都在这一页里细化（开始界面不再重复放录制）。
//
//  【接线（2026-12-03）】
//    `source` 为 nil 时走原有 Mock 路径（预览程序就是这样跑的，视觉与接线前逐像素一致）；
//    非 nil 时接管全部真实数据与写操作。source 由主 target 的
//    `NXDriveSourceAdapter.shared` 注入（见 `Sources/AuroraDrive/App/NextUIBridge.swift`）。
//
//  【画面层为什么不是 SwiftUI Image】
//    源码记录过「349 次/69 秒」事故：把每帧 CGImage 塞进 SwiftUI 观察图，会引发
//    整棵树每帧重绘。这里沿用旧 UI `FrameHostView` 的同一机制 ——
//    `NSViewRepresentable` 只负责把宿主的 NSView 挂上来，帧由主 target 的
//    `FrameHost.push` 直接写 `layer.contents`，全程不经过 SwiftUI diff。

import SwiftUI
import AppKit

// MARK: - 宿主注入点

/// 宿主（主 target）在启动时写入真实数据源，驾驶页从这里读回。
///
/// 【为什么需要这个注册表，而不是直接给视图传参】
///   `NXDriveView` 由本模块内的 `NXRootView` 构造，主 target 拿不到那个构造点；
///   而 `NXDriveSourceAdapter` 在主 target 里，NextUI 不能反向 import。
///   所以注入点只能放在一个双方都看得见的静态位置上：主 target 启动时写
///   `NXDriveSourceRegistry.shared.source = NXDriveSourceAdapter.shared`，
///   本模块读取。仍是宿主注入 —— 画面帧依旧只经 `NXFrameSink`，不进观察图。
///
/// 【为什么 source 不标 @Observable】
///   `source` 指向的对象每帧可能 push 一帧画面。让它进观察图就会重演
///   「349 次刷新 / 69 秒」事故。这里只是一个普通引用，变化一次，之后不再参与。
@MainActor
public final class NXDriveSourceRegistry {
    public static let shared = NXDriveSourceRegistry()

    /// nil = 未接线（预览程序即如此），驾驶页回落 Mock，视觉与接线前一致。
    public var source: (any NXDriveSource)?

    private init() {}
}

struct NXDriveView: View {
    @Bindable var model: NXModel
    let onBack: () -> Void

    /// 显式传入的真实驾驶数据源（主 target 直接构造本视图时使用）。
    private let explicitSource: (any NXDriveSource)?

    /// 实际生效的数据源：显式传入 > 宿主注入 > nil（预览/未接线，保持原有 Mock）。
    ///
    /// 【为什么还要宿主注入这一条】
    ///   本视图由 NextUI 模块内的 `NXRootView` 构造，主 target 拿不到那个构造点；
    ///   而 `NXDriveSourceAdapter` 在主 target 里，NextUI 无法反向 import。
    ///   所以由宿主在启动时写 `NXDriveSourceRegistry.shared.source`，这里读回来。
    ///   这仍然是「宿主注入」——画面帧也仍旧只经 `NXFrameSink`，不进观察图。
    private var source: (any NXDriveSource)? {
        explicitSource ?? NXDriveSourceRegistry.shared.source
    }

    init(model: NXModel, onBack: @escaping () -> Void,
         source: (any NXDriveSource)? = nil) {
        self._model = Bindable(wrappedValue: model)
        self.onBack = onBack
        self.explicitSource = source
    }

    @State private var telemetry = NXDriveTelemetry()

    /// 预览态（无真实源）下的路况选择。真实态以 `telemetry.roadCondition` 为准。
    /// 侧栏调节项必须真的能改值，不能点了没反应。
    @State private var previewRoadCondition: NXRoadCondition = .off

    var body: some View {
        VStack(spacing: 0) {
            // ① 独立返回条带：纯 SwiftUI，位于最外层 VStack 第一项，
            //    结构上与 viewport / 嵌入的 NSView 完全不重叠。
            returnBar

            HStack(spacing: 0) {
                VStack(spacing: 9) {
                    // 嵌入态不构建顶栏：旧 UI TopBar 已有全部指标，返回键在上方独立条带。
                    if telemetry.legacyConsole == nil {
                        topBar
                    }
                    viewport
                    // 嵌入态不构建控制条：旧驾驶台自带 StartDrive/限速/录制。
                    if telemetry.legacyConsole == nil {
                        controlBar
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 11)
                .padding(.bottom, 13)

                // 嵌入态不构建侧栏：旧 UI 自带 HardwareBank/限速/档位。
                if telemetry.legacyConsole == nil {
                    NXDriveSidebar(
                        speedLimit: liveSpeedLimit,
                        speedLimitLabel: speedLimitLabel,
                        onSpeedLimit: { setSpeedLimit($0) },
                        mode: liveMode,
                        onMode: { selectMode($0) },
                        roadCondition: liveRoadCondition,
                        onRoadCondition: { applyRoadCondition($0) },
                        takeover: isTakeover,
                        onTakeover: { acknowledgeTakeover() },
                        isDriving: isDriving,
                        isRecording: isRecording,
                        onRecording: { toggleRecording() },
                        fpsText: fpsDisplay
                    )
                    .frame(width: NXMetrics.drawerWidth)
                }
            }
        }
        .task {
            await telemetry.run { [self] in source }
        }
    }

    // MARK: 独立返回条带

    /// 唯一职责：回 Hub。
    /// 【为什么必须独立成条】嵌入的旧 ContentView 是 AppKit NSView，在合成层会盖住
    /// SwiftUI 的 topBar 区域；zIndex（仅管 SwiftUI 兄弟）与 clipsToBounds（仅管
    /// NSView 内部越界）都已实测压不住。把返回键放进 viewport 之外的独立条带，
    /// NSView 的 frame 从结构上就到不了这里。
    private var returnBar: some View {
        HStack(spacing: 7) {
            Button {
                print("[NAV] back tapped embedded=\(telemetry.legacyConsole != nil)")
                onBack()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(.system(size: 10, weight: .bold))
                    Text("返回").font(.system(size: NXFont.micro, weight: .medium))
                }
                .foregroundStyle(NXColor.text)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .nxGlassChip()
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(NXColor.space0)
        .overlay(alignment: .bottom) {
            Rectangle().fill(NXColor.hairline).frame(height: 1)
        }
    }

    // MARK: 顶栏

    private var topBar: some View {
        HStack(spacing: 7) {
            // 返回键已移到上方独立条带（viewport 之外、不受 NSView 覆盖）。
            // topBar 现在**只在预览态构建**（见 body 里的条件判断），
            // 所以这里直接列 chips，无需再做嵌入态判断。
            //
            // 嵌入态整个 topBar 都不构建：旧 UI TopBar（MissionConsole.swift:96-174）
            // 已有六个指标：辅助帧率 / 游戏帧率 / 车速 / 速度识别 / 端到端延迟 / 网络定位，
            // 我们的「辅助驾驶·核心 / 已停止 / 端到端 / — Hz / 定位」全是重复。
            NXChip(text: "辅助驾驶 · 核心")
            Spacer()
            NXChip(text: isDriving ? "自动驾驶中" : "已停止",
                   dot: isDriving ? NXColor.ok : NXColor.textTertiary)
            NXChip(text: liveMode.title, tint: liveMode.color)
            // 真实推理帧率：未上报时显示 "—"，不伪装成 15；预览态保持原基准文案。
            NXChip(text: fpsDisplay)
            // 定位：读主 target 注入的真实状态（`DriveState.locateStatusText`）。
            // 预览程序没注入时如实显示「预览无数据源」，绝不写死 LOCK、也不谎报已锁定。
            NXChip(text: NXPanelHooks.shared.locateStatusText?() ?? "定位 · 预览无数据源",
                   dot: (NXPanelHooks.shared.locateStatusText?() ?? "").contains("已锁定") ? NXColor.ok : NXColor.textTertiary)
        }
    }

    // MARK: 画面

    private var viewport: some View {
        ZStack {
            // 视口底色：与 Hub 同一套四层极光背景（`NXAuroraBackground`，
            // NextTheme 逐层移植 index.html:22-27 的 CSS 多层渐变）。
            // 用户定案「颜色与主界面同一套」—— 不再用本页自造的两色线性渐变。
            // 外层 `.clipShape` 原样保留：光晕被圆角裁进画面区，布局零改动。
            NXAuroraBackground()

            // 【P0 定案】画面区优先嵌入旧驾驶台本体（旧 ContentView，全部功能自带）。
            // 其次真实画面直绘（frameSink）；两者都没有（预览程序）才走手绘占位 scene。
            if let console = telemetry.legacyConsole {
                LegacyConsoleHost(view: console)
            } else if let sink = source?.frameSink {
                NXFrameSinkView(sink: sink)
                    .id(ObjectIdentifier(sink))
            } else {
                scene
            }

            // 插帧/超分层：后端 upscaleSupported == false 时 source 返回 nil，自动跳过。
            if let upscale = source?.upscaleSink, upscale.isAvailable {
                NXUpscaleFrameSinkView(sink: upscale)
                    .id(ObjectIdentifier(upscale))
                    .allowsHitTesting(false)
            }

            VStack {
                HStack(alignment: .top) {
                    // 旧 UI 自带小地图（MissionConsole.swift:1813 MiniMapCard、
                    // :1827-1835 CardHead「小地图 · 网络定位」）→ 嵌入态不构建，避免两个小地图。
                    if telemetry.legacyConsole == nil {
                        miniMap
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 5) {
                        // 旧 UI TopBar 无返回键，但 NextUI 顶栏已有「‹ 返回」；
                        // 用户明确「有一个原生的返回，不用，非要在旁边再加一个红色返回键」
                        // → 嵌入态**不构建**这个红色胶囊（不是隐藏），退出统一走顶栏返回。
                        if telemetry.legacyConsole == nil {
                            Button { exitDriving() } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: NXFont.micro, weight: .bold))
                                    Text("退出驾驶")
                                        .font(.system(size: NXFont.micro, weight: .semibold))
                                }
                                .foregroundStyle(NXColor.text)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(NXColor.danger.opacity(0.82),
                                            in: Capsule(style: .continuous))
                                .overlay {
                                    Capsule(style: .continuous)
                                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
                                }
                            }
                            .buttonStyle(.plain)
                            .help("退出驾驶并返回首页")
                        }

                        NXChip(icon: "display", text: captureSourceLabel, background: .black.opacity(0.32))
                        if isRecording {
                            NXChip(text: "录制中", dot: NXColor.danger, background: .black.opacity(0.32))
                        }
                    }
                }
                Spacer()
                HStack(alignment: .bottom) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(speedDisplay)
                            .font(.system(size: 27, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("km/h").font(.system(size: 10)).foregroundStyle(NXColor.textTertiary)
                    }
                    .padding(.horizontal, 11).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 10).fill(.black.opacity(0.34))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(NXColor.hairline, lineWidth: 1)))
                    Spacer()
                }
            }
            .padding(11)

            if isTakeover {
                VStack {
                    takeoverBanner
                    Spacer()
                }
                .padding(.top, 11)
            }

            // 启动失败原因：startDriving() 的 5 个前置检查失败时只设 driveStatus
            // 不抛错，不显示就会「点了没反应」。这里把原因顶到画面上。
            if let failure = telemetry.startFailure {
                VStack {
                    startFailureBanner(failure)
                    Spacer()
                }
                .padding(.top, 11)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: NXMetrics.radiusL, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: NXMetrics.radiusL, style: .continuous)
                .strokeBorder(NXColor.hairline, lineWidth: 1)
        }
    }

    private var scene: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: w * 0.26, y: h))
                    p.addLine(to: CGPoint(x: w * 0.43, y: h * 0.42))
                    p.addLine(to: CGPoint(x: w * 0.57, y: h * 0.42))
                    p.addLine(to: CGPoint(x: w * 0.74, y: h))
                    p.closeSubpath()
                }
                .fill(Color.white.opacity(0.055))

                Path { p in
                    p.move(to: CGPoint(x: w * 0.50, y: h))
                    p.addQuadCurve(to: CGPoint(x: w * 0.50, y: h * 0.42),
                                   control: CGPoint(x: w * 0.52, y: h * 0.70))
                }
                .stroke(NXColor.accent.opacity(0.85),
                        style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [16, 12]))

                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(NXColor.amber, lineWidth: 2.5)
                    .frame(width: w * 0.08, height: w * 0.08 * 0.62)
                    .position(x: w * 0.40, y: h * 0.62)
                Text("car 0.92")
                    .font(NXFont.mono(11, weight: .medium))
                    .foregroundStyle(NXColor.amber)
                    .position(x: w * 0.40, y: h * 0.62 - w * 0.036)
            }
        }
        .allowsHitTesting(false)
    }

    private var miniMap: some View {
        Button { model.showMap = true } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    // 小地图底色：改用 space0 token，不再裸写 RGB。
                    // 对应 CSS `.vp-mini` 的 background:rgba(8,10,18,.82)
                    // 见 `.agents/nextui/index.html:374`。
                    .fill(NXColor.space0)
                GeometryReader { g in
                    let w = g.size.width, h = g.size.height
                    Path { p in
                        p.move(to: CGPoint(x: w * 0.08, y: h * 0.85)); p.addLine(to: CGPoint(x: w * 0.60, y: h * 0.18))
                        p.move(to: CGPoint(x: w * 0.20, y: h * 0.94)); p.addLine(to: CGPoint(x: w * 0.82, y: h * 0.21))
                        p.move(to: CGPoint(x: w * 0.45, y: h * 0.94)); p.addLine(to: CGPoint(x: w * 0.90, y: h * 0.47))
                    }
                    .stroke(Color.white.opacity(0.17), lineWidth: 3)
                    Path { p in
                        p.move(to: CGPoint(x: w * 0.18, y: h * 0.88))
                        p.addQuadCurve(to: CGPoint(x: w * 0.84, y: h * 0.17),
                                       control: CGPoint(x: w * 0.58, y: h * 0.53))
                    }
                    .stroke(NXColor.accent, lineWidth: 3)
                    Circle().fill(NXColor.accent).frame(width: 6, height: 6)
                        .position(x: w * 0.5, y: h * 0.5)
                }
                VStack {
                    Spacer()
                    Text("点击展开地图")
                        .font(.system(size: 8.5))
                        .foregroundStyle(NXColor.textSecondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 2)
                        .background(.black.opacity(0.45))
                }
            }
            .frame(width: 132, height: 132)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .help("打开大地图")
    }

    private var takeoverBanner: some View {
        HStack(spacing: 9) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14)).foregroundStyle(NXColor.danger)
            VStack(alignment: .leading, spacing: 1) {
                Text("推理掉拍 · 请立即接管")
                    .font(.system(size: NXFont.caption, weight: .semibold))
                Text("按 W / A / S / D 即可接管，AI 已让位")
                    .font(.system(size: 10)).foregroundStyle(NXColor.textTertiary)
            }
            Spacer()
            Button("我已接管") { acknowledgeTakeover() }
                .buttonStyle(NXGhostButtonStyle())
        }
        .padding(9)
        .foregroundStyle(NXColor.text)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .background(NXColor.danger.opacity(0.14), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(NXColor.danger.opacity(0.45), lineWidth: 1)
        }
        .padding(.horizontal, 14)
    }

    private func startFailureBanner(_ reason: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "exclamationmark.octagon.fill")
                .font(.system(size: 14)).foregroundStyle(NXColor.amber)
            VStack(alignment: .leading, spacing: 1) {
                Text("自动驾驶未能启动")
                    .font(.system(size: NXFont.caption, weight: .semibold))
                Text(reason)
                    .font(.system(size: 10)).foregroundStyle(NXColor.textTertiary)
            }
            Spacer()
            Button("知道了") { telemetry.clearStartFailure() }
                .buttonStyle(NXGhostButtonStyle())
        }
        .padding(9)
        .foregroundStyle(NXColor.text)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .background(NXColor.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(NXColor.amber.opacity(0.45), lineWidth: 1)
        }
        .padding(.horizontal, 14)
    }

    // MARK: 控制条

    private var controlBar: some View {
        HStack(spacing: 10) {
            Button { toggleDriving() } label: {
                HStack(spacing: 6) {
                    Image(systemName: isDriving ? "stop.fill" : "play.fill")
                        .font(.system(size: 11, weight: .bold))
                    Text(isDriving ? "停止自动驾驶" : "开始自动驾驶")
                }
            }
            .buttonStyle(NXPrimaryButtonStyle(tint: isDriving ? NXColor.danger : NXColor.accent))

            // 限速：真实范围 20…200（后端 ControlWiring.speedLimitRange），
            // 200 = 不限速阈值；滑块步长 5 与旧 UI 预设一致。
            HStack(spacing: 8) {
                Image(systemName: "speedometer").font(.system(size: NXFont.micro))
                    .foregroundStyle(NXColor.textTertiary)
                Slider(value: Binding(get: { liveSpeedLimit },
                                      set: { setSpeedLimit($0) }),
                       in: 20...200, step: 5)
                    .labelsHidden()
                    .frame(width: 140)
                    .tint(NXColor.accent)
                Text(speedLimitLabel)
                    .font(NXFont.mono(NXFont.micro))
                    .foregroundStyle(NXColor.text)
                    .frame(width: 56, alignment: .trailing)
            }
            .padding(.horizontal, 11).padding(.vertical, 7)
            .nxGlassChip(NXMetrics.radiusM)

            // 档位 / 路况：只有真实数据源在时才出现，预览视觉保持不变。
            if source != nil {
                gearGroup
                roadConditionGroup
            }

            Spacer()

            // 「接管演示」只用于预览/Mock 态。真实模式下接管由应急监管器
            // （EmergencyTakeover，按 tick 掉拍/模型降级触发）决定，后端没有
            // 「手动制造一次接管」的入口 —— 保留它就是一个点了没反应的死按钮。
            if source == nil {
                Button("接管演示") { model.takeover = true }
                    .buttonStyle(NXGhostButtonStyle())
            }

            Button { toggleRecording() } label: {
                HStack(spacing: 4) {
                    Circle().fill(isRecording ? NXColor.danger : NXColor.textTertiary)
                        .frame(width: 6, height: 6)
                    Text(isRecording ? "停止录制" : "录制")
                        .font(.system(size: NXFont.micro, weight: .medium))
                }
                .foregroundStyle(NXColor.text)
                .padding(.horizontal, 11).padding(.vertical, 6)
                .nxGlassChip(NXMetrics.radiusM)
            }
            .buttonStyle(.plain)

            iconButton("record.circle") { model.openDrawer(.record) }
            iconButton("waveform.path.ecg") { model.openDrawer(.diag) }
            iconButton("gearshape") { model.openDrawer(.settings) }
        }
    }

    /// 三档（后端 DriveMode 一一对应）。点当前档 = 解除锁定（后端 selectGear 语义）。
    private var gearGroup: some View {
        HStack(spacing: 2) {
            ForEach(NXDriveMode.allCases) { mode in
                Button { source?.selectGear(mode) } label: {
                    Text(mode.title)
                        .font(.system(size: NXFont.micro, weight: .medium))
                        .foregroundStyle(liveMode == mode ? NXColor.text : NXColor.textTertiary)
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background {
                            RoundedRectangle(cornerRadius: NXMetrics.radiusS, style: .continuous)
                                .fill(liveMode == mode ? mode.color.opacity(0.22) : .clear)
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .nxGlassChip(NXMetrics.radiusM)
        .help("档位锁定：再点当前档位解除锁定")
    }

    /// 路况 6 档（后端 RoadCondition 一一对应）。
    private var roadConditionGroup: some View {
        Menu {
            ForEach(NXRoadCondition.allCases) { rc in
                Button { source?.applyRoadCondition(rc) } label: {
                    if rc == liveRoadCondition {
                        Label(rc.shortName, systemImage: "checkmark")
                    } else {
                        Text(rc.shortName)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "road.lanes").font(.system(size: NXFont.micro))
                Text(liveRoadCondition.shortName)
                    .font(.system(size: NXFont.micro, weight: .medium))
            }
            .foregroundStyle(NXColor.textSecondary)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .nxGlassChip(NXMetrics.radiusM)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("路况自适应（真实下发到引擎）")
    }

    private func iconButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(NXColor.textSecondary)
                .frame(width: 32, height: 30)
                .nxGlassChip(NXMetrics.radiusS)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 显示值（真实源优先，否则回落 Mock）

    private var isDriving: Bool { source == nil ? model.driving : telemetry.isDriving }
    private var liveMode: NXDriveMode { source == nil ? model.mode : telemetry.mode }
    private var isRecording: Bool { source == nil ? model.recording : telemetry.isRecording }
    private var isTakeover: Bool { source == nil ? model.takeover : telemetry.takeover }
    private var captureSourceLabel: String {
        source == nil ? model.captureSource : telemetry.captureSource
    }
    private var liveSpeedLimit: Double {
        source == nil ? Double(model.speedLimit) : telemetry.speedLimit
    }
    private var speedLimitLabel: String {
        // 200 = 后端「不限速」阈值，直接显示文案而不是数字。
        liveSpeedLimit >= 200 ? "不限速" : "\(Int(liveSpeedLimit)) km/h"
    }
    private var liveRoadCondition: NXRoadCondition {
        source == nil ? previewRoadCondition : telemetry.roadCondition
    }

    /// 速度显示：有真实源时「未上报」显示 "—"；预览态沿用原 Mock 数值。
    private var speedDisplay: String {
        guard source == nil else { return telemetry.speedText }
        // model.speed 已改为 Int?（nil = 未上报）。预览态回落到原基准显示。
        guard let mock = model.speed else { return "—" }
        return String(mock)
    }

    /// 推理帧率显示。值由 5Hz 遥测循环刷新（见 `NXDriveTelemetry.refreshFrameFps`），
    /// 与 Hub 顶栏同源：`/aurora_frame_v1` 的 `fpsMilli`。无数据 → "— Hz"。
    private var fpsDisplay: String { telemetry.frameFpsText }

    // MARK: - 写操作

    /// 显眼退出按钮的真实动作：直接回 Hub（`onBack` → `NextRootView.exitDrive`）。
    ///
    /// 【为什么退出只做「回首页」一件事】
    ///   用户定案：驾驶台必须嵌在主窗口内，**绝不弹独立窗口**。
    ///   所以退出路径里没有任何需要收起的独立窗口，也不需要任何宿主钩子。
    private func exitDriving() {
        onBack()
    }

    private func toggleDriving() {
        guard let source else {
            model.toggleDriving()
            return
        }
        if isDriving {
            source.setDriving(false)
        } else {
            source.setDriving(true)
            telemetry.awaitStartResult()
        }
    }

    private func setSpeedLimit(_ value: Double) {
        guard let source else {
            model.speedLimit = Int(value)
            return
        }
        source.setSpeedLimit(value)
    }

    private func toggleRecording() {
        guard let source else {
            model.toggleRecording()
            return
        }
        source.setRecording(!isRecording)
    }

    private func acknowledgeTakeover() {
        if let source {
            source.acknowledgeTakeover()
        } else {
            model.takeover = false
        }
    }

    /// 档位切换：有真实源走 `selectGear`（内部已含 pushConfig），
    /// 否则回落 Mock 的 `selectMode`。与 `toggleDriving` 同款双路语义。
    private func selectMode(_ mode: NXDriveMode) {
        guard let source else {
            model.selectMode(mode)
            return
        }
        source.selectGear(mode)
    }

    /// 路况切换：真实源走 `applyRoadCondition`（内部已含 pushConfig 与限速联动），
    /// 预览态写本地 `previewRoadCondition` —— 侧栏控件必须真的能改到值。
    private func applyRoadCondition(_ condition: NXRoadCondition) {
        guard let source else {
            previewRoadCondition = condition
            return
        }
        source.applyRoadCondition(condition)
    }
}

// MARK: - 驾驶调节侧栏

/// 驾驶页右侧常驻调节栏（不是抽屉，不遮画面）。
///
/// 【为什么做成独立 View】用户要求「旁边再加一个主界面的那个调调调，嵌在主界面里」。
/// 侧栏直接参与 `HStack` 布局，宽度固定 `NXMetrics.drawerWidth`（336），
/// 与 `NXDrawerPanel` 同一宽度基准，视觉与 Hub 一致（space1 底 + hairline 边）。
///
/// 【为什么所有值都靠入参而不是自己读 model】
/// 本页真实/预览两种模式的数据来源不同（`source` vs `model`），
/// 由 `NXDriveView` 统一解析后传入，侧栏只负责展示与回调，
/// 避免侧栏再写一套 `source == nil ? … : …` 的分支。
private struct NXDriveSidebar: View {
    let speedLimit: Double
    let speedLimitLabel: String
    let onSpeedLimit: (Double) -> Void
    let mode: NXDriveMode
    let onMode: (NXDriveMode) -> Void
    let roadCondition: NXRoadCondition
    let onRoadCondition: (NXRoadCondition) -> Void
    let takeover: Bool
    let onTakeover: () -> Void
    let isDriving: Bool
    let isRecording: Bool
    let onRecording: () -> Void
    let fpsText: String

    var body: some View {
        VStack(alignment: .leading, spacing: NXMetrics.gap) {
            header

            NXSectionCard(title: "限速", icon: "speedometer") {
                HStack(spacing: 8) {
                    Slider(value: Binding(get: { speedLimit },
                                          set: { onSpeedLimit($0) }),
                           in: 20...200, step: 5)
                        .labelsHidden()
                        .tint(NXColor.accent)
                    Text(speedLimitLabel)
                        .font(NXFont.mono(NXFont.micro))
                        .foregroundStyle(NXColor.text)
                        .frame(width: 56, alignment: .trailing)
                }
            }

            NXSectionCard(title: "档位", icon: "gearshape.2") {
                Picker("", selection: Binding(get: { mode },
                                              set: { onMode($0) })) {
                    ForEach(NXDriveMode.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            NXSectionCard(title: "路况", icon: "road.lanes") {
                Picker("", selection: Binding(get: { roadCondition },
                                              set: { onRoadCondition($0) })) {
                    ForEach(NXRoadCondition.allCases) { rc in
                        Text(rc.shortName).tag(rc)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
            }

            NXSectionCard(title: "接管与录制", icon: "hand.raised") {
                VStack(alignment: .leading, spacing: 9) {
                    NXKVRow("接管状态", takeover ? "需要接管" : "无需接管",
                            valueColor: takeover ? NXColor.danger : NXColor.textSecondary)
                    Button { onTakeover() } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "hand.raised.fill")
                                .font(.system(size: NXFont.micro))
                            Text("我已接管")
                        }
                    }
                    .buttonStyle(NXGhostButtonStyle())

                    Toggle("录制", isOn: Binding(get: { isRecording },
                                                 set: { newValue in
                                                     if newValue != isRecording { onRecording() }
                                                 }))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .tint(NXColor.accent)
                        .font(.system(size: NXFont.micro))
                        .foregroundStyle(NXColor.textSecondary)
                }
            }

            Spacer(minLength: 0)

            NXSectionCard(title: "状态", icon: "waveform.path.ecg") {
                VStack(alignment: .leading, spacing: 7) {
                    NXKVRow("驾驶", isDriving ? "自动驾驶中" : "已停止",
                            valueColor: isDriving ? NXColor.ok : NXColor.textSecondary)
                    NXKVRow("推理帧率", fpsText)
                }
            }
        }
        .padding(.horizontal, NXMetrics.padM)
        .padding(.top, 11)
        .padding(.bottom, 13)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(NXColor.space1)
        .overlay(alignment: .leading) {
            Rectangle().fill(NXColor.hairline).frame(width: 1)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("驾驶调节", systemImage: "slider.horizontal.3")
                .font(.system(size: NXFont.title, weight: .semibold))
                .foregroundStyle(NXColor.text)
            // 青 → 紫，与 Hub 主按钮同一对强调色（accent / accentSecondary）。
            LinearGradient(colors: [NXColor.accent, NXColor.accentSecondary],
                           startPoint: .leading, endPoint: .trailing)
                .frame(height: 2)
                .clipShape(Capsule())
        }
    }
}

// MARK: - 画面宿主（NSViewRepresentable）

/// 把 `NXFrameSink.makeView()` 返回的原生 NSView 直接挂到 SwiftUI 上。
///
/// 【为什么必须这样】帧由主 target 每帧写 `layer.contents`，本结构体
/// `updateNSView` 永远为空 —— 每帧不产生任何 SwiftUI diff，与旧
/// `FrameHostView`（MissionConsole.swift:12239）是同一条路径。
// MARK: - 旧驾驶台宿主（P0 定案：画面区嵌入旧 ContentView 本体）

/// 旧驾驶台宿主：`view` 是 `LegacyUIPortal` 缓存的**同一个** `NSHostingView`
/// （由调用方在 5Hz 遥测循环里取一次 provider 后传入，见
/// `NXDriveTelemetry.refreshLegacyConsole`）。
///
/// 【为什么 view 由调用方传入而不是自己调 provider】
/// SwiftUI 会多次调 `makeNSView`，若在这里调 provider，重复调用虽幂等
/// （返回缓存实例）但语义上等于「宿主自建视图」；由调用方先取一次再传入，
/// 本结构体只做「挂上去」这一件事，绝不自己建第二个。
private struct LegacyConsoleHost: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView {
        // 容器式裁剪（root lead 拍板）：尺寸由 SwiftUI 给（= viewport 实际可用区），
        // 容器本身裁剪 + 限制命中，溢出 bounds 的部分不参与命中测试。
        //
        // 【为什么必须】旧 UI 的 `FitToWindow` 经 `WindowSizeReader.reportIfNeeded()`
        // 读的是**承载窗口**的 `w.frame.size`（MissionConsole.swift:7830）。嵌入后
        // 读到外层主窗口（约 1200×760），按 `scale≈0.816` 算出 layoutH≈931pt，
        // 远超 viewport 实际高度（约 600pt）→ 旧 UI 内容向下溢出到顶栏，
        // 抢走「‹ 返回」的命中测试。root lead 实测：点击前后截图 sha256 完全一致。
        //
        // 只给缓存 view 加 clipsToBounds 不够：溢出可能发生在宿主自身 frame 层级，
        // 因此必须由**外层容器**承担裁剪边界。
        let container = ClippingHostView()
        container.clipsToBounds = true
        if container.layer == nil { container.wantsLayer = true }
        container.layer?.masksToBounds = true
        // 注意：**不给根容器设** `translatesAutoresizingMaskIntoConstraints = false`。
        // 根容器的尺寸由 SwiftUI 直接设 frame；关掉 autoresizing 转换却没有父约束时，
        // 它可能塌成零尺寸（整个旧驾驶台消失）。只有下面的子视图用约束。

        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate(Self.edgeConstraints(of: view, in: container))

        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // 缓存实例可能被重新挂载：确保 view 仍在容器里且唯一。
        guard let container = nsView as? ClippingHostView else { return }
        if view.superview !== container {
            view.removeFromSuperview()
            container.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate(Self.edgeConstraints(of: view, in: container))
        }
        container.clipsToBounds = true
        if container.layer != nil { container.layer?.masksToBounds = true }
    }

    /// 四边贴合容器的约束（make / update 共用，避免两处漂移）。
    private static func edgeConstraints(of child: NSView,
                                        in container: NSView) -> [NSLayoutConstraint] {
        [
            child.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            child.topAnchor.constraint(equalTo: container.topAnchor),
            child.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ]
    }
}

/// 裁剪容器：bounds 外的点命中返回 nil。
///
/// 【为什么还要显式 hitTest】部分渲染路径下 `clipsToBounds` 只裁绘制、不裁命中；
/// 显式判 bounds 是双保险，确保溢出到顶栏的那块区域把事件还给上层 SwiftUI。
private final class ClippingHostView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        // ⚠️ AppKit 约定：`hitTest(_:)` 的 point 是 **superview 坐标系**，
        // 不是本地坐标。必须先 `convert(from: superview)` 再判 `bounds`；
        // 直接 `bounds.contains(point)` 在容器不位于父视图原点时（本例正是如此：
        // 容器在顶栏下方、带 14pt 内边距）会把**合法点击全部误判为越界**，
        // 导致整个旧驾驶台点不动 —— 比原 bug 更严重。
        let localPoint = convert(point, from: superview)
        guard bounds.contains(localPoint) else { return nil }
        return super.hitTest(point)
    }
}

private struct NXFrameSinkView: NSViewRepresentable {
    let sink: any NXFrameSink

    func makeNSView(context: Context) -> NSView { sink.makeView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// 插帧/超分宿主。返回的 NSView 内部其实是 MTKView（由主 target 构造），
/// NextUI 不需要依赖 MetalKit。
private struct NXUpscaleFrameSinkView: NSViewRepresentable {
    let sink: any NXUpscaleFrameSink

    func makeNSView(context: Context) -> NSView { sink.makeView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - 低频遥测

/// 驾驶页的标量快照。
///
/// 【为什么单独一个 @Observable 而不是直接观察 source】
///   `source` 背后是 7000 行的 `DriveState`，15Hz 级字段（speed/fps）若直接进观察图
///   会每帧重绘整页。这里以 5Hz 轮询 + 本地指纹去重：值真变了才写属性，
///   写属性才触发 SwiftUI 更新。画面帧**完全不走这里**（走 NXFrameSink）。
@MainActor
@Observable
private final class NXDriveTelemetry {
    var isDriving = false
    var mode: NXDriveMode = .e2e
    var speedText = "—"
    var speedLimit: Double = 60
    var roadCondition: NXRoadCondition = .off
    var fpsText = "—"
    var takeover = false
    var captureSource = ""
    var isRecording = false
    var startFailure: String?

    /// 真实帧率文案（`/aurora_frame_v1` 的 `fpsMilli`，与 Hub 顶栏同源）。
    ///
    /// 【为什么不用 NXDriveSource.fps】用户已定案停止一切自动驾驶数据接线，
    /// `NXDriveSource` 在真实启动时为空；而帧通道 `/aurora_frame_v1` 是独立的
    /// 只读 shm（Hub 也在读），不依赖那条接线。这里只是把同一个 `fpsMilli`
    /// 格式化后缓存，**不另造第二套数据源**。
    var frameFpsText = "— Hz"

    /// 嵌入式旧驾驶台视图（P0 定案：驾驶页画面区嵌旧 ContentView 本体）。
    ///
    /// `NXPanelHooks.shared.legacyConsoleView` 由主 target 注入，返回
    /// `LegacyUIPortal` 缓存的**同一个** `NSHostingView`（幂等）。
    /// 由 5Hz 遥测循环取一次存这里（见 `refreshLegacyConsole`），
    /// body 不重复调 provider；nil → 画面区回落 frameSink / scene。
    /// 用 `!==` 只在实例真变时写，避免无谓重绘。
    var legacyConsole: NSView?

    /// 是否已经拿到真实数据源。
    ///
    /// 【为什么必须是个观察属性】宿主（主 target）可能在本视图首帧之后才写
    /// `NXDriveSourceRegistry`。`source` 本身不能进观察图（它每帧会被 push 画面），
    /// 但"有没有源"是**一次性**的低频变化：翻转这一下只为触发一次重新求值，
    /// 让画面宿主有机会挂上去。帧数据仍旧完全不经过观察图。
    var hasSource = false

    /// 上一次写进属性的值，用来跳过无变化赋值。
    private var lastFingerprint: Fingerprint?

    private struct Fingerprint: Equatable {
        let isDriving: Bool
        let mode: NXDriveMode
        let speedText: String
        let speedLimitTenths: Int
        let roadCondition: NXRoadCondition
        let fpsText: String
        let takeover: Bool
        let captureSource: String
        let isRecording: Bool
    }

    /// 启动请求时刻。用于「点了没反应」检测：超过 2.5s 仍未 isDriving 就报原因。
    private var startRequestedAt: Date?

    func reset() {
        lastFingerprint = nil
        startRequestedAt = nil
        startFailure = nil
    }

    func clearStartFailure() {
        startFailure = nil
    }

    /// 记录一次启动请求，交给 `run` 里的轮询判定成败。
    func awaitStartResult() {
        startRequestedAt = Date()
        startFailure = nil
    }

    /// 5Hz 轮询。只在视图存活期间运行（`.task` 会随视图消失自动取消）。
    /// `provider` 每拍重新求值：宿主晚注入时能自动接上，不需要观察图参与。
    func run(provider: @MainActor () -> (any NXDriveSource)?) async {
        while !Task.isCancelled {
            // 帧率与驾驶数据源无关：用户已叫停驾驶数据接线，但
            // /aurora_frame_v1 是独立的只读帧通道（Hub 也在读同一路），
            // 所以每拍都要采样，不能只在 source 存在时才刷新。
            refreshFrameFps()
            // 旧驾驶台本体：provider 幂等（返回 LegacyUIPortal 缓存的同一个视图），
            // 每拍取一次成本只是读一个弱引用缓存；实例变了才写状态。
            refreshLegacyConsole()
            if let source = provider() {
                if !hasSource { hasSource = true }
                sync(source: source)
            } else if hasSource || lastFingerprint != nil {
                hasSource = false
                reset()
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// 采样引擎真实帧率：`/aurora_frame_v1` 头部的 `fpsMilli`。
    ///
    /// 与 Hub 顶栏 `NXHubLiveData.refreshFrameSample`（NextHubView.swift:470）
    /// 同一来源、同一格式化口径（四舍五入到整数 Hz）。`fpsMilli == 0` 表示
    /// 引擎尚未测量，通道不存在时 sample 为 nil —— 两者都显示 "— Hz"，
    /// 绝不写死数字、也不冒充 0Hz。
    private func refreshFrameFps() {
        let text: String
        if let sample = NXFrameProbe.sample(), sample.fpsMilli > 0 {
            text = String(format: "%.0f Hz", Double(sample.fpsMilli) / 1000.0)
        } else {
            text = "— Hz"
        }
        // 只在真的变化时写：fpsMilli 由引擎 1Hz 心跳更新，避免无谓重绘。
        if frameFpsText != text { frameFpsText = text }
    }

    /// 取嵌入式旧驾驶台视图（P0 定案）。
    ///
    /// provider 由主 target 注入，返回 `LegacyUIPortal` 缓存的同一个
    /// `NSHostingView`（幂等，绝不建第二个 `ContentView`）。
    /// 用 `!==` 比对：实例没变就不写状态，宿主晚注入时下一拍自动接上。
    private func refreshLegacyConsole() {
        let view = NXPanelHooks.shared.legacyConsoleView?()
        if view !== legacyConsole { legacyConsole = view }
    }

    private func sync(source: any NXDriveSource) {
        // 速度：后端 -1 / 0 都是「未上报」哨兵，必须显示 "—" 而不是 0。
        let speed: String
        if let kmh = source.speedKmh, kmh > 0 {
            speed = kmh >= 100 ? String(format: "%.0f", kmh) : String(format: "%.1f", kmh)
        } else {
            speed = "—"
        }

        // 推理频率：0 = 尚未测量（DriveState.fps 注释），显示 "—"。
        let fps: String
        if let value = source.fps, value > 0 {
            fps = String(format: "%.1f Hz", value)
        } else {
            fps = "— Hz"
        }

        let fp = Fingerprint(
            isDriving: source.isDriving,
            mode: source.driveMode,
            speedText: speed,
            speedLimitTenths: Int((source.speedLimitKmh * 10).rounded()),
            roadCondition: source.roadCondition,
            fpsText: fps,
            takeover: source.takeoverActive,
            captureSource: source.captureSourceLabel,
            isRecording: source.isRecording
        )

        if fp != lastFingerprint {
            lastFingerprint = fp
            isDriving = fp.isDriving
            mode = fp.mode
            speedText = fp.speedText
            speedLimit = Double(fp.speedLimitTenths) / 10
            roadCondition = fp.roadCondition
            fpsText = fp.fpsText
            takeover = fp.takeover
            captureSource = fp.captureSource
            isRecording = fp.isRecording
        }

        // 启动失败检测：startDriving() 的 5 个前置检查只设 driveStatus 不抛错，
        // 超过 2.5s 仍未进入驾驶态即为失败。原因优先取日志旁路里的最近一条
        // DRIVE-START 失败行（failDriveStart 会记 `failed=reason`）。
        if let requestedAt = startRequestedAt {
            let elapsed = Date().timeIntervalSince(requestedAt)
            if source.isDriving {
                startRequestedAt = nil
                startFailure = nil
            } else if elapsed > 2.5 {
                startRequestedAt = nil
                startFailure = Self.failureReason(from: source.recentLogs)
            }
        }
    }

    /// 从日志里挑失败原因。
    ///
    /// ⚠️【已知缺口，需桥接层补接口】`startDriving()` 的 5 个前置检查
    ///   （启动器忙 / 未选游戏窗口 / 屏幕录制权限 / 输入监控权限 / 输入监听未就绪）
    ///   失败时**只写 `driveStatus` 就 return，一行日志都不记**。而
    ///   `NXDriveSource` 目前没有暴露 `driveStatus`，所以本文件读不到那句话，
    ///   只能给出按检查项逐条列出的兜底文案。桥接层补上 `driveStatus` 后，
    ///   这里应优先显示后端原文（真正的原因，含权限弹窗提示）。
    private static func failureReason(from logs: [NXLogEntry]) -> String {
        // failDriveStart 走的是 logDriveStart("failed=…")，这条能拿到精确原因。
        for entry in logs.reversed() {
            guard entry.text.contains("DRIVE-START") else { continue }
            if let range = entry.text.range(of: "failed=") {
                return String(entry.text[range.upperBound...])
            }
        }
        return "启动前置检查未通过，常见原因："
            + "① 未授予「屏幕录制」权限 ② 未授予「输入监控」权限 "
            + "③ 未选择游戏窗口 / 启动器仍在连接 ④ 输入监听未就绪。"
            + "详情见诊断面板。"
    }
}
