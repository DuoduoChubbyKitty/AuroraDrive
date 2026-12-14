// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NextHubView.swift — 开始界面
//
//  · 顶栏：品牌 / 权限 / 帧率 / 定位 / 设置
//  · Hero：左预览 + 右决策日志，黄金分割 1.618 : 1
//  · 预览框右上角：真实地图缩略图（点开大地图）+ 地图小按钮 + 开始自动驾驶长条
//  · 进入自动驾驶：大按钮整行；点预览框或按钮都先四向汇聚
//  · 三条整行长条：游戏辅助 / Anomaly 子仓库 / 实体 ESP
//
//  【接线边界】NextUI 是独立 target（Package.swift 里 dependencies 为空），
//  看不见主 target 的 `CaptureEngine` / `DriveState` / `EquipChannelReader`。
//  因此本文件底部自带一个**只读**适配层 `NXHubLiveData`：
//    · 直接只读 mmap 两条真实通道（/aurora_equip_v1、/aurora_ui_v1）
//    · 扫描磁盘上的 Anomaly 插件清单与主仓库技能清单
//    · 查系统 TCC 权限（屏录 / 辅助功能）
//  适配层不写任何共享内存、不伪造数据；后端没有的量一律显示「—」或「未接入」。

import SwiftUI
import AppKit
import ApplicationServices
import Observation
import Darwin
import Dispatch

// Opt-in wall-clock samples. Default builds do no logging and install no observer.
enum NXHubTiming {
    static let enabled = ProcessInfo.processInfo.environment["AURORA_UI_TIMING"] == "1"
    static func start() -> UInt64 { enabled ? DispatchTime.now().uptimeNanoseconds : 0 }
    static func end(_ name: String, _ start: UInt64, minimum: UInt64 = 0) {
        guard start != 0 else { return }
        let duration = DispatchTime.now().uptimeNanoseconds - start
        guard duration >= minimum else { return }
        let line = "UI_TIMING \(name) start_ns=\(start) wall_ns=\(duration) main=\(Thread.isMainThread)\n"
        DispatchQueue.global(qos: .utility).async {
            FileHandle.standardError.write(Data(line.utf8))
        }
    }

    @MainActor static func observeMainLoop() -> CFRunLoopObserver? {
        guard enabled else { return nil }
        var began: UInt64 = 0
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, phase in
            if phase == .afterWaiting { began = start() }
            else { end("runloop_awake", began, minimum: 1_000_000); began = 0 }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        return observer
    }
}

/// Hub 首页的垂直布局常量。
///
/// 【为什么要有这个名字空间】task-45 的 hero 动态上限表达式需要引用「卡片硬下限」
/// 与「固定占位合计」两个数字。若把它们直接写进表达式，将来字号/间距一改就会
/// 悄悄失配且无人察觉；集中在此处可保证唯一出处。
private enum NXHubMetrics {
    /// 卡片区硬下限：3 张 NXBarCard 的 `.frame(minHeight: 84)`
    /// （NextComponents.swift:206）+ 2 个 `NXMetrics.gap`(14) = 3×84 + 2×14 = 280。
    static let cardFloor: CGFloat = 280

    /// 除 hero 与卡片区之外的固定占位合计 = 144：
    ///   statusBar 27（10pt 字行高≈12 + 上下 padding 7×2 + 1pt 分割线）
    /// + topBar 27（NXChip 11pt 行高≈13 + 上下 padding 4×2 + 边框 1）
    /// + enterButton 44（15pt 标题行高≈18 + 上下 padding 13×2）
    /// + 外层 spacing 8（topBar 与内容区之间的 1 个）
    /// + 内层 gap 28（hero / enterButton / 卡片之间 `NXMetrics.gap` 14 × 2）
    /// + 顶部 padding 10 = 144。
    static let fixedChrome: CGFloat = 144

    /// hero 的硬下限与封顶，与 hero 自身 frame 保持一致，避免两处漂移。
    static let heroFloor: CGFloat = 168
    static let heroCeiling: CGFloat = 320
    /// 有富余时 hero 的首选高度。
    static let heroIdeal: CGFloat = 240
}

struct NXHubView: View {
    @Bindable var model: NXModel
    let converging: Bool
    let onEnter: () -> Void

    /// 真实数据源（只读）。生命周期跟随视图，活动 4Hz、无帧待机 2Hz。
    @State private var live = NXHubLiveData()

    /// 本视图实际可用高度（由 body 尾部的只读 GeometryReader 写入）。
    ///
    /// ⚠️ 语义：本值 = **整页高度**，**已包含**顶部 padding 10。
    ///    `fixedChrome`（144）的构成中亦含该 10pt，故 `heroMaxHeight` 直接从总值扣减，
    ///    **勿再二次扣除**（否则每档都会少算 10pt，hero 被无谓压矮）。
    ///    实测口径：980×729 窗口 → 本值 729，heroMax = 729 − 280 − 144 = 305。
    ///
    /// 0 = 尚未测量（首帧）→ `heroMaxHeight` 会回落到 heroFloor，不会塌陷。
    /// 【为什么需要】task-45：hero 的 maxHeight 必须随可用高度收缩，否则 980×729
    /// 下它会吃满 320pt，把卡片区挤到硬下限以下、从而把 statusBar 顶出可视区。
    @State private var availableHeight: CGFloat = 0

    var body: some View {
        let covered = model.showMap || model.anomalyFull
        // 【task-45 结构性修复】statusBar 固定页脚 + 内容区弹性
        //
        // 病根（原实现）：statusBar 作为最后一个子视图挂在同一个弹性 VStack 里，
        // 而 hero（GeometryReader + maxHeight 320）会贪心吃满、卡片区又有
        // 3×84 + 2×14 = 280pt 的硬下限。两者最小高度之和一旦超过父容器提案，
        // SwiftUI 只会让整条 VStack 溢出，被推出可视区的正是最底部的 statusBar。
        // `layoutPriority(2)` 只在「同一容器内分配剩余空间」时生效，管不了
        // 「整体最小高度超出提案」这种溢出，所以那套参数无效（已证伪）。
        //
        // 修法：把 statusBar 从弹性链条里摘出来做**固定页脚** —— 它只占自身固有
        // 高度（约 27pt），不参与剩余空间分配，也就不可能被内容挤出去。
        // 内容区 layoutPriority(1)：有富余时由它吸收（hero 按 idealHeight 长），
        // 空间不足时由它先让位（hero 缩回 minHeight 168，卡片保持 84 地板）。
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                topBar
                VStack(spacing: NXMetrics.gap) {
                    hero
                    enterButton
                    // 卡片区：hero 封顶 320 后剩下的高度全部由这里吃掉。
                    // 每张卡也加 maxHeight: .infinity —— 只撑开外层容器不够：VStack 会把
                    // 固有高度的三张卡在剩余空间里居中，等于把「底部死区」变成「上下两份空白」。
                    // 让卡片各自吸收高度，才能真正吃满到 statusBar 之上。
                    VStack(spacing: NXMetrics.gap) {
                        ForEach(live.bars(for: model.anomaly)) { bar in
                            NXBarCard(item: bar) {
                                switch bar.id {
                                case "assist":  model.openDrawer(.assist)
                                // Anomaly 走全窗口大抽屉，不再是 336pt 窄抽屉。
                                case "anomaly": model.openAnomalyFull()
                                case "esp":     model.openDrawer(.diag)
                                default:        break
                                }
                            }
                            .frame(maxHeight: .infinity)
                        }
                    }
                    .frame(maxHeight: .infinity)
                }
                .padding(.horizontal, NXMetrics.padL)
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .padding(.top, 10)
            // 内容区优先拿空间：富余时吸收余量，不足时先让步（hero 缩到下限），
            // 从而保证固定页脚 statusBar 始终拿到自己的固有高度。
            .layoutPriority(1)

            // 固定页脚：只占固有高度，不参与弹性分配。
            statusBar
        }
        .frame(maxHeight: .infinity, alignment: .top)
        // 【task-45 第五条】只读测量本视图实际可用高度，供 heroMaxHeight 动态收缩。
        //
        // 【为什么用 `.background { GeometryReader }` 而不是把 body 包进 GeometryReader】
        //   GeometryReader 作为**根容器**是贪心的：它会接受任何提案并把子视图按
        //   左上角布局，可能改变现有 VStack 的宽度/对齐语义（项目里已有教训：
        //   MissionConsole.swift:7720-7722 记录了「窗口首帧拿到 0×0，0 参与除法
        //   会把整台界面压塌」）。放在 `.background` 里则**不参与布局求解**——
        //   它只被动接收宿主视图的尺寸，不向子视图提案，因此不新增任何布局风险。
        //   `Color.clear` 无固有尺寸，也不会撑大或缩小宿主。
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { availableHeight = geo.size.height }
                    .onChange(of: geo.size.height) { _, newHeight in
                        availableHeight = newHeight
                    }
            }
        }
        // A full overlay in the root ZStack does not send onDisappear to the hub.
        .environment(\.nxHubCovered, covered)
        .accessibilityHidden(covered)
        .allowsHitTesting(!covered)
        .onAppear { live.start(model: model, covered: covered) }
        .onChange(of: covered) { _, hidden in live.setCovered(hidden) }
        .onDisappear { live.stop() }
    }

    // MARK: 顶栏

    private var topBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LinearGradient(colors: [NXColor.accent, NXColor.accentSecondary],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                    Text("A").font(.system(size: 13, weight: .black)).foregroundStyle(NXColor.space0)
                }
                .frame(width: 27, height: 27)
                VStack(alignment: .leading, spacing: 0) {
                    Text("AuroraDrive").font(.system(size: NXFont.title, weight: .bold))
                    Text("自动驾驶 · 游戏辅助 · 地图定位 · 数据工具")
                        .font(.system(size: 10)).foregroundStyle(NXColor.textTertiary)
                }
            }
            Spacer(minLength: 8)
            // TCC 权限（屏录/辅助功能）：CGPreflightScreenCaptureAccess /
            // AXIsProcessTrusted 的真实结果，系统设置里授权的那类。
            NXChip(icon: live.permissionIcon, text: live.permissionText,
                   dot: live.permissionsAllGranted ? NXColor.ok : NXColor.amber)
            // 性能提权（BPF 抓包 + renice 系统服务）：独立第二枚 chip，与 TCC 无关。
            // 读主 target 注入的真实状态（NXPanelHooks.privilegeStatus → PrivilegePill）；
            // provider 为 nil（预览程序）时如实显示「权限 · 预览无数据源」。
            if live.privilegeReady == true {
                NXChip(icon: "lock.shield", text: "权限就绪", dot: NXColor.ok)
            } else if live.privilegeReady == false {
                Button { live.requestPrivilegeInstall() } label: {
                    NXChip(icon: "lock.shield", text: "点击提权", dot: NXColor.amber)
                }
                .buttonStyle(.plain)
                .help(live.privilegeDetail.isEmpty ? "点击安装系统服务并授权" : live.privilegeDetail)
            } else {
                NXChip(icon: "lock.shield", text: "权限 · 预览无数据源", dot: NXColor.textTertiary)
            }
            // 帧率：/aurora_frame_v1 头部的 fpsMilli（引擎侧真实回传），无帧时如实显示 —
            NXChip(text: live.fpsText)
            // 定位：读主 target 注入的真实状态（`NXPanelHooks.locateStatusText` →
            // `DriveState.locateStatusText`）。未注入（预览程序）时显示「定位 · 预览无数据源」。
            NXChip(text: live.locateText, dot: live.locateDot)
            Button { model.openDrawer(.settings) } label: {
                NXChip(icon: "gearshape", text: "设置")
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, NXMetrics.padL)
    }

    /// hero 的动态上限（task-45 第五条）。
    ///
    /// 公式：`可用高度 - 卡片硬下限 - 固定项`，再夹到 [168, 320]。
    /// `availableHeight == 0` 表示首帧尚未测量 → 回落 heroFloor，
    /// 宁可先小一帧，也不让 hero 贪心吃满把 statusBar 顶出去。
    private var heroMaxHeight: CGFloat {
        guard availableHeight > 0 else { return NXHubMetrics.heroFloor }
        let budget = availableHeight - NXHubMetrics.cardFloor - NXHubMetrics.fixedChrome
        return max(NXHubMetrics.heroFloor, min(NXHubMetrics.heroCeiling, budget))
    }

    // MARK: Hero（黄金分割）

    private var hero: some View {
        GeometryReader { geo in
            let total = max(geo.size.width - NXMetrics.gap, 100)
            let previewW = total * NXMetrics.goldenRatio / (NXMetrics.goldenRatio + 1)
            let logW = total - previewW
            HStack(spacing: NXMetrics.gap) {
                // 【bug 2/3 修复】预览框必须拿到**确定高度**（hero 的实际高度）。
                //
                // 原来只固定宽度：`preview` 内部 ZStack 的高度由最高子视图决定。
                // 驾驶启动后 `previewFrame` 从 nil 变成 3840×2304 的真实帧，
                // `Image(nsImage:)` 的固有尺寸会让 ZStack 撑到数千 pt，画面越过
                // 预览框铺满整窗；停止后引擎仍在发帧、图片不卸载，布局回不去。
                // 这里把高度也钉死 = 预览框是个封闭盒子，帧图只在盒内绘制。
                preview.frame(width: previewW, height: geo.size.height)
                NXLogWindow(model: model).frame(width: logW)
            }
        }
        // 【响应式】原为写死 height: 208 —— 窗口拉高时它不长大，余量全被 Spacer 吸成死区。
        // 改为 minHeight + idealHeight + maxHeight：
        //   · minHeight 168：980×729 最小窗口下的保底可读高度（低于它预览框会挤坏）；
        //   · idealHeight 240：有富余时的**首选**高度，hero 按它长而不是贪心吃满；
        //   · maxHeight 320：1280×1000 等大窗口下的封顶，避免预览区比例失衡。
        // 【task-45 关键】hero 上限随可用高度**动态收缩**，不再固定 320：
        //   可用高度 - 卡片硬下限(280) - 固定项(144) = 本尺寸下 hero 能拿到的最大值；
        //   再夹到 [heroFloor 168, heroCeiling 320]。
        // 980×729 → 729-280-144 = 305 → hero 取 305（≤320 封顶，≥168 下限），
        // 总高恰好等于容器，statusBar 完整可见。
        // 大窗口（1280×1000、1400×900）下该值超过 320，被 heroCeiling 夹回 320，
        // 保持原有「预览区不无限拉高」的视觉约束。
        .frame(minHeight: NXHubMetrics.heroFloor,
               idealHeight: NXHubMetrics.heroIdeal,
               maxHeight: heroMaxHeight)
    }

    private var preview: some View {
        ZStack {
            // 真实画面：引擎帧通道 /aurora_frame_v1 的双缓冲像素页（BGRA，与主工程
            // EngineClient.poll() 同款解析）。无帧时保持原渐变底，不伪造画面。
            if let frame = live.previewFrame {
                // 【bug 2/3 根因修复】帧图固有尺寸（3840×2304）不得撑破 hero 的 maxHeight。
                //
                // 病根：`Image(nsImage:)` 的固有尺寸是像素尺寸；`.resizable()` +
                //   `.aspectRatio(.fill)` + `.clipped()` 只裁剪**绘制**，布局尺寸仍可能
                //   超出提案。驾驶启动后 `previewFrame` 从 nil 变成真实帧，整页被顶开、
                //   下方横幅沉底；停止后引擎仍在发帧，图片不卸载，布局就回不去。
                // 修法：用 GeometryReader 读预览框真实尺寸，再显式 frame 到该尺寸并裁剪，
                //   让图片只填框、不参与外层布局求解。驾驶前后布局逐点一致。
                GeometryReader { geo in
                    Image(nsImage: frame)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
                .transition(.opacity)
            } else {
                LinearGradient(colors: [Color(red: 0.15, green: 0.18, blue: 0.30),
                                        Color(red: 0.06, green: 0.09, blue: 0.15),
                                        Color(red: 0.03, green: 0.05, blue: 0.10)],
                               startPoint: .top, endPoint: .bottom)
            }
            // 无真实帧时才画示意场景；有帧时它是游戏画面上的假框，必须隐藏。
            if live.previewFrame == nil {
                scenePath
                NXSlowSweep(style: .preview)
            }
            // 进入时四向汇聚
            NXConvergeOverlay(active: converging)

            // 顶部状态
            VStack {
                HStack(alignment: .top, spacing: 5) {
                    NXChip(text: live.isDriving ? "自动驾驶中" : "已停止",
                           dot: live.isDriving ? NXColor.ok : NXColor.textTertiary,
                           background: .black.opacity(0.3))
                    NXChip(text: "端到端 · V3", background: .black.opacity(0.3))
                    // 健康度：NextUI 无真实来源 —— 帧通道 header（偏移 0–132）没有 health 字段，
                    // 引擎 status JSON 也没有，`DriveState.health` 是主 target 进程内字段。
                    // 故如实显示「—」，不沿用 NextModel.swift:112 的 Mock 0.86。
                    NXChip(text: "健康度 —", background: .black.opacity(0.3))
                    Spacer(minLength: 4)
                    // 【缩小地图放大 + 右列重排】小地图 88 → 132（明显变大）。
                    // 关键约束：hero 是 `.frame(minHeight: 168)`，预览框上下 padding 9×2，
                    // 右列可用高度只有约 150pt。若仍竖排（132 + 地图按钮 + 开始按钮 ≈ 170pt）
                    // 会把按钮挤出预览框，等于让 980 宽的裁切缺陷（task-45）更糟。
                    // 所以改为 **横向重排**：按钮竖排在小地图左侧，右列高度 = max(132, 按钮列)，
                    // 仍 ≤150pt，不新增任何垂直溢出。
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .trailing, spacing: 6) {
                            tinyButton(icon: "map", title: "地图") { model.showMap = true }
                            startDrivingButton
                        }
                        miniMap
                    }
                }
                Spacer()
                HStack(alignment: .bottom, spacing: 7) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(speedText)
                            .font(.system(size: 24, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("km/h").font(.system(size: 10)).foregroundStyle(NXColor.textTertiary)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 9).fill(.black.opacity(0.32))
                        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(NXColor.hairline, lineWidth: 1)))
                    NXChip(text: live.locateText, dot: live.locateDot, background: .black.opacity(0.3))
                    NXChip(text: model.region, background: .black.opacity(0.3))
                    Spacer()
                }
            }
            .padding(9)
        }
        .clipShape(RoundedRectangle(cornerRadius: NXMetrics.radiusL, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: NXMetrics.radiusL, style: .continuous)
                .strokeBorder(NXColor.hairline, lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.35), radius: 16, y: 8)
        .contentShape(Rectangle())
        .onTapGesture(perform: onEnter)
        .help("点击进入自动驾驶")
    }

    private var scenePath: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: w * 0.27, y: h))
                    p.addLine(to: CGPoint(x: w * 0.42, y: h * 0.45))
                    p.addLine(to: CGPoint(x: w * 0.58, y: h * 0.45))
                    p.addLine(to: CGPoint(x: w * 0.73, y: h))
                    p.closeSubpath()
                }
                .fill(Color.white.opacity(0.05))

                Path { p in
                    p.move(to: CGPoint(x: w * 0.50, y: h))
                    p.addQuadCurve(to: CGPoint(x: w * 0.50, y: h * 0.45),
                                   control: CGPoint(x: w * 0.52, y: h * 0.72))
                }
                .stroke(NXColor.accent.opacity(0.85),
                        style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [12, 9]))

                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(NXColor.amber, lineWidth: 2)
                    .frame(width: w * 0.085, height: w * 0.085 * 0.6)
                    .position(x: w * 0.39, y: h * 0.64)
                Text("car 0.92")
                    .font(NXFont.mono(9, weight: .medium))
                    .foregroundStyle(NXColor.amber)
                    .position(x: w * 0.39, y: h * 0.64 - w * 0.034)
            }
        }
        .allowsHitTesting(false)
    }

    private var miniMap: some View {
        Button { model.showMap = true } label: {
            ZStack {
                // 真实地图缩略图：路网（route_graph.json 932 条）+ 全域点位
                // （map_locations.json 2860 点，组色）。手绘示意已删（方案 A：
                // 渲染正常但不是真地图）。组件本体见 NXRealMiniMap.swift。
                NXRealMiniMap()
                VStack {
                    Spacer()
                    Text("地图")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(NXColor.textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 2.5)
                        .background(.black.opacity(0.5))
                }
            }
            // 【放大】88×88 → 132×132（用户原话「小地图快放大一丢丢」）。
            .frame(width: 132, height: 132)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.2), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .help("点击展开大地图")
    }

    private func tinyButton(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 11, weight: .medium))
                Text(title).font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(NXColor.text)
            // 【放大】字号 9/10 → 11/12，内边距 8×4 → 11×6，点击区同步变大。
            .padding(.horizontal, 11).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.42))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.18), lineWidth: 1)))
        }
        .buttonStyle(.plain)
    }

    // MARK: 大按钮

    private var enterButton: some View {
        Button(action: onEnter) {
            HStack(spacing: 8) {
                Image(systemName: "play.fill").font(.system(size: 12, weight: .bold))
                Text("进入自动驾驶").font(.system(size: NXFont.title, weight: .bold))
                Text("端到端主驾 · 三档降级 · 接管按 WASD")
                    .font(.system(size: NXFont.micro, weight: .semibold))
                    .opacity(0.62)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
        }
        .buttonStyle(NXPrimaryButtonStyle())
        .overlay { NXSlowSweep(style: .enter) }
    }

    // MARK: 开始自动驾驶（预览框内小按钮 · 真实链路）

    /// 预览框右上：小地图（132×132）+ 其左侧竖排的「地图」按钮与本长条「▶ 开始自动驾驶」。
    ///
    /// 与下方 `enterButton` 的区别：那个是页面切换（汇聚动效后进驾驶页）；
    /// 这个走**真实链路**（`NXPanelHooks.startDriving` → `DriveState.startDriving()`），
    /// 并把 5 个前置检查的失败原因（`driveStatusText`）直接显示出来，失败绝不静默。
    /// 请求-结果状态机在 `NXHubLiveData`（`requestStartDriving` / `driveStartPhase`，
    /// 4Hz 轮询已挂 `refreshDriveStatus`）。
    private var startDrivingButton: some View {
        Button {
            // 双向：驾驶中 → 停止；否则 → 启动。停止走无条件链路（不加模式守卫）。
            if live.isDriving {
                live.requestStopDriving()
            } else {
                live.requestStartDriving()
            }
        } label: {
            VStack(spacing: 2) {
                HStack(spacing: 5) {
                    Image(systemName: live.isDriving ? "stop.fill" : "play.fill")
                        .font(.system(size: 11, weight: .bold))
                    Text(startButtonTitle)
                        .font(.system(size: 12, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                // 启动=青→紫渐变；停止=红色（NXColor.danger），让「能停下来」一眼可见。
                .background(
                    LinearGradient(colors: live.isDriving
                                     ? [NXColor.danger, NXColor.danger.opacity(0.72)]
                                     : [NXColor.accent, NXColor.accentSecondary],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .foregroundStyle(NXColor.onAccent)

                // 预览程序（hook 未注入）：如实标注，不假装可点。
                if !live.canStartDriving && !live.isDriving {
                    Text("预览无数据源")
                        .font(.system(size: 9))
                        .foregroundStyle(NXColor.textTertiary)
                }
                // 前置检查失败：显示后端原文（如「需要屏幕录制权限」）。
                if case .failed(let reason) = live.driveStartPhase {
                    Text(reason)
                        .font(.system(size: 9))
                        .foregroundStyle(NXColor.danger)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                }
            }
            // 【放大】88 → 120：与小地图成比例放大，保持长条形。不做 132 全宽：
            // 按钮列已在小地图左侧，132 会把预览框横向空间挤掉。
            .frame(width: 120)
        }
        .buttonStyle(.plain)
        // 驾驶中必须可点（否则停不下来）；未驾驶时由 startDriving 是否注入决定。
        .disabled(!live.canStartDriving && !live.isDriving)
    }

    /// 按钮主文案：驾驶中优先显示「停止自动驾驶」，否则按启动阶段变化。
    private var startButtonTitle: String {
        if live.isDriving { return "停止自动驾驶" }
        switch live.driveStartPhase {
        case .starting: return "启动中…"
        case .started:  return "已启动"
        default:        return "开始自动驾驶"
        }
    }

    // MARK: 状态条

    private var statusBar: some View {
        HStack(spacing: 10) {
            NXStatusDot(NXColor.ok, size: 5)
            Text("链路正常")
            divider
            Text("V3 推理 4.8ms · ANE")
            divider
            Text(model.region)
            divider
            Text(model.logs.last.map { "\($0.time) \($0.text)" } ?? "—")
                .lineLimit(1)
            Spacer()
            Text("录制与接管在自动驾驶页内")
        }
        .font(.system(size: 10))
        .foregroundStyle(NXColor.textTertiary)
        .padding(.horizontal, NXMetrics.padL)
        .padding(.vertical, 7)
        .overlay(alignment: .top) {
            Rectangle().fill(NXColor.hairlineSoft).frame(height: 1)
        }
    }

    private var divider: some View {
        Rectangle().fill(Color.white.opacity(0.12)).frame(width: 1, height: 9)
    }

    /// `model.speed` 是 `Int?`（nil = 未上报），直接插值会渲染成 `Optional(0)`。
    /// 与 NXDriveView.speedDisplay 同一条语义：nil 显示「—」。
    private var speedText: String {
        model.speed.map { String($0) } ?? "—"
    }
}

// MARK: - 真实数据适配层（只读）

/// Hub 首页的真实数据源。
///
/// 装备计数与 ESP 状态来自 NXAnomalyRuntime，首页直接消费最近一轮结果。
/// 【只读纪律】共享内存只 `shm_open(O_RDONLY)` + `mmap(PROT_READ)`；
/// 不创建、不写、不 unlink 任何通道（与 AnomalyShm.swift 同一条纪律）。
/// 【为什么标 @MainActor】定位/提权状态要读 `NXPanelHooks.shared` 的注入
/// provider（`locateStatusText` / `privilegeStatus` / `requestPrivilegeInstall`），
/// 该 registry 声明为 `@MainActor`。同模块的 `NXDriveTelemetry`
/// （`NextDriveView.swift:552`）就是 `@MainActor @Observable` + `@State` 持有，
/// 已在同一 target 里编译通过。Timer 挂在 main RunLoop，回调本就在主线程，
/// 标注与运行时事实一致，不是为了让编译过关而硬加的断言。
@MainActor
@Observable
final class NXHubLiveData {

    // MARK: 输出（视图直接消费）

    private var assist = AssistSnapshot.empty
    private var plugins: Int?

    func bars(for runtime: NXAnomalyRuntime) -> [NXBarItem] {
        let equip = EquipSnapshot(count: runtime.equipCount, connection: runtime.equipState)
        return Self.makeBars(assist: assist, anomaly: AnomalySnapshot(plugins: plugins, equip: equip),
                             esp: runtime.espState)
    }

    // TCC 权限（屏录/辅助功能）由后台只读检测。
    private(set) var permissionsAllGranted = false
    private(set) var permissionText = "权限检测中"
    private(set) var permissionIcon = "lock.shield"

    /// 性能提权三态：nil = provider 未注入（预览程序）；true = 已安装；false = 未安装。
    /// 由 `NXPanelHooks.privilegeStatus` 驱动（主 target 读 PrivilegePill）。
    private(set) var privilegeReady: Bool?
    /// 提权详情文案（provider 的 detail，用于 hover 提示）。
    private(set) var privilegeDetail = ""
    private(set) var fpsText = "— Hz"
    /// 定位状态文案。默认值只用于「provider 尚未注入」的预览程序；
    /// 真实运行由 `NXPanelHooks.locateStatusText` 注入（主 target 读
    /// `DriveState.locateStatusText`），见 `refreshLocateStatus()`。
    /// 【为什么不用「未接入」】那会被误读成功能没做；定位链路是通的，
    /// 只是预览进程没有数据源，故如实写「预览无数据源」。
    private(set) var locateText: String = "定位 · 预览无数据源"
    private(set) var locateDot: Color? = NXColor.textTertiary

    // MARK: 开始自动驾驶（请求 → 结果，全走 NXPanelHooks 真实链路）

    /// 「▶ 开始自动驾驶」的请求-结果状态机。
    ///
    /// 为什么需要：`DriveState.startDriving()`（AuroraDriveApp.swift:8070-8100）
    /// 的 5 个前置检查失败时**只写 driveStatus 就 return，不抛错、不写日志**。
    /// UI 若不轮询 `driveStatusText`，点了就是"没反应"。
    enum DriveStartPhase: Equatable {
        case idle                // 待机（未请求）
        case starting            // 已发请求，等结果（含 2.5s 超时兜底）
        case started             // 前置检查通过（"启动中 · …"）→ 视图切驾驶页
        case failed(String)      // 失败原因（后端原文，如「需要屏幕录制权限」）
    }

    private(set) var driveStartPhase: DriveStartPhase = .idle
    /// startDriving hook 是否已注入。预览程序（AuroraNextUIPreview）为 false
    /// → 按钮禁用并标「预览无数据源」，不假装可点。每拍刷新（注入晚于首帧时
    /// 状态也能在 ≤250ms 内跟上）。
    private(set) var canStartDriving = false
    /// 当前是否处于自动驾驶态（真实状态，来自主 target 的 `DriveState.isDriving`）。
    ///
    /// 【为什么不用 `model.driving`】`NXModel.driving` 是预览/演示用的本地开关
    /// （NextModel.swift:108），与引擎真实驾驶态无关；用它会让 chip 在真实启动后
    /// 仍显示「已停止」。这里改为每拍向主 target 查询，`nil`（预览程序）按 false。
    private(set) var isDriving = false
    /// 请求发出的时刻（.starting 阶段的超时判定用）
    private var startRequestedAt: Date?

    /// 点「▶ 开始自动驾驶」。provider 未注入时不发请求，直接进入失败态显示原因。
    func requestStartDriving() {
        guard NXPanelHooks.shared.startDriving != nil else {
            driveStartPhase = .failed("预览程序无数据源，请从真实 App 启动")
            return
        }
        startRequestedAt = Date()
        driveStartPhase = .starting
        if timer != nil { scheduleRefresh(every: 0.25) }
        NXPanelHooks.shared.startDriving?()
    }

    /// 点「■ 停止自动驾驶」。**无条件执行**，不加任何模式守卫。
    ///
    /// 【为什么不加守卫】`startDriving` 里有 `modeLock == .e2e` 守卫（避免重复切档），
    /// 但停止若复用该守卫会重现「启动后停不下来」（用户原话「根本没办法关闭」）。
    func requestStopDriving() {
        guard NXPanelHooks.shared.stopDriving != nil else {
            driveStartPhase = .failed("预览程序无数据源，请从真实 App 启动")
            return
        }
        NXPanelHooks.shared.stopDriving?()
        // 停止后把启动状态机复位，避免残留 .started/.failed 影响下次启动。
        driveStartPhase = .idle
        startRequestedAt = nil
    }

    /// 启动结果轮询（挂在 refresh() 的 4Hz 循环，与 refreshLocateStatus 同款）。
    ///
    /// 成功口径：`driveStatusText` 返回「启动中 · …」或空串（已进入驾驶态）。
    /// 「正在连接启动器窗口」是瞬态（连接完成会切换文案），等结果、超时兜底。
    /// 其余文案（需要权限 / 请先选择游戏窗口等）即失败原文，直接上屏。
    private func refreshDriveStatus() {
        let available = NXPanelHooks.shared.startDriving != nil
        if available != canStartDriving { canStartDriving = available }
        // 【必须在这两个 guard 之前】isDriving 是独立于启动状态机的实时状态：
        // 放在 guard 之后会被「非 .starting 就 return」短路，导致启动完成后
        // 永远刷不到 true，chip 与按钮都不会切到「停止自动驾驶」。
        let driving = NXPanelHooks.shared.isDriving?() ?? false
        if driving != isDriving { isDriving = driving }
        guard let provider = NXPanelHooks.shared.driveStatusText else { return }
        guard case .starting = driveStartPhase,
              let requestedAt = startRequestedAt else { return }
        let text = provider()
        if text.isEmpty || text.hasPrefix("启动中") {
            driveStartPhase = .started
            startRequestedAt = nil
        } else if text.hasPrefix("正在连接") {
            if Date().timeIntervalSince(requestedAt) > 2.5 {
                driveStartPhase = .failed("连接启动器窗口超时")
                startRequestedAt = nil
            }
        } else {
            driveStartPhase = .failed(text)
            startRequestedAt = nil
        }
    }

    private(set) var previewFrame: NSImage?

    // MARK: 决策日志（真实日志搬运：NXLogTap → model.logs）

    /// 日志搬运的目标模型（由 `start(model:)` 注入；未注入时面板保持空态）。
    /// 标 `@ObservationIgnored`：它不是视图要观察的状态，写它不该触发重绘。
    @ObservationIgnored private var logModel: NXModel?

    /// 已并入 `model.logs` 的采集条数（= `NXLogTap.count` 的已消费水位）。
    /// 只用于**判重短路**：值没变 = 没有新日志，整轮跳过，不取数组。
    @ObservationIgnored private var deliveredLogCount = 0

    /// 上一条已投递日志的 id：增量切片的锚点。
    ///
    /// 【为什么是 `NXLogEntry.id` 而不是 `NXLogLine.id`】`NXLogLine.id` 是构造时
    ///   **新生成**的 UUID（`NextModel.swift:67` 的 `let id = UUID()`），只用于
    ///   SwiftUI 行标识，与采集端条目对不上；拿它当锚点会永远匹配不到、退化成
    ///   每来一条就整份快照重追加（面板出现重复行）。必须是 `NXLogEntry.id` ——
    ///   它在 `NXLogTap` 采集侧分配一次、跨重绘不变（`NXDriveSource.swift:143`）。
    ///
    /// 【为什么不能只用条数差】先读 count、再取快照，两步之间进的新日志会被
    ///   下一拍重复追加（快照里已含它，条数差却把它算作"新增"）。用锚点切
    ///   "快照中锚点之后的部分"，与两拍的时序无关，天然去重。
    @ObservationIgnored private var lastDeliveredEntryID: UUID?

    /// `model.logs` 上限，与 `NXModel.log(_:_:_:)` 的 200 条保持一致
    /// （同时等于采集端 `NXLogTap` 的 capacity=200，见 `NextUIBridge.swift:422`）。
    private static let logLimit = 200

    /// 把真实日志搬进 `model.logs`（首页 `NXLogWindow` 读的就是它）。
    ///
    /// 【为什么要搬运】`NXLogTap` 在主 target，NextUI 是独立 target 看不见它；
    ///   注入的 `NXPanelHooks.recentLogs` 是唯一通路。`NXModel.logs` 此前只有
    ///   预览 mock 和几个导出按钮在写，真实日志从未到达面板。
    ///
    /// 【为什么每拍都调、却几乎不做事】先读一个 Int 判重；值没变立即 return，
    ///   不取数组、不建 `NXLogLine`。否则 4Hz 反复重建 200 条数组纯属浪费。
    ///
    /// 【为什么增量追加而不是整表替换】`model.log(...)` 的本地 DIAG 行
    ///   （如「日志已导出到剪贴板」）写的是同一个数组；整表替换会在下一次真实
    ///   日志到达时把它抹掉。追加 + 200 条上限同时保住两侧语义。
    ///
    /// 【并发】`recentLogs` 内部已加锁并返回一次快照；本函数只在主线程做映射，
    ///   不逐条跨线程读采集端。
    private func refreshLogs() {
        guard let model = logModel,
              let countProvider = NXPanelHooks.shared.logCount else { return }
        let count = countProvider()
        guard count != deliveredLogCount else { return }
        guard let fetch = NXPanelHooks.shared.recentLogs else { return }
        let snapshot = fetch()
        deliveredLogCount = count

        // 常见路径：锚点仍在快照里 → 只追加它之后的真实新增行。
        if let anchor = lastDeliveredEntryID,
           let anchorIndex = snapshot.lastIndex(where: { $0.id == anchor }) {
            let fresh = snapshot[snapshot.index(after: anchorIndex)...]
            guard !fresh.isEmpty else { return }
            appendLogs(fresh.map(NXHubLiveData.makeLogLine), anchor: fresh.last?.id, to: model)
            return
        }

        // 锚点不在：两种真实成因 —— ①面板清屏（`NXLogTap.clear()`，快照只剩清屏后
        // 的新行）；②4Hz 轮询长时间停摆，锚点已被 200 条容量淘汰。两种都按
        // "追加整份快照"收口：最多 200 行，随后被 200 行上限裁掉，不会无限增长。
        guard !snapshot.isEmpty else {
            lastDeliveredEntryID = nil
            return
        }
        appendLogs(snapshot.map(NXHubLiveData.makeLogLine),
                   anchor: snapshot.last?.id, to: model)
    }

    /// 追加并维持 200 条上限（与 `NXModel.log(_:_:_:)` 同口径），
    /// 同时把锚点推进到本批最后一条的**采集端 id**。
    private func appendLogs(_ lines: [NXLogLine], anchor: UUID?, to model: NXModel) {
        guard !lines.isEmpty else { return }
        model.logs.append(contentsOf: lines)
        if model.logs.count > NXHubLiveData.logLimit {
            model.logs.removeFirst(model.logs.count - NXHubLiveData.logLimit)
        }
        lastDeliveredEntryID = anchor
    }

    /// `NXLogEntry` → `NXLogLine`：只差一个 `tagColor`，按 tag 前缀着色。
    private static func makeLogLine(_ entry: NXLogEntry) -> NXLogLine {
        NXLogLine(time: entry.time, tag: entry.tag,
                  tagColor: logColor(forTag: entry.tag), text: entry.text)
    }

    /// tag → 颜色。沿用 `NXColor` 现有色板，不新造配色体系：
    ///   定位链路（LOCATE / VISUAL-LOC）→ 青玉；每帧决策（CTL）→ 绿；
    ///   采集/学习（CAPTURE / LEARN）→ 紫罗兰；其余一律次要灰。
    private static func logColor(forTag tag: String) -> Color {
        let upper = tag.uppercased()
        if upper.hasPrefix("LOCATE") || upper.hasPrefix("VISUAL") { return NXColor.auroraTeal }
        if upper.hasPrefix("CTL") { return NXColor.ok }
        if upper.hasPrefix("CAPTURE") || upper.hasPrefix("LEARN") { return NXColor.auroraViolet }
        return NXColor.textTertiary
    }

    // MARK: 轮询

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var loopObserver: CFRunLoopObserver?
    @ObservationIgnored private var privilegeTask: Task<Void, Never>?
    @ObservationIgnored private var environmentTask: Task<Void, Never>?
    @ObservationIgnored private var probeElapsed: TimeInterval = 1
    @ObservationIgnored private var bootstrap: Task<Void, Never>?
    @ObservationIgnored private var covered = false
    /// 上一次解码过的帧序号（避免同一帧在 4Hz 轮询里重复解码）。
    private var lastSampledSeq: UInt64 = 0

    func start(model: NXModel, covered: Bool = false) {
        guard bootstrap == nil, loopObserver == nil, logModel == nil else { return }
        logModel = model
        self.covered = covered
        loopObserver = NXHubTiming.observeMainLoop()

        // Start the shared drivers once, even when the app opens directly into a panel.
        bootstrap = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            NXPanelHooks.shared.bootstrapDriveRuntime?()
            self.bootstrap = nil
            if !self.covered { self.refresh() }
        }
    }

    func setCovered(_ hidden: Bool) {
        guard covered != hidden else { return }
        covered = hidden
        if hidden { pauseRefresh() }
        else if logModel != nil, bootstrap == nil { refresh() }
    }

    private func scheduleRefresh(every interval: TimeInterval) {
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate()
        let t = Timer(fire: NXClock.nextBoundary(interval), interval: interval, repeats: true) { [weak self] timer in
            // Timer 挂在 main RunLoop，回调本来就在主线程，无需再跳一次 Task。
            MainActor.assumeIsolated {
                self?.probeElapsed += timer.timeInterval
                self?.refresh()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        bootstrap?.cancel()
        bootstrap = nil
        logModel = nil
        if let loopObserver { CFRunLoopObserverInvalidate(loopObserver) }
        loopObserver = nil
        pauseRefresh()
    }

    private func pauseRefresh() {
        environmentTask?.cancel()
        environmentTask = nil
        privilegeTask?.cancel()
        privilegeTask = nil
        probeElapsed = 1
        timer?.invalidate()
        timer = nil
    }

    private func refresh() {
        guard !covered, logModel != nil else { return }
        let started = NXHubTiming.start()
        defer { NXHubTiming.end("hub", started) }
        if probeElapsed >= 1 {
            probeElapsed -= 1
            refreshEnvironment()
            refreshPrivilegeStatus()
        }

        refreshFrameSample()
        refreshLocateStatus()
        refreshDriveStatus()
        refreshLogs()
        let standby = canStartDriving && !isDriving && driveStartPhase != .starting && previewFrame == nil
        scheduleRefresh(every: standby ? 0.5 : 0.25)
    }

    // MARK: 性能提权（NXPanelHooks 注入的真实链路）

    /// 点击「提权」chip：转发主 target 注入的安装入口
    /// （`PrivilegePill.shared` 的应用内密码 sheet）。provider 为 nil 时 chip
    /// 不会渲染成可点态，故这里无需额外兜底。
    func requestPrivilegeInstall() {
        NXPanelHooks.shared.requestPrivilegeInstall?()
    }

    /// 读真实提权状态（`NXPanelHooks.privilegeStatus` → `PrivilegePill`）。
    /// nil = provider 未注入（预览程序）→ 保持 `privilegeReady == nil`，
    /// chip 渲染成「权限 · 预览无数据源」。
    private func refreshPrivilegeStatus() {
        let started = NXHubTiming.start()
        defer { NXHubTiming.end("privilege_main", started) }
        guard let provider = NXPanelHooks.shared.privilegeStatus else {
            privilegeTask?.cancel()
            privilegeTask = nil
            if privilegeReady != nil {
                privilegeReady = nil
                privilegeDetail = ""
            }
            return
        }
        guard privilegeTask == nil else { return }
        privilegeTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let started = NXHubTiming.start()
            let status = await provider()
            NXHubTiming.end("privilege_roundtrip", started)
            guard let self, !Task.isCancelled else { return }
            self.privilegeTask = nil
            if status.ready != self.privilegeReady { self.privilegeReady = status.ready }
            if status.detail != self.privilegeDetail { self.privilegeDetail = status.detail }
        }
    }

    // MARK: 定位状态（经 NXPanelHooks 注入的真实链路）

    /// 读主 target 注入的定位状态（`DriveState.locateStatusText` →
    /// `NXPanelHooks.locateStatusText`，注入见 `NextUIBridge.swift:518`）。
    ///
    /// 【点色规则】与文案关键词对应（关键词均来自 `AuroraDriveApp.swift`
    /// `locateStatusText` 的真实分支，逐条核对过）：
    ///   「已锁定」→ 绿（network / visual 两个锁定分支都含此词）
    ///   「稍旧」/「等待」→ 黄（数据稍旧 / 等待网络定位 / 已抓包等待定位数据）
    ///   其余（游戏未运行 / 抓包未就绪）→ 灰
    /// 【为什么每拍都读】provider 是纯 switch 翻译（无 IO、无遍历，
    /// 见 NextUIBridge 注释），4Hz 读取成本可忽略；且只在文案真的变化时才写属性，
    /// 不会无谓触发观察图重绘。
    /// 【provider 未注入时】保持初值「定位 · 预览无数据源」——预览程序没有
    /// 数据源是事实，但定位链路本身是通的，不写「未接入」。
    private func refreshLocateStatus() {
        guard let provider = NXPanelHooks.shared.locateStatusText else { return }
        let text = provider()
        guard text != locateText else { return }
        locateText = text
        locateDot = text.contains("已锁定") ? NXColor.ok
                 : (text.contains("稍旧") || text.contains("等待")) ? NXColor.amber
                 : NXColor.textTertiary
    }
    // MARK: 权限（系统 TCC 真实检测）

    private func refreshEnvironment() {
        guard environmentTask == nil else { return }
        environmentTask = Task(priority: .utility) { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await NXMainBundleProbe.shared.sample()
            guard let self, !Task.isCancelled else { return }
            self.environmentTask = nil
            self.applyPermissions(screen: result.screen, access: result.access)
            if self.assist != result.assist { self.assist = result.assist }
            if self.plugins != result.plugins { self.plugins = result.plugins }
        }
    }

    private func applyPermissions(screen: Bool, access: Bool) {
        let text: String
        switch (screen, access) {
        case (true, true): text = "权限就绪"
        case (false, true): text = "缺屏幕录制"
        case (true, false): text = "缺辅助功能"
        case (false, false): text = "权限未授予"
        }
        if permissionText != text { permissionText = text }
        if permissionsAllGranted != (screen && access) { permissionsAllGranted = screen && access }
    }

    // MARK: 帧率与画面（/aurora_frame_v1：头部 fpsMilli + 双缓冲像素页）

    /// 一次映射同时取「帧率」与「缩略帧」。
    ///
    /// 【为什么要合并】原来 fps 与帧各映射一次；而像素页在插帧档下是
    /// 全分辨率（可达数十 MB），每 250ms 无条件整页拷贝纯属白烧内存带宽。
    /// 这里先用头部 `frameSeq` 判断有没有新帧，没变就不拷像素。
    /// 【陈帧判定】`timestampNs` 是引擎发布时刻的单调钟；超过 2s 视为停播，
    /// 清空画面回落渐变底 —— 绝不拿陈帧冒充实时画面。
    private func refreshFrameSample() {
        guard let sample = NXFrameProbe.sample() else {
            if fpsText != "— Hz" { fpsText = "— Hz" }
            if previewFrame != nil { previewFrame = nil }
            lastSampledSeq = 0
            return
        }

        // 与 NextDriveView 用同一个 model 字段（NXDriveSource.fps）；
        // 未注入 source 时才回落帧通道头部的真实 fpsMilli。两条路径都不写死数字。
        let fps = resolveFPS(shmFPSMilli: sample.fpsMilli)
        if fps != fpsText { fpsText = fps }

        guard sample.isFresh else {
            if previewFrame != nil { previewFrame = nil }
            lastSampledSeq = sample.frameSeq
            return
        }
        guard sample.frameSeq > 0 else {
            if previewFrame != nil { previewFrame = nil }
            return
        }
        // 同一帧不重复解码：预览 4Hz 而引擎 15Hz，跳过重复帧省一次 CGImage 构造。
        guard sample.frameSeq != lastSampledSeq else { return }
        lastSampledSeq = sample.frameSeq
        previewFrame = NXFrameProbe.decodeFrame(of: sample)
    }

    /// 推理帧率：**与 `NextDriveView` 完全同源同格式** —— 都读
    /// `/aurora_frame_v1` 头部的 `fpsMilli`，都用 `%.0f` 四舍五入到整数 Hz。
    ///
    /// 【为什么不再读 `NXDriveSource.fps`】2026-12-03 22:29 `NextDriveView` 重构后，
    /// 它顶栏的帧率 chip 已改由 `NXFrameProbe.sample().fpsMilli` 驱动
    /// （`NextDriveView.swift:839-847`），`source.fps` 只剩进 `Fingerprint` 做变化检测，
    /// 不再驱动任何 chip。若 Hub 仍优先读 `source.fps` 并格式化成 `%.1f`，
    /// 两页就会出现两个不同的帧率口径 —— 这正是"各自造一套"。
    /// 故此处与其对齐：同一字段、同一格式、同样在无数据时显示「— Hz」。
    private func resolveFPS(shmFPSMilli: UInt32) -> String {
        shmFPSMilli > 0
            ? String(format: "%.0f Hz", Double(shmFPSMilli) / 1000.0)
            : "— Hz"
    }

    // MARK: 卡片组装（视觉组件复用，不新造样式）

    private static func makeBars(assist: AssistSnapshot,
                                 anomaly: AnomalySnapshot,
                                 esp: NXESPState) -> [NXBarItem] {
        let assistChips: [String]
        let assistStatus: String
        let assistColor: Color
        if let total = assist.total {
            assistChips = ["\(assist.ported ?? 0) / \(total) 已移植", "启用数见主程序", "自动拾取", "副本"]
            assistStatus = "就绪"
            assistColor = NXColor.ok
        } else {
            assistChips = ["清单未找到", "需主程序同目录运行"]
            assistStatus = "未接入"
            assistColor = NXColor.textTertiary
        }

        let anomalyChips: [String]
        let anomalyStatus: String
        let anomalyColor: Color
        if let plugins = anomaly.plugins {
            anomalyChips = ["\(plugins) 内建插件",
                            anomaly.equip.stockText,
                            anomaly.equip.connectionText,
                            "空幕配装"]
        } else {
            anomalyChips = ["插件清单未找到", anomaly.equip.stockText, anomaly.equip.connectionText]
        }
        anomalyStatus = anomaly.equip.statusText
        anomalyColor = anomaly.equip.statusColor

        let espChips: [String]
        let espStatus: String
        let espColor: Color
        switch esp {
        case .missing:
            espChips = ["未连接", "核心未加载", "不吃鼠标 · 不遮画面"]
            espStatus = "未连接"
            espColor = NXColor.textTertiary
        case .ready(let count):
            espChips = ["实体 \(count)", "危险目标高亮", "不吃鼠标 · 不遮画面"]
            espStatus = "已连接"
            espColor = NXColor.ok
        case .stale:
            espChips = ["数据过期", "危险目标高亮", "不吃鼠标 · 不遮画面"]
            espStatus = "数据过期"
            espColor = NXColor.amber
        }

        return [
            .init(id: "assist", title: "游戏辅助", subtitle: "自动化技能", icon: "sparkles",
                  chips: assistChips, status: assistStatus, statusColor: assistColor),
            .init(id: "anomaly", title: "Anomaly", subtitle: "子仓库 · 插件平台 · 下一阶段重点",
                  icon: "square.stack.3d.up", chips: anomalyChips,
                  status: anomalyStatus, statusColor: anomalyColor),
            .init(id: "esp", title: "实体 ESP", subtitle: "游戏画面浮层 · 重要功能", icon: "viewfinder",
                  chips: espChips, status: espStatus, statusColor: espColor)
        ]
    }

    // MARK: 快照类型

    struct AssistSnapshot: Equatable, Sendable {
        var total: Int?
        var ported: Int?
        static let empty = AssistSnapshot(total: nil, ported: nil)
    }

    struct EquipSnapshot {
        var count: Int?
        var connection: NXChannelState

        var stockText: String {
            guard let count else { return "库存 —" }
            return connection != .ready
                ? "库存 \(count.formatted()) · 上次快照"
                : "库存 \(count.formatted())"
        }
        var connectionText: String {
            connection == .ready ? "已连接" : connection.label
        }
        var statusText: String {
            connection == .gone ? "核心未加载 · 快照为空" : connection.label
        }
        var statusColor: Color {
            switch connection {
            case .unavailable: NXColor.textTertiary
            case .ready:     NXColor.ok
            case .stale, .dataStale, .invalidFrame: NXColor.amber
            case .gone, .incompatible: NXColor.danger
            case .waiting:   NXColor.amber
            }
        }
    }

    struct AnomalySnapshot {
        var plugins: Int?
        var equip: EquipSnapshot
    }
}

// MARK: - 帧通道只读探针（/aurora_frame_v1）

/// 只读映射引擎帧通道，解析头部 + 活动页像素。
///
/// 布局与主工程 `EngineMain.swift:110-166` 逐字段一致（协议 v3）：
///   magic 0 / version 4 / headerSize 8 / detOffset 12 / detCapacity 16 /
///   detStride 20 / frameWidth 24 / frameHeight 28 / generation 32 /
///   activePage 36 / frameSeq 40 / timestampNs 48 / detectionCount 56 /
///   flags 60 / fpsMilli 64 / enginePid 68 / pageSize 72
///   像素区偏移 = 28672（4096 头 + 20480 检测区 + 6400 掩码区，4KB 对齐）
enum NXFrameProbe {
    private static let name = "/aurora_frame_v1"
    private static let headerSize = 4096
    private static let pixelsOffset = 28672
    /// 映射长度：4096 头 + 20480 检测区 + 6400 掩码区 + 双缓冲像素页。
    /// 实测生产通道 75,530,240 B（两页 3840×2304×4）。这里给足上限，
    /// **不能**卡在 64MB —— 那会让真实通道永远被拒绝、帧永远读不到。
    private static let mapSize = 96 * 1024 * 1024

    struct FrameSample {
        let width: Int
        let height: Int
        let activePage: Int
        let frameSeq: UInt64
        let fpsMilli: UInt32
        let pageSize: Int
        /// 距引擎最后一次发布是否在 2s 内（超过即视为停播，不拿陈帧冒充实时画面）。
        let isFresh: Bool
    }

    /// 只读头部：不做任何像素拷贝。用于 4Hz 轮询里判断「有没有新帧」。
    static func sample() -> FrameSample? {
        guard let (base, size) = map() else { return nil }
        defer { munmap(UnsafeMutableRawPointer(mutating: base), size) }

        guard size >= pixelsOffset,
              base.load(fromByteOffset: 0, as: UInt32.self) == 0x4155_5246,   // "AURF"
              base.load(fromByteOffset: 4, as: UInt32.self) == 1,
              base.load(fromByteOffset: 8, as: UInt32.self) == UInt32(headerSize) else {
            return nil
        }

        let publishedNs = base.load(fromByteOffset: 48, as: UInt64.self)
        let nowNs = DispatchTime.now().uptimeNanoseconds
        // publishedNs == 0 表示引擎从未发布过；差值用 &- 防时钟回绕下溢。
        let isFresh = publishedNs > 0 && nowNs &- publishedNs < 2_000_000_000

        return FrameSample(
            width: Int(base.load(fromByteOffset: 24, as: UInt32.self)),
            height: Int(base.load(fromByteOffset: 28, as: UInt32.self)),
            activePage: Int(base.load(fromByteOffset: 36, as: UInt32.self)),
            frameSeq: base.load(fromByteOffset: 40, as: UInt64.self),
            fpsMilli: base.load(fromByteOffset: 64, as: UInt32.self),
            pageSize: Int(base.load(fromByteOffset: 72, as: UInt64.self)),
            isFresh: isFresh
        )
    }

    /// 解码活动页像素 → NSImage。只在该帧确实新鲜、且序号变化后调用。
    static func decodeFrame(of sample: FrameSample) -> NSImage? {
        let w = sample.width, h = sample.height, pageSize = sample.pageSize
        guard w > 0, h > 0, pageSize > 0,
              w <= 4096, h <= 2304, pageSize == w * h * 4,
              sample.activePage == 0 || sample.activePage == 1 else { return nil }

        guard let (base, size) = map() else { return nil }
        defer { munmap(UnsafeMutableRawPointer(mutating: base), size) }

        let offset = pixelsOffset + sample.activePage * pageSize
        guard offset + pageSize <= size else { return nil }

        // 复读 seq 防撕裂：读像素前后世代号一致才接受（与主工程同款双缓冲语义）。
        let seqBefore = base.load(fromByteOffset: 40, as: UInt64.self)
        guard seqBefore == sample.frameSeq else { return nil }
        let data = Data(bytes: base.advanced(by: offset), count: pageSize)
        let seqAfter = base.load(fromByteOffset: 40, as: UInt64.self)
        guard seqAfter == seqBefore else { return nil }

        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let provider = CGDataProvider(data: data as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                               bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: bitmapInfo, provider: provider, decode: nil,
                               shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: w, height: h))
    }

    /// 只读映射整个通道，并返回**真实映射长度**（像素越界校验依赖它）。
    ///
    /// 【为什么不用模块里的 NXShm.map】那个函数只接收 minSize 且不回报实际大小；
    /// 帧通道的像素区在 28KB 之后、总长 75.5MB，必须按 fstat 的真实长度映射，
    /// 否则按固定长度读像素会直接越界。
    private static func map() -> (UnsafeRawPointer, Int)? {
        let fd = name.withCString { nxShmOpenReadonly($0, O_RDONLY) }
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        // st_size 是 off_t(Int64)，必须显式转换后再与 Int 比较 —— 直接混比是编译错误。
        guard fstat(fd, &st) == 0, st.st_size > 0,
              st.st_size <= off_t(mapSize) else { return nil }
        let size = Int(st.st_size)
        guard let raw = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0),
              raw != UnsafeMutableRawPointer(bitPattern: -1) else { return nil }
        return (UnsafeRawPointer(raw), size)
    }
}

// MARK: - 主仓库只读探测（技能清单 / 插件清单）

/// 从运行目录向上找仓库根，只读扫描两份清单。
///
/// 【为什么扫盘而不是编译进 NextUI】技能清单在 `Sources/AuroraDrive/Agent/AIAgentPanel.swift`
/// （主 target，NextUI 看不见），插件清单是 `Anomaly/plugins/*/manifest.json` 的真实文件。
/// 扫不到就返回 nil，界面显示「未接入」，绝不回落到 Mock 数字。
package actor NXMainBundleProbe {
    // Keep blocking preflights and read-only status work off the cooperative pool.
    package static let queue = DispatchSerialQueue(label: "aurora.hub.probes", qos: .utility)
    package nonisolated var unownedExecutor: UnownedSerialExecutor { Self.queue.asUnownedSerialExecutor() }

    static let shared = NXMainBundleProbe()
    struct SkillEntry { let id: String; let ported: Bool }

    private var cachedRoot: URL?

    func sample() -> (screen: Bool, access: Bool, assist: NXHubLiveData.AssistSnapshot, plugins: Int?) {
        let start = NXHubTiming.start()
        let screen = CGPreflightScreenCaptureAccess()
        let access = AXIsProcessTrusted()
        NXHubTiming.end("tcc", start)
        let disk = NXHubTiming.start()
        let assist = skillCatalog().map { skills in
            NXHubLiveData.AssistSnapshot(total: skills.count, ported: skills.filter(\.ported).count)
        } ?? .empty
        let plugins = pluginCount()
        NXHubTiming.end("catalog", disk)
        return (screen, access, assist, plugins)
    }

    private func repoRoot() -> URL? {
        if let cachedRoot { return cachedRoot }
        // 从可执行文件所在目录与当前工作目录两条线向上找（swift run 与双击两种启动方式）。
        var candidates: [URL] = []
        if let exe = Bundle.main.executableURL {
            candidates.append(exe.deletingLastPathComponent())
        }
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath))

        for start in candidates {
            var dir = start
            for _ in 0..<8 {
                let marker = dir.appendingPathComponent("Sources/AuroraDrive/Agent/AIAgentPanel.swift")
                if FileManager.default.fileExists(atPath: marker.path) {
                    cachedRoot = dir
                    return dir
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        return nil
    }

    /// 解析 `AgentSkillLibrary.all` 里的 `AgentSkill(id: "...", ... ported: true/false` 条目。
    private func skillCatalog() -> [SkillEntry]? {
        guard let root = repoRoot() else { return nil }
        let url = root.appendingPathComponent("Sources/AuroraDrive/Agent/AIAgentPanel.swift")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }

        guard let start = text.range(of: "enum AgentSkillLibrary"),
              let end = text.range(of: "// MARK: - 统一执行通道", range: start.upperBound..<text.endIndex) else {
            return nil
        }
        let block = String(text[start.lowerBound..<end.lowerBound])
        var entries: [SkillEntry] = []
        for line in block.split(separator: "\n") {
            let s = line.trimmingCharacters(in: .whitespaces)
            guard s.hasPrefix("AgentSkill(id: ") else { continue }
            guard let idStart = s.range(of: "\""),
                  let idEnd = s.range(of: "\"", range: idStart.upperBound..<s.endIndex) else { continue }
            let id = String(s[idStart.upperBound..<idEnd.lowerBound])
            // ported 缺省 = false（源码里 AgentSkill.ported 默认值就是 false）。
            let ported = s.contains("ported: true")
            entries.append(SkillEntry(id: id, ported: ported))
        }
        return entries.isEmpty ? nil : entries
    }

    /// `Anomaly/plugins/*/manifest.json` 的真实数量。
    /// 不含 `common`（共享头文件目录）与 `deserted`（无 manifest 的归档目录）——
    /// 判据就是「目录里有没有 manifest.json」，而不是硬编码排除名单。
    func pluginCount() -> Int? {
        guard let root = repoRoot() else { return nil }
        let plugins = root.appendingPathComponent("Anomaly/plugins")
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: plugins, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return nil
        }
        var n = 0
        for child in children {
            let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            if FileManager.default.fileExists(atPath: child.appendingPathComponent("manifest.json").path) {
                n += 1
            }
        }
        return n > 0 ? n : nil
    }
}

// MARK: - POSIX shm 只读桥

@_silgen_name("shm_open")
private func nxShmOpenReadonly(_ name: UnsafePointer<CChar>, _ oflag: Int32) -> Int32
