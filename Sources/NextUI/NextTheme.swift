// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NextTheme.swift — 新 UI 设计 token（液态玻璃 · 极光配色）
//
//  【定位】新 UI 唯一视觉事实源。只负责界面，不接任何驾驶/定位/训练逻辑。
//  【为什么换掉冰蓝黑底】用户明确要求新 UI 不用旧的冰蓝 + 纯黑方案。
//    新方向 = 深空靛底 + 极光渐变光带 + 液态玻璃浮层；主强调青玉、辅强调紫罗兰。
//  【清爽的实现方式】主界面只保留「状态 / 画面 / 主操作」三件，其余功能全部
//    收进右侧二级菜单（图标 rail → 玻璃抽屉），避免面板堆叠造成的臃肿。
//  【可读性红线（针对旧 UI 审阅结论）】正文 ≥13、辅助 ≥11，不使用 <11pt；
//    次级文字透明度 ≥0.55 且仅用于非必读；关键告警双通道（图标 + 文案）。
//
//  运行环境：macOS 26+（Package platforms = .v26），液态玻璃用系统原生能力。

import SwiftUI

// MARK: - 配色

public enum NXColor {
    /// 深空底（不是纯黑）：带靛紫倾向，长时间盯屏比纯黑柔和。
    public static let space0 = Color(red: 0.043, green: 0.039, blue: 0.078) // #0B0A14
    public static let space1 = Color(red: 0.070, green: 0.062, blue: 0.122) // #12101F

    /// 极光三色：只用于背景光带与点缀，不承担正文/状态语义。
    public static let auroraTeal = Color(red: 0.176, green: 0.831, blue: 0.749)   // #2DD4BF
    public static let auroraViolet = Color(red: 0.545, green: 0.361, blue: 0.965) // #8B5CF6
    public static let auroraPink = Color(red: 0.957, green: 0.447, blue: 0.714)   // #F472B6

    /// 主强调 = 青玉；辅强调 = 紫罗兰（用于选中态/渐变端，不另立第三套强调色）。
    public static let accent = auroraTeal
    public static let accentSecondary = auroraViolet

    /// 文字：近白；次级只降透明度、不降字号。
    public static let text = Color(red: 0.957, green: 0.965, blue: 0.984) // #F4F6FB
    public static let textSecondary = text.opacity(0.72)
    public static let textTertiary = text.opacity(0.55) // 仅非必读装饰

    /// 语义状态色（与旧版路况严重度梯度一致，但换成极光系和谐色）。
    public static let ok = Color(red: 0.204, green: 0.827, blue: 0.600)    // #34D399
    public static let amber = Color(red: 0.984, green: 0.749, blue: 0.141) // #FBBF24
    public static let danger = Color(red: 0.984, green: 0.443, blue: 0.522) // #FB7185
    public static let info = accent

    /// 玻璃描边/分隔。
    public static let hairline = Color.white.opacity(0.14)
    public static let hairlineSoft = Color.white.opacity(0.08)

    /// 主按钮文字色。网页版用 #07110F（比 space0 更暗的墨绿黑），保证青玉底上的对比度。
    public static let onAccent = Color(red: 0.027, green: 0.067, blue: 0.059) // #07110F
}

// MARK: - 光影 token（对齐网页版 box-shadow 规格）
//
// 为什么要单独立这一组：SwiftUI 的 .shadow 与 CSS 的 box-shadow 参数体系不同，
// 不能照抄数值。换算关系（按 2 倍 Retina 出图实测对齐）：
//   CSS `0 Ypx Bpx rgba(...)` → SwiftUI `.shadow(radius: B/2, y: Y/2)`
//   因为 CSS 的 blur 半径是「高斯标准差 ×2」，而 SwiftUI 的 radius 约等于标准差。
// 内高光 `inset 0 1px 0` 在 SwiftUI 里没有对应能力，改用顶部白色描边代替。
public enum NXShadow {
    /// 卡片：网页版 `0 12px 30px rgba(0,0,0,.30)` + `inset 0 1px 0 rgba(255,255,255,.10)`
    public static let cardRadius: CGFloat = 15
    public static let cardY: CGFloat = 6
    public static let cardOpacity: Double = 0.30

    /// 预览框/日志窗：网页版 `0 16px 40px rgba(0,0,0,.36~.40)`
    public static let panelRadius: CGFloat = 20
    public static let panelY: CGFloat = 8
    public static let panelOpacity: Double = 0.38

    /// 抽屉：网页版 `-24px 0 60px rgba(0,0,0,.45)`
    public static let drawerRadius: CGFloat = 30
    public static let drawerX: CGFloat = -12
    public static let drawerOpacity: Double = 0.45

    /// 主按钮辉光：网页版 `0 10px 28px rgba(45,212,191,.28)`——这是「有光」的关键，
    /// 缺了它按钮就变成一块死板的纯色贴纸（原实现正是如此）。
    public static let accentGlowRadius: CGFloat = 14
    public static let accentGlowY: CGFloat = 5
    public static let accentGlowOpacity: Double = 0.28
}

// MARK: - 字号（封闭阶梯，只升不降；下限 11）

public enum NXFont {
    public static let micro: CGFloat = 11    // 辅助标签（旧 UI 的 7.5–9.5pt 全部抬到这里）
    public static let caption: CGFloat = 12
    public static let body: CGFloat = 13     // 正文
    public static let title: CGFloat = 15
    public static let headline: CGFloat = 17
    public static let hero: CGFloat = 34     // 速度等大数字

    public static func mono(_ size: CGFloat = body, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

// MARK: - 圆角 / 间距 / 动效

public enum NXMetrics {
    // 圆角对齐网页版 index.html：
    //   .pill / .hbtn 8（:74, :96） · .panel-card 13（:431） · .card 20（:7, :159）
    //   .enter-btn 单独用 14（:149），见 radiusButton——不与面板卡混用，
    //   避免为了一个按钮把别人负责的面板圆角也带偏。
    public static let radiusS: CGFloat = 8    // .pill / .hbtn
    public static let radiusM: CGFloat = 13   // .panel-card
    public static let radiusButton: CGFloat = 14  // .enter-btn
    public static let radiusL: CGFloat = 20   // var(--radius) 卡片
    public static let radiusXL: CGFloat = 26

    public static let padS: CGFloat = 8
    public static let padM: CGFloat = 14
    public static let padL: CGFloat = 20

    public static let drawerWidth: CGFloat = 336   // 二级菜单抽屉
    public static let railWidth: CGFloat = 60      // 右侧图标栏
    /// 卡片间距 14 而非 12：网页版 `--gap:14px`，原 12 让整页显得「挤在一起」。
    public static let gap: CGFloat = 14

    /// 黄金分割：预览 : 决策日志 = 1.618 : 1
    public static let goldenRatio: CGFloat = 1.618

    public static let durFast: Double = 0.16
    public static let durBase: Double = 0.24
    /// 点击功能：亮扫一遍后进入
    public static let durSweepLit: Double = 0.58
    /// 进入自动驾驶：四向汇聚
    public static let durConverge: Double = 0.72
    /// 大抽屉滑入：整窗位移是窄抽屉（336pt）的 3～4 倍，
    /// 沿用 durBase 0.24s 会显得「硬切」——位移越大，同样的时长角速度越高。
    public static let durDrawerIn: Double = 0.42
    /// 大抽屉滑出：比滑入短 0.10s。收回是「确认动作」，拖沓会被读成卡顿。
    public static let durDrawerOut: Double = 0.32
    // 禁止 repeatForever（旧 UI 有 5 处常驻脉冲导致 WindowServer 负载，新 UI 不继承）。
}

// MARK: - 动效曲线
//
// 【为什么不新造曲线】NextUI 已有两条缓动事实源：
//   · 四向汇聚 `.timingCurve(0.35, 0, 0.25, 1)`（NextComponents.swift:388）
//   · 抽屉 / 页面切换 `.easeInOut(duration: durBase)`（NextRootView.swift:59-61）
// 大抽屉整窗滑入的位移量远大于窄抽屉，用 easeInOut 会在中段达到很高的峰值速度，
// 观感是「甩」。这里沿用汇聚那条 0.35/0/0.25/1（起步缓、收尾长），只把时长拉长，
// 于是整窗位移的峰值速度与窄抽屉接近 —— 风格同源，不是另起一套。
public enum NXAnim {
    /// 大抽屉滑入（进入 Anomaly 全窗口界面）
    public static let drawerIn = Animation.timingCurve(0.35, 0, 0.25, 1,
                                                       duration: NXMetrics.durDrawerIn)
    /// 大抽屉滑出（顶部退出按钮 → 向右收回）
    public static let drawerOut = Animation.timingCurve(0.35, 0, 0.25, 1,
                                                        duration: NXMetrics.durDrawerOut)
}

// MARK: - 液态玻璃

public extension View {
    /// 卡片级液态玻璃：系统材质 + 极光微染 + 顶部高光描边 + 柔和投影。
    ///
    /// 【为什么改成这组值】对齐网页版 `.card`（.agents/nextui/index.html:159-165）：
    ///   background  linear-gradient(160deg, rgba(255,255,255,.055), rgba(255,255,255,.025))
    ///   border      1px rgba(255,255,255,.14)
    ///   box-shadow  0 12px 30px rgba(0,0,0,.30) + inset 0 1px 0 rgba(255,255,255,.10)
    /// 旧值的问题是「投影重 + 描边亮」：radius 18 / y 10 / opacity .35 让卡片像浮起一层灰雾，
    /// 描边顶端 .28 白光贴在深底上会形成一圈硬边，两者叠加就是用户说的「光影很怪」。
    func nxGlassCard(_ radius: CGFloat = NXMetrics.radiusL) -> some View {
        self
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .background(
                LinearGradient(
                    colors: [.white.opacity(0.055), .white.opacity(0.025)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: radius, style: .continuous)
            )
            .background(
                // 网页版 .card::after 的极光斜染，42% 处转透明，保持「有光但不脏」。
                LinearGradient(
                    colors: [NXColor.auroraViolet.opacity(0.10), .clear, NXColor.auroraTeal.opacity(0.07)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: radius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(
                        // 上缘微亮下缘收敛：模拟 CSS 的 border + inset 顶部高光，
                        // 但不再使用纯白 .28，避免深底上的硬边。
                        LinearGradient(
                            colors: [.white.opacity(0.18), NXColor.hairline, .white.opacity(0.05)],
                            startPoint: .top, endPoint: .bottom
                        ), lineWidth: 1
                    )
            )
            .shadow(color: .black.opacity(NXShadow.cardOpacity),
                    radius: NXShadow.cardRadius, y: NXShadow.cardY)
    }

    /// 轻量玻璃（胶囊 / 小控件）。对齐网页版 `.pill`（index.html:74-76）：
    /// 背景 rgba(255,255,255,.055)、描边 rgba(255,255,255,.11)、blur 12px。
    func nxGlassChip(_ radius: CGFloat = NXMetrics.radiusM) -> some View {
        self
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .background(
                Color.white.opacity(0.055),
                in: RoundedRectangle(cornerRadius: radius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
            )
    }
}

// MARK: - 背景（深空 + 极光光带）

public struct NXAuroraBackground: View {
    public init() {}
    public var body: some View {
        // 【逐层移植】严格照抄 .agents/nextui/index.html:22-27（v1.html:19-24 同值）：
        //   1) radial-gradient(900px 600px at 8%  -8%,  rgba(139,92,246,.30), transparent 62%)
        //   2) radial-gradient(800px 560px at 98%   0%, rgba(45,212,191,.20), transparent 60%)
        //   3) radial-gradient(700px 520px at 20% 108%, rgba(244,114,182,.12), transparent 60%)
        //   4) linear-gradient(180deg, #12101F 0%, #0B0A14 100%)
        //
        // 【关键：900px/600px 是固定半径，不是窗口比例】
        // CSS 里 `radial-gradient(A B at ...)` 的 A/B 是椭圆的**半轴长度**，单位 px，
        // 与视口大小无关；`transparent 62%` 指颜色在「半轴长度的 62%」处淡到全透明。
        // 我上一版把它写成了 `w * 0.435` 这类窗口比例，等于让光晕随窗口缩放——
        // 窗口一改尺寸光晕边界就整体位移，这正是「光线一点点划过去」的来源，已改正。
        //
        // 【层序】CSS 背景列表「先写的在上层」，所以这里是：
        // 线性渐变打底 → 粉 → 青 → 紫罗兰（最后画 = 最上层），顺序不能反。
        GeometryReader { geo in
            ZStack {
                // 第 4 层（最底）：linear-gradient(180deg,#12101F 0%,#0B0A14 100%)
                LinearGradient(colors: [NXColor.space1, NXColor.space0],
                               startPoint: .top, endPoint: .bottom)

                // 第 3 层：radial-gradient(700px 520px at 20% 108%, rgba(244,114,182,.12), transparent 60%)
                cssRadialLayer(color: NXColor.auroraPink.opacity(0.12),
                               radiusX: 700, radiusY: 520, fadeAt: 0.60,
                               center: UnitPoint(x: 0.20, y: 1.08), canvas: geo.size)

                // 第 2 层：radial-gradient(800px 560px at 98% 0%, rgba(45,212,191,.20), transparent 60%)
                cssRadialLayer(color: NXColor.auroraTeal.opacity(0.20),
                               radiusX: 800, radiusY: 560, fadeAt: 0.60,
                               center: UnitPoint(x: 0.98, y: 0.0), canvas: geo.size)

                // 第 1 层（最上）：radial-gradient(900px 600px at 8% -8%, rgba(139,92,246,.30), transparent 62%)
                cssRadialLayer(color: NXColor.auroraViolet.opacity(0.30),
                               radiusX: 900, radiusY: 600, fadeAt: 0.62,
                               center: UnitPoint(x: 0.08, y: -0.08), canvas: geo.size)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .ignoresSafeArea()
        // 【background-attachment:fixed 的等效性】网页版把背景钉在视口上、不随内容滚动。
        // 这里是根 ZStack 的最底层兄弟视图，不参与任何 ScrollView，本身就不滚动；
        // 窗口缩放时只有「锚点百分比」跟着变，半径仍是固定 pt —— 与 CSS fixed 语义一致。
    }

    /// 逐层移植 CSS `radial-gradient(Rx Ry at X% Y%, <color>, transparent N%)`。
    /// - radiusX/radiusY：CSS 的半轴 px 值，**原样传入，不做窗口比例换算**
    /// - fadeAt：CSS 的 `transparent N%`，颜色在该比例半径处淡到全透明
    /// - center：CSS 的 `at X% Y%`，按视口百分比定位
    ///
    /// `endRadiusFraction` 的语义是「相对 frame 半径的比例」，0.5 = frame 边缘（系统默认值）。
    /// frame 取 `radiusX*2 × radiusY*2`，因此 0.5 恰好让渐变终点落在半轴 radiusX/radiusY 上，
    /// `fadeAt` 才能按 CSS 的 60/62% 在正确位置淡到全透明；传 1.0 会把淡出半径放大一倍，
    /// 光晕范围翻倍且 frame 边界留下硬切线。
    private func cssRadialLayer(color: Color, radiusX: CGFloat, radiusY: CGFloat,
                                fadeAt: CGFloat, center: UnitPoint,
                                canvas: CGSize) -> some View {
        EllipticalGradient(
            gradient: Gradient(stops: [
                .init(color: color, location: 0),
                .init(color: color.opacity(0), location: fadeAt)
            ]),
            center: .center,
            startRadiusFraction: 0,
            endRadiusFraction: 0.5
        )
        .frame(width: radiusX * 2, height: radiusY * 2)
        .position(x: canvas.width * center.x, y: canvas.height * center.y)
        .allowsHitTesting(false)
    }
}

// MARK: - 按钮样式

/// 主操作按钮（开始/停止自动驾驶）：对齐网页版 `.enter-btn`（index.html:149-153）。
///
/// 【为什么这么改】网页版是
///   background  linear-gradient(135deg, var(--accent), var(--accent2))   ← 青玉→紫罗兰
///   color       #07110F
///   box-shadow  0 10px 28px rgba(45,212,191,.28)                          ← 青色辉光
/// 原实现是 `[tint, tint.opacity(0.75)]` 的**单色竖直渐变且完全没有 shadow**，
/// 于是在深底上就是一块边缘锐利、没有出光的纯色贴纸——这是「观感不对」最显眼的一处。
public struct NXPrimaryButtonStyle: ButtonStyle {
    public var tint: Color
    /// 渐变终点色。网页版固定用 accent2（紫罗兰）。
    public var tintEnd: Color

    /// 默认主按钮：青玉 → 紫罗兰（网页版 .enter-btn）。
    public init() {
        self.tint = NXColor.accent
        self.tintEnd = NXColor.accentSecondary
    }

    /// 自定义色按钮（如危险态）：保持单色系「本色 → 同色 75%」，
    /// 避免出现「珊瑚 → 紫罗兰」这种跨色相脏渐变；
    /// 需要第二色时显式传 tintEnd。
    public init(tint: Color, tintEnd: Color? = nil) {
        self.tint = tint
        self.tintEnd = tintEnd ?? tint.opacity(0.75)
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            // 网页版 `.enter-btn`：font-size 15 / font-weight 750 / padding 13px 20px。
            .font(.system(size: NXFont.title, weight: .bold))
            .foregroundStyle(NXColor.onAccent)
            .padding(.horizontal, 20).padding(.vertical, 13)
            .background(
                LinearGradient(colors: [tint, tintEnd],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: NXMetrics.radiusButton, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: NXMetrics.radiusButton, style: .continuous)
                    .strokeBorder(.white.opacity(configuration.isPressed ? 0.45 : 0.18), lineWidth: 1)
            )
            // 辉光：网页版青玉/珊瑚两档，按 tint 自身颜色出光，危险态不会发青光。
            .shadow(color: tint.opacity(NXShadow.accentGlowOpacity),
                    radius: NXShadow.accentGlowRadius, y: NXShadow.accentGlowY)
            .brightness(configuration.isPressed ? -0.08 : 0)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: NXMetrics.durFast), value: configuration.isPressed)
    }
}

/// 次级按钮：玻璃描边。
public struct NXGhostButtonStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: NXFont.body, weight: .medium))
            .foregroundStyle(NXColor.text)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .nxGlassChip()
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(.easeOut(duration: NXMetrics.durFast), value: configuration.isPressed)
    }
}
