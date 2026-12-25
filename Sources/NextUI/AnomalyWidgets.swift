// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  AnomalyWidgets.swift — 通用控件渲染器（12 种原语）+ 装备列表
//
//  【通用性】不认识任何具体插件：只按 kind + label + value 渲染。
//    任何插件（包括以后新写的）只要用这套原语描述界面，这里不改代码就能显示。
//  【只读】第一阶段所有交互控件渲染成只读态（文档 §9.1）：按钮不可点、滑块不可拖、
//    输入框不可编辑。点击类操作统一 .help("当前版本仅支持查看")。
//  【向前兼容】未知 kind 在解析层已跳过；这里 default 返回 EmptyView。

import SwiftUI

// MARK: - 通道状态徽章

struct NXChannelBadge: View {
    let state: NXChannelState
    var body: some View {
        let (color, icon): (Color, String) = {
            switch state {
            case .ready: (NXColor.ok, "checkmark.circle")
            case .stale, .dataStale: (NXColor.amber, "clock.badge.exclamationmark")
            case .waiting: (NXColor.amber, "hourglass")
            case .unavailable: (NXColor.textTertiary, "bolt.horizontal.circle")
            case .gone: (NXColor.danger, "xmark.circle")
            case .incompatible: (NXColor.danger, "exclamationmark.triangle")
            case .invalidFrame: (NXColor.amber, "arrow.clockwise")
            case .initFailed: (NXColor.danger, "exclamationmark.triangle")
            }
        }()
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 10, weight: .medium))
            Text(state.label).font(.system(size: NXFont.micro, weight: .medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 7).fill(color.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(color.opacity(0.28), lineWidth: 1))
    }
}

// MARK: - 单个控件

struct NXWidgetRow: View {
    let widget: NXWidget

    var body: some View {
        switch widget.kind {
        case 1: // Text
            Text(widget.label)
                .font(.system(size: NXFont.micro))
                .foregroundStyle(NXColor.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)

        case 2: // TextWrapped
            Text(widget.label)
                .font(.system(size: NXFont.micro))
                .foregroundStyle(NXColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

        case 3, 4: // Button / ButtonEnabled
            // kControlFlagDisabled 是写端的真实语义（ButtonEnabled/SliderFloatEnabled
            // 在 enabled==0 时置位），而本阶段本身全部只读，所以两者都要压暗：
            // 插件明确禁用 ≠ 我们只读，前者应让用户看出「这个控件本来就不可用」。
            readOnlyButton(label: widget.label,
                           enabled: (widget.kind == 3 || widget.valueInt != 0) && !widget.disabled)

        case 5, 12: // Checkbox / CheckboxSquare
            HStack(spacing: 7) {
                RoundedRectangle(cornerRadius: widget.kind == 12 ? 3 : 4)
                    .fill(widget.valueInt != 0 ? NXColor.accent : Color.white.opacity(0.10))
                    .frame(width: 12, height: 12)
                    .overlay {
                        if widget.valueInt != 0 {
                            Image(systemName: "checkmark")
                                .font(.system(size: 8, weight: .black))
                                .foregroundStyle(NXColor.space0)
                        }
                    }
                    .overlay(RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
                Text(widget.label).font(.system(size: NXFont.micro))
                    .foregroundStyle(NXColor.textSecondary)
                Spacer()
            }
            .help("当前版本仅支持查看")

        case 6: // SliderFloat
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(widget.label).font(.system(size: NXFont.micro))
                        .foregroundStyle(NXColor.textSecondary)
                    Spacer()
                    Text(String(format: "%.2f", widget.valueFloat))
                        .font(NXFont.mono(10))
                        .foregroundStyle(NXColor.accent)
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.12)).frame(height: 4)
                        Capsule()
                            .fill(LinearGradient(colors: [NXColor.accent, NXColor.accentSecondary],
                                                 startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(4, geo.size.width * widget.sliderFraction), height: 4)
                        Circle().fill(NXColor.text)
                            .frame(width: 8, height: 8)
                            .offset(x: max(0, geo.size.width * widget.sliderFraction - 4))
                    }
                }
                .frame(height: 8)
            }
            .help("当前版本仅支持查看")

        case 7: // InputUInt32
            valueField(widget.label, "\(UInt32(bitPattern: widget.valueInt))")

        case 8: // InputDouble
            valueField(widget.label, String(format: "%.3g", widget.valueDouble))

        case 9: // ColorEdit4
            HStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color(red: widget.color.r, green: widget.color.g,
                                blue: widget.color.b, opacity: max(widget.color.a, 0.15)))
                    .frame(width: 16, height: 16)
                    .overlay(RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
                Text(widget.label).font(.system(size: NXFont.micro))
                    .foregroundStyle(NXColor.textSecondary)
                Spacer()
                Text(widget.color.hex).font(NXFont.mono(10))
                    .foregroundStyle(NXColor.textTertiary)
            }

        case 10: // InputText
            valueField(widget.label, widget.valueText, mono: false)

        case 11: // TextLink
            HStack(spacing: 5) {
                Text(widget.label).font(.system(size: NXFont.micro))
                    .foregroundStyle(NXColor.accent)
                Text(widget.valueText).font(NXFont.mono(9.5))
                    .foregroundStyle(NXColor.textTertiary)
                    .lineLimit(1)
                Spacer()
            }
            .help("当前版本仅支持查看")

        default:
            EmptyView()
        }
    }

    private func readOnlyButton(label: String, enabled: Bool) -> some View {
        HStack {
            Text(label.isEmpty ? "按钮" : label)
                .font(.system(size: NXFont.micro, weight: .medium))
                .foregroundStyle(enabled ? NXColor.text : NXColor.textTertiary)
            Spacer()
        }
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7).fill(
            enabled ? Color.white.opacity(0.07) : Color.white.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 7)
            .strokeBorder(Color.white.opacity(enabled ? 0.14 : 0.07), lineWidth: 1))
        .help("当前版本仅支持查看")
    }

    private func valueField(_ label: String, _ value: String, mono: Bool = true) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.system(size: NXFont.micro))
                .foregroundStyle(NXColor.textSecondary)
            Spacer()
            Text(value)
                .font(mono ? NXFont.mono(10) : .system(size: 10))
                .foregroundStyle(NXColor.text)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(.black.opacity(0.25)))
                .overlay(RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(Color.white.opacity(0.09), lineWidth: 1))
        }
        .help("当前版本仅支持查看")
    }
}

// MARK: - 插件窗口（一个窗口 = 一张卡）

struct NXPluginWindowView: View {
    let window: NXPluginWindow
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(window.title.isEmpty ? window.pluginDisplay : window.title)
                    .font(.system(size: NXFont.caption, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                Spacer()
                Text("\(window.widgets.count) 项")
                    .font(.system(size: 10))
                    .foregroundStyle(NXColor.textTertiary)
            }
            if window.widgets.isEmpty {
                Text("空窗口").font(.system(size: NXFont.micro))
                    .foregroundStyle(NXColor.textTertiary)
            } else {
                ForEach(window.widgets) { w in
                    NXWidgetRow(widget: w)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: NXMetrics.radiusM).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: NXMetrics.radiusM)
            .strokeBorder(Color.white.opacity(0.09), lineWidth: 1))
    }
}

// MARK: - 按插件分组

/// 组头 + 单个插件窗口卡。抽出来是因为分页后每个可见窗口都要配一份组头，
/// 而 `ForEach` 的 ViewBuilder 里不适合塞 `let` 局部量（多一层编译风险）。
struct NXPluginWindowGrouped: View {
    let window: NXPluginWindow
    let display: String
    let groupID: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 9)).foregroundStyle(NXColor.accent)
                Text(display)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(NXColor.textSecondary)
                Spacer()
                Text(groupID)
                    .font(NXFont.mono(8.5))
                    .foregroundStyle(NXColor.textTertiary.opacity(0.7))
                    .lineLimit(1)
            }
            NXPluginWindowView(window: window)
        }
    }
}

struct NXPluginGroupsView: View {
    let groups: [NXPluginGroup]

    /// 一页最多画几个插件窗口（一个窗口 = 一张卡）。
    ///
    /// 【为什么必须分页】980×729 最小窗口下抽屉可用高度约 623pt。实测：
    /// 一个插件窗口卡（组头 + 标题行 + 6 个控件）约 200pt，3 个窗口合计
    /// 681pt；连同「通道状态」卡，状态组自然高 809pt，超出 186pt 触底被切。
    /// 按窗口分页后状态组固定约 395pt，余量 228pt。
    /// 【为什么不用滚动】离屏出图（`--shot`）下 ScrollView 不绘制内容，
    /// 套上会出空白卡片、无法出图验证；分页则每页内容都真实渲染。
    /// 【为什么不是假修复】不隐藏、不透明、不缩放：每页正常画 1 个完整窗口，
    /// 页码与总数显式可见，翻页可达全部窗口，无内容丢失。
    var windowsPerPage: Int = 1

    @State private var pageIndex: Int = 0

    /// 显式 init：结构体里一旦有 `private` 存储属性（这里的 `@State pageIndex`），
    /// Swift 自动生成的成员初始化器会降为 `private`，跨文件构造就失败。
    /// 本视图需要被 `NextPanels.swift` 跨文件构造，故显式声明 `internal` 初始化器。
    init(groups: [NXPluginGroup], windowsPerPage: Int = 1) {
        self.groups = groups
        self.windowsPerPage = windowsPerPage
    }

    /// 按「组顺序 → 组内顺序」扁平化，保证分页边界稳定、不随字典序抖动。
    private var allWindows: [NXPluginWindow] {
        groups.flatMap(\.windows)
    }
    private var perPage: Int { max(windowsPerPage, 1) }
    private var pageCount: Int {
        guard !allWindows.isEmpty else { return 1 }
        // 整数上取整：本文件只 import SwiftUI，不引入 Foundation 的 ceil 依赖。
        return max(1, (allWindows.count + perPage - 1) / perPage)
    }
    /// 夹逼到合法页：数据变少（插件退出）时当前页不越界。
    private var currentPage: Int { min(max(pageIndex, 0), pageCount - 1) }
    private var visibleWindows: [NXPluginWindow] {
        let start = currentPage * perPage
        let end = min(start + perPage, allWindows.count)
        guard start < end else { return [] }
        return Array(allWindows[start..<end])
    }
    /// 窗口 → 所属组的显示名（组头取该组的 display，与整组渲染时一致）。
    private func groupDisplay(for window: NXPluginWindow) -> (display: String, id: String) {
        let group = groups.first { g in g.windows.contains { $0.id == window.id } }
        return (group?.display ?? window.pluginDisplay, group?.id ?? window.pluginID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(visibleWindows) { w in
                NXPluginWindowGrouped(window: w,
                                      display: groupDisplay(for: w).display,
                                      groupID: groupDisplay(for: w).id)
            }
            if pageCount > 1 {
                pager
            }
        }
    }

    /// 分页条：样式沿用抽屉内既有语言（白 6% 底 + 圆角 6 + 次级文字），
    /// 不引入新配色或新字号，避免视觉漂移。
    private var pager: some View {
        HStack(spacing: 6) {
            Button {
                pageIndex = max(0, currentPage - 1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 22, height: 20)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.06)))
                    .foregroundStyle(currentPage == 0 ? NXColor.textTertiary : NXColor.textSecondary)
            }
            .buttonStyle(.plain)
            .disabled(currentPage == 0)

            Text("\(currentPage + 1) / \(pageCount)")
                .font(NXFont.mono(9.5))
                .foregroundStyle(NXColor.textTertiary)

            Button {
                pageIndex = min(pageCount - 1, currentPage + 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 22, height: 20)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.06)))
                    .foregroundStyle(currentPage >= pageCount - 1
                                     ? NXColor.textTertiary : NXColor.textSecondary)
            }
            .buttonStyle(.plain)
            .disabled(currentPage >= pageCount - 1)

            Spacer()

            Text("\(allWindows.count) 个窗口")
                .font(.system(size: 9.5))
                .foregroundStyle(NXColor.textTertiary)
        }
        .padding(.top, 1)
    }
}

// MARK: - 装备列表

struct NXEquipListView: View {
    let items: [NXEquipItem]
    /// 调用方可再收紧的上限（`NextPanels` 传 30）。与 `maxVisibleRows` 取小值。
    var limit: Int = 30
    /// 卡片内可视行数上限。
    ///
    /// 【为什么必须在组件内硬约束，而不是改 `limit` 的默认值】
    /// 真实调用点 `NextPanels.swift:183` 显式传了 `limit: 30`，覆盖默认值；
    /// 只改默认值等于没改。而 30 行 × 约 36pt ≈ 1080pt，会把 640pt 高的抽屉
    /// 整体撑爆（实测 18 控件填充态已达 1392pt，溢出 752pt）。
    /// 【为什么不用 ScrollView】本项目离屏出图（`--shot`）下 ScrollView 不绘制
    /// 内容，套上会出空白卡片，无法出图验证；父级将来改回 ScrollView 后还会
    /// 形成嵌套滚动。故用「固定可视行数 + 准确披露剩余数量」。
    var maxVisibleRows: Int = 6

    /// 实际渲染行数：外部上限与内部可视上限取小，且不超过数据总量。
    private var visibleCount: Int { min(min(limit, maxVisibleRows), items.count) }
    /// 未显示件数（用于组件内准确披露；不依赖调用方写死的文案）。
    private var hiddenCount: Int { max(items.count - visibleCount, 0) }

    var body: some View {
        VStack(spacing: 3) {
            ForEach(items.prefix(visibleCount)) { item in
                HStack(spacing: 7) {
                    Circle().fill(qualityColor(item.quality))
                        .frame(width: 6, height: 6)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.name.isEmpty ? "未命名装备" : item.name)
                            .font(.system(size: NXFont.micro, weight: .medium))
                            .foregroundStyle(NXColor.text)
                            .lineLimit(1)
                        HStack(spacing: 5) {
                            Text("Lv.\(item.level)/\(item.maxLevel)")
                            if !item.suit.isEmpty { Text(item.suit) }
                            if item.isCore { Text("核心") }
                            if item.equipped { Text("已穿戴") }
                        }
                        .font(.system(size: 9.5))
                        .foregroundStyle(NXColor.textTertiary)
                    }
                    Spacer(minLength: 4)
                    if let first = item.mainStats.first {
                        Text(first.display)
                            .font(.system(size: 9.5))
                            .foregroundStyle(NXColor.textSecondary)
                            .lineLimit(1)
                    }
                    if item.locked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8)).foregroundStyle(NXColor.amber)
                    }
                }
                .padding(.vertical, 3)
                if item.id != items.prefix(visibleCount).last?.id {
                    Rectangle().fill(Color.white.opacity(0.05)).frame(height: 0.5)
                }
            }
            if hiddenCount > 0 {
                // 准确披露：数字由组件自己算，不依赖调用方写死的「前 30 件」文案。
                Text("另有 \(hiddenCount) 件未显示")
                    .font(.system(size: 9.5))
                    .foregroundStyle(NXColor.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 2)
            }
        }
    }

    private func qualityColor(_ q: Int) -> Color {
        switch q {
        case 0: Color(white: 0.75)
        case 1: NXColor.ok
        case 2: Color(red: 0.36, green: 0.62, blue: 1.0)
        case 3: NXColor.auroraViolet
        case 4: NXColor.amber
        case 5: NXColor.danger
        default: NXColor.textTertiary
        }
    }
}
