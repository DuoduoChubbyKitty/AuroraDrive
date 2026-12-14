// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NextComponents.swift — 新 UI 基础组件
//
//  · 胶囊 / 指标 / 分区卡 / 键值行
//  · 长条卡（合成层低亮慢扫；点击亮扫 0.58s，立即进入）
//  · 决策日志窗口（等宽、按模块着色、自动滚底）
//  · 四向汇聚效果（进入自动驾驶时 0.72s，汇聚完切页）
//
//  设计约束：所有可点元素都有真实动作（哪怕只是改 Mock），不留伪按钮。

import SwiftUI
import Foundation
import AppKit
import QuartzCore

// MARK: - 离屏渲染模式

/// 离屏出图（`--shot`）检测。
///
/// 【为什么需要】`ImageRenderer` **不绘制 `ScrollView` 内容**（本项目多处已记录：
///   `NextMapOverlay.swift:275`、`MapWindow.swift:536`、`NextPanels.swift:93`）。
///   决策日志窗口要在真实窗口里可滚动，就必须用 `ScrollView`；但同一个视图在
///   `--shot` 离屏出图时会被渲染成空白。因此组件需要知道「这一帧是离屏还是真实窗口」。
///
/// 【判据为什么不新造开关】本项目唯一的 NextUI 离屏出图入口是
///   `AuroraNextUIPreview --shot`（`NextUIPreviewApp.swift:9`），进程参数里带
///   `--shot` 即离屏。沿用这个既有约定，新增零接线成本。
///
/// 【为什么是 `static let` 而不是可写 var】值不可变 ⇒ 无并发问题，也不会出现
///   「调用方忘记复位 → 真实窗口误走固定 VStack」这类回归。代价是它只在进程启动
///   时判定一次：同一进程内既出图又开窗的场景不存在（预览程序的 `--shot` 分支
///   渲染完即 `terminate`）。
public enum NXRenderMode {
    /// true = 当前进程是 `--shot` 离屏出图模式。
    public static let isOffscreen: Bool =
        ProcessInfo.processInfo.arguments.contains("--shot")
}

// MARK: - 状态点 / 胶囊

public struct NXStatusDot: View {
    public let color: Color
    public var size: CGFloat = 7
    public init(_ color: Color, size: CGFloat = 7) { self.color = color; self.size = size }
    public var body: some View {
        Circle().fill(color).frame(width: size, height: size)
            .shadow(color: color.opacity(0.7), radius: 3)
    }
}

public struct NXChip: View {
    public let icon: String?
    public let text: String
    public var tint: Color = NXColor.textSecondary
    public var dot: Color? = nil
    public var accent: Bool = false
    public var background: Color? = nil

    public init(icon: String? = nil, text: String, tint: Color = NXColor.textSecondary,
                dot: Color? = nil, accent: Bool = false, background: Color? = nil) {
        self.icon = icon; self.text = text; self.tint = tint
        self.dot = dot; self.accent = accent; self.background = background
    }

    public var body: some View {
        HStack(spacing: 5) {
            if let dot { NXStatusDot(dot) }
            else if let icon {
                Image(systemName: icon).font(.system(size: NXFont.micro, weight: .medium))
            }
            Text(text).font(.system(size: NXFont.micro, weight: .medium))
        }
        .foregroundStyle(accent ? NXColor.accent : tint)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background {
            RoundedRectangle(cornerRadius: NXMetrics.radiusS, style: .continuous)
                .fill(background ?? Color.white.opacity(0.055))
        }
        .overlay {
            RoundedRectangle(cornerRadius: NXMetrics.radiusS, style: .continuous)
                .strokeBorder(accent ? NXColor.accent.opacity(0.35) : NXColor.hairline, lineWidth: 1)
        }
    }
}

// MARK: - 指标

public struct NXMetric: View {
    public let value: String
    public let unit: String
    public let label: String
    public var tint: Color = NXColor.text
    public init(value: String, unit: String, label: String, tint: Color = NXColor.text) {
        self.value = value; self.unit = unit; self.label = label; self.tint = tint
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: NXFont.hero, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                    .contentTransition(.numericText())
                Text(unit).font(.system(size: NXFont.micro)).foregroundStyle(NXColor.textTertiary)
            }
            Text(label).font(.system(size: NXFont.micro)).foregroundStyle(NXColor.textTertiary)
        }
    }
}

// MARK: - 分区卡 / 行

public struct NXSectionCard<Content: View>: View {
    public let title: String
    public let icon: String
    @ViewBuilder public let content: Content

    public init(title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.title = title; self.icon = icon; self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(title, systemImage: icon)
                .font(.system(size: NXFont.caption, weight: .semibold))
                .foregroundStyle(NXColor.textSecondary)
            content
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: NXMetrics.radiusM, style: .continuous)
                .fill(Color.white.opacity(0.055))
        }
        .overlay {
            RoundedRectangle(cornerRadius: NXMetrics.radiusM, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        }
    }
}

public struct NXKVRow: View {
    public let key: String
    public let value: String
    public var valueColor: Color = NXColor.text
    public init(_ key: String, _ value: String, valueColor: Color = NXColor.text) {
        self.key = key; self.value = value; self.valueColor = valueColor
    }
    public var body: some View {
        HStack(spacing: 8) {
            Text(key).font(.system(size: NXFont.micro)).foregroundStyle(NXColor.textTertiary)
            Spacer(minLength: 8)
            Text(value).font(.system(size: NXFont.micro, weight: .medium))
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
        }
    }
}

public struct NXToggleRow: View {
    public let key: String
    @Binding public var isOn: Bool
    public init(_ key: String, isOn: Binding<Bool>) { self.key = key; self._isOn = isOn }
    public var body: some View {
        HStack {
            Text(key).font(.system(size: NXFont.micro)).foregroundStyle(NXColor.textTertiary)
            Spacer()
            Toggle("", isOn: $isOn).labelsHidden().toggleStyle(.switch)
                .controlSize(.mini).tint(NXColor.accent)
        }
    }
}

// MARK: - 常驻流光

extension EnvironmentValues {
    @Entry var nxHubCovered = false
}

struct NXSlowSweep: View {
    enum Style: Hashable {
        case preview, enter, card
    }
    let style: Style

    var body: some View {
        if !NXRenderMode.isOffscreen {
            NXLightBand(style: style)
                .id(style)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct NXLightBand: NSViewRepresentable {
    let style: NXSlowSweep.Style
    @Environment(\.nxHubCovered) private var covered

    func makeNSView(context: Context) -> BandView { BandView(style: style) }
    func updateNSView(_ view: BandView, context: Context) {
        if view.isHidden != covered { view.isHidden = covered }
    }

    // Only the narrow gradient moves. SwiftUI never observes the animation phase.
    final class BandView: NSView {
        private let band = CAGradientLayer()
        private let key = "aurora.sweep"
        private var visibility: NSKeyValueObservation?
        private let duration: Double
        private let widthFraction: CGFloat
        private let travel: ClosedRange<CGFloat>
        private let style: NXSlowSweep.Style
        private var firstSweep: CFTimeInterval?

        init(style: NXSlowSweep.Style) {
            self.style = style
            // The original SwiftUI offset is in container widths, not gradient widths.
            // Each card draws its own period once; the offscreen lead-in staggers arrival.
            switch style {
            case .enter:
                (duration, widthFraction) = (3.4, 0.42)
                travel = (-1.9 * 0.42)...(3.3 * 0.42)
            case .preview:
                (duration, widthFraction) = (8.5, 0.46)
                travel = (-1.3 * 1.4)...(1.5 * 1.4)
            case .card:
                (duration, widthFraction) = (.random(in: 5.2...9.7), 0.56)
                travel = (-1.2 * 1.5)...(1.5 * 1.5)
            }
            super.init(frame: .zero)
            let isButton = style == .enter
            wantsLayer = true
            layer?.masksToBounds = true
            layer?.cornerCurve = .continuous
            layer?.cornerRadius = isButton ? NXMetrics.radiusButton : NXMetrics.radiusL
            let leading = isButton ? NSColor.white : NSColor(NXColor.auroraViolet)
            let trailing = isButton ? NSColor.white : NSColor(NXColor.auroraTeal)
            let highlight: CGFloat = isButton ? 0.55 : (style == .preview ? 0.42 : 0.28)
            let tint: CGFloat = isButton ? 0.12 : (style == .preview ? 0.42 * 0.38 : 0.11)
            band.colors = [leading.withAlphaComponent(0).cgColor, leading.withAlphaComponent(highlight).cgColor,
                           trailing.withAlphaComponent(tint).cgColor, trailing.withAlphaComponent(0).cgColor]
            band.startPoint = CGPoint(x: 0, y: 0.5)
            band.endPoint = CGPoint(x: 1, y: 0.5)
            if isButton {
                band.setAffineTransform(CGAffineTransform(a: 1, b: 0, c: -0.36, d: 1, tx: 0, ty: 0))
            }
            layer?.addSublayer(band)
        }

        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            let event = NSWindow.didChangeOcclusionStateNotification
            center.removeObserver(self, name: event, object: nil)
            // orderOut can precede the occlusion notification by several frames.
            visibility = window?.observe(\.isVisible) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.syncSweep() }
            }
            if let window {
                center.addObserver(self, selector: #selector(visibilityChanged), name: event, object: window)
            }
            syncSweep()
        }

        @objc private func visibilityChanged(_ note: Notification) { syncSweep() }
        override func viewDidHide() { super.viewDidHide(); syncSweep() }
        override func viewDidUnhide() { super.viewDidUnhide(); syncSweep() }
        override func layout() { super.layout(); syncSweep() }

        private func syncSweep() {
            guard !bounds.isEmpty, !isHiddenOrHasHiddenAncestor, let window,
                  window.isVisible, !window.isMiniaturized, window.occlusionState.contains(.visible) else {
                band.removeAnimation(forKey: key)
                return
            }
            let size = CGSize(width: bounds.width * widthFraction, height: bounds.height)
            guard band.bounds.size != size || band.animation(forKey: key) == nil else { return }
            let started = NXHubTiming.start()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            band.bounds = CGRect(origin: .zero, size: size)
            band.position = CGPoint(x: travel.lowerBound * bounds.width + size.width / 2, y: bounds.midY)
            let sweep = CABasicAnimation(keyPath: "position.x")
            sweep.fromValue = band.position.x
            sweep.toValue = travel.upperBound * bounds.width + size.width / 2
            sweep.duration = duration
            sweep.timingFunction = CAMediaTimingFunction(name: style == .enter ? .easeInEaseOut : .linear)
            let cycle: CAAnimation
            if style == .enter {
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.keyTimes = [0, 0.14, 0.55, 1]
                fade.values = [0, 1, 0.55, 0]
                fade.duration = duration
                let group = CAAnimationGroup()
                group.animations = [sweep, fade]
                group.duration = duration
                cycle = group
            } else {
                cycle = sweep
            }
            cycle.repeatCount = .infinity
            // Preserve each band's phase through live resize and orderOut/orderFront.
            let startTime = firstSweep ?? CACurrentMediaTime()
            firstSweep = startTime
            cycle.beginTime = band.convertTime(startTime, from: nil)
            band.add(cycle, forKey: key)
            CATransaction.commit()
            NXHubTiming.end("sweep_start", started)
        }
    }
}

// MARK: - 长条卡

public struct NXBarCard: View {
    public let item: NXBarItem
    public var onTap: () -> Void

    @State private var litPhase: CGFloat = -1.4
    @State private var lit = false

    public init(item: NXBarItem, onTap: @escaping () -> Void) {
        self.item = item; self.onTap = onTap
    }

    public var body: some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: NXMetrics.radiusS, style: .continuous)
                    .fill(Color.white.opacity(0.07))
                    .overlay(RoundedRectangle(cornerRadius: NXMetrics.radiusS, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
                Image(systemName: item.icon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(NXColor.accent)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).font(.system(size: NXFont.body, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                Text(item.subtitle).font(.system(size: NXFont.micro))
                    .foregroundStyle(NXColor.textTertiary)
            }
            .frame(minWidth: 120, alignment: .leading)

            HStack(spacing: 5) {
                ForEach(Array(item.chips.enumerated()), id: \.offset) { i, chip in
                    NXChip(text: chip, accent: i == 0)
                }
            }

            Spacer(minLength: 6)

            HStack(spacing: 5) {
                NXStatusDot(item.statusColor)
                Text(item.status).font(.system(size: NXFont.micro)).foregroundStyle(NXColor.textTertiary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(NXColor.textTertiary)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
        // 网页版 `.card.bar{min-height:84px; padding:13px 16px}`（index.html:338）。
        // 旧值 62/10/13 把整行长条压成一条细线，是「比例怪」的主要来源之一：
        // 三条长条 + 一个 208 高的主区，在 800 高窗口里视觉重量全压在顶部。
        .frame(minHeight: 84)
        .background {
            RoundedRectangle(cornerRadius: NXMetrics.radiusL, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [.white.opacity(0.055), .white.opacity(0.025)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                )
        }
        .overlay {
            RoundedRectangle(cornerRadius: NXMetrics.radiusL, style: .continuous)
                .strokeBorder(lit ? NXColor.accent.opacity(0.55) : NXColor.hairline, lineWidth: 1)
        }
        .overlay { sweepLayers }
        .clipShape(RoundedRectangle(cornerRadius: NXMetrics.radiusL, style: .continuous))
        .shadow(color: .black.opacity(NXShadow.cardOpacity),
                radius: NXShadow.cardRadius, y: NXShadow.cardY)
        .overlay { NXSlowSweep(style: .card).blendMode(.plusLighter) }
        .contentShape(Rectangle())
        .onTapGesture(perform: fire)
    }

    private var sweepLayers: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                // 点击亮扫
                LinearGradient(colors: [.clear,
                                        NXColor.auroraViolet.opacity(0.96),
                                        NXColor.auroraTeal.opacity(0.72),
                                        .clear],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: geo.size.width * 0.52)
                    .offset(x: litPhase * geo.size.width * 1.6)
                    .opacity(lit ? 1 : 0)
                    .blendMode(.plusLighter)
            }
            .allowsHitTesting(false)
        }
    }

    private func fire() {
        guard !lit else { return }
        lit = true
        withAnimation(.easeOut(duration: NXMetrics.durSweepLit)) { litPhase = 1.7 }
        onTap()
        DispatchQueue.main.asyncAfter(deadline: .now() + NXMetrics.durSweepLit) {
            lit = false
            litPhase = -1.4
        }
    }
}

// MARK: - 决策日志窗口

public struct NXLogWindow: View {
    @Bindable public var model: NXModel
    public init(model: NXModel) { self.model = model }

    public var body: some View {
        VStack(spacing: 0) {
            // 标题栏
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Circle().fill(Color(red: 1, green: 0.37, blue: 0.34)).frame(width: 7, height: 7)
                    Circle().fill(Color(red: 1, green: 0.74, blue: 0.18)).frame(width: 7, height: 7)
                    Circle().fill(Color(red: 0.16, green: 0.78, blue: 0.25)).frame(width: 7, height: 7)
                }
                Text("决策日志 · aurora")
                    .font(NXFont.mono(NXFont.micro))
                    .foregroundStyle(NXColor.textTertiary)
                Spacer()
                Button("清屏") {
                    // 只清 `model.logs` 不够：下一拍 4Hz 搬运会把采集端里的旧行再搬回来。
                    // 采集端 `clear()` 不重置总数，故 `deliveredLogCount` 仍等于当前 count，
                    // 清空后不会回填；新日志到达仍按增量追加。
                    NXPanelHooks.shared.clearLogs?()
                    model.logs.removeAll()
                }
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundStyle(NXColor.textTertiary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.05)))
            }
            .padding(.horizontal, 10).frame(height: 28)
            .background(Color.white.opacity(0.03))
            .overlay(alignment: .bottom) {
                Rectangle().fill(NXColor.hairlineSoft).frame(height: 1)
            }

            // 日志流。
            //
            // 【真实窗口 = 可滚动（自动滚底）】ScrollView + ScrollViewReader：
            // 新行到达时滚到底部，一屏可看 12–15 行以上（字号 9/8.5、行距 1.5）。
            // 【离屏出图 = 固定 VStack 回退】`ImageRenderer` 不绘制 ScrollView
            // 内容（`NXRenderMode.isOffscreen` 注释里的既有记录），`--shot` 出图
            // 必须仍能看到日志行，故离屏时回退为「最近 N 条固定显示」。
            //   · 离屏固定版的显示条数与真实窗口不同：评论区写清两边的口径，
            //     避免「预览看不到滚动效果」被误判成回归。
            // 【更新时机】ScrollViewReader 的 scrollTo 挂在 `onChange(of: model.logs.count)`：
            // 新增行（含清屏后第一批）都会触发。不用 `.onAppear` —— 离屏模式
            // 不触发 onAppear 且走固定分支，真实窗口首次进入时 count 为 0 本就不滚动。
            if NXRenderMode.isOffscreen {
                // 离屏出图：固定 VStack，最近 14 条（不滚动，避免空白）。
                VStack(alignment: .leading, spacing: 2) {
                    if model.logs.isEmpty {
                        Text("等待决策 / 定位日志…")
                            .font(NXFont.mono(8.5))
                            .foregroundStyle(NXColor.textTertiary)
                    }
                    ForEach(model.logs.suffix(14)) { line in
                        logRow(line)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                // 真实窗口：可滚动 + 自动滚底。
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: true) {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            if model.logs.isEmpty {
                                Text("等待决策 / 定位日志…")
                                    .font(NXFont.mono(8.5))
                                    .foregroundStyle(NXColor.textTertiary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            ForEach(model.logs) { line in
                                logRow(line)
                                    .id(line.id)
                            }
                        }
                        .padding(.horizontal, 10).padding(.vertical, 7)
                    }
                    .onChange(of: model.logs.count) { _, _ in
                        // 新行到达自动滚底；只看 count 不看最后一条内容，
                        // 避免「内容相同但 id 不同」的行不触发（真实日志每行都新分配 id）。
                        if !model.logs.isEmpty {
                            withAnimation(.easeOut(duration: 0.15)) {
                                proxy.scrollTo(model.logs[model.logs.count - 1].id, anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
        .background(Color(red: 0.02, green: 0.027, blue: 0.047))
        .clipShape(RoundedRectangle(cornerRadius: NXMetrics.radiusL, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: NXMetrics.radiusL, style: .continuous)
                .strokeBorder(NXColor.hairline, lineWidth: 1)
        }
        .shadow(color: .black.opacity(NXShadow.panelOpacity),
                radius: NXShadow.panelRadius, y: NXShadow.panelY)
    }

    /// 单行日志：时间 / 模块 / 正文。字 9/8.5、行距 1.5（比旧 9.5/10 更紧，
    /// 一屏至少 12–15 行，仍可读 —— 正文 ≥8.5pt 是全页最小字号下限）。
    private func logRow(_ line: NXLogLine) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(line.time)
                .font(NXFont.mono(9))
                .foregroundStyle(NXColor.textTertiary.opacity(0.6))
            Text(line.tag)
                .font(NXFont.mono(9, weight: .bold))
                .foregroundStyle(line.tagColor)
                .frame(width: 26, alignment: .leading)
            Text(line.text)
                .font(NXFont.mono(8.5))
                .foregroundStyle(NXColor.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .lineSpacing(1.5)
    }
}

// MARK: - 四向汇聚（进入自动驾驶）

public struct NXConvergeOverlay: View {
    public let active: Bool
    public init(active: Bool) { self.active = active }

    public var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                // 中心爆发
                RadialGradient(colors: [Color(red: 0.77, green: 0.64, blue: 1).opacity(0.95),
                                        NXColor.auroraViolet.opacity(0.42),
                                        .clear],
                               center: .center, startRadius: 0, endRadius: max(w, h) * 0.42)
                    .opacity(active ? 0.95 : 0)
                    .scaleEffect(active ? 1.06 : 0.55)
                    .blur(radius: 12)

                // 左
                band(color: NXColor.auroraViolet, width: w * 0.64, height: h * 1.6, horizontal: true)
                    .offset(x: active ? -w * 0.05 : -w * 0.85)
                // 右
                band(color: NXColor.auroraViolet, width: w * 0.64, height: h * 1.6, horizontal: true)
                    .scaleEffect(x: -1, y: 1)
                    .offset(x: active ? w * 0.05 : w * 0.85)
                // 上
                band(color: NXColor.auroraViolet, width: w * 1.6, height: h * 0.64, horizontal: false)
                    .rotationEffect(.degrees(90))
                    .offset(y: active ? -h * 0.05 : -h * 0.85)
                // 下
                band(color: NXColor.auroraViolet, width: w * 1.6, height: h * 0.64, horizontal: false)
                    .rotationEffect(.degrees(-90))
                    .offset(y: active ? h * 0.05 : h * 0.85)
            }
            .opacity(active ? 1 : 0)
            .animation(.timingCurve(0.35, 0, 0.25, 1, duration: NXMetrics.durConverge), value: active)
            .allowsHitTesting(false)
        }
        .clipped()
    }

    private func band(color: Color, width: CGFloat, height: CGFloat, horizontal: Bool) -> some View {
        LinearGradient(colors: [.clear, color.opacity(0.90), NXColor.accent.opacity(0.50), .clear],
                       startPoint: horizontal ? .leading : .top,
                       endPoint: horizontal ? .trailing : .bottom)
            .frame(width: width, height: height)
            .blur(radius: 4)
    }
}
