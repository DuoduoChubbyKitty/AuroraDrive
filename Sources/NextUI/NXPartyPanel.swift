// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NXPartyPanel.swift — 右列角色区（上 4/5 详情 + 下 1/5 已登录角色卡）
//
//  【它回答什么】「现在**上阵**的是谁、各自什么状态」，以及「已登录了哪几名角色」。
//
//  【布局：右列内部的 4:1 纵向切分】用户给出的几何是：把右列这个竖矩形
//    上下切成两块、**同宽**——上面 4/5 是角色详情（大区），下面 1/5 是
//    「已登录角色」小卡条。用 10×5 的比喻：上面 8 高×5 宽、下面 2 高×5 宽。
//    所以这里**没有**任何横跨整个窗口的条带：两块都受右列宽度（equipW）约束，
//    由 `NextAnomalyFullView.rightColumn` 用同一个 `proxy.size.width` 派发。
//
//  【为什么单独一个文件，而不是改 NXEquipmentPanel】
//    `NXEquipmentPanel.swift` 正被多名队友并发编辑（角色侧栏、窄宽裁切修复）。
//    主面板的语义也变了：旧面板是「谁穿着什么」，本面板是「上阵队伍」。
//    两者数据源不同（`/aurora_char_v1` vs `/aurora_equip_v1`）、排序不同、
//    信息密度不同，硬塞进同一个 View 只会互相拖累。新增文件后，
//    NXEquipmentPanel 保持原样继续承担装备树职责，零冲突。
//
//  【诚实边界 — 这些字必须写在界面上】
//    · 队伍来源是**世界里存活的 HTPlayerCharacter actor**，不是背包名册。
//    · 逐角色**面板属性**（攻击/防御/生命上限/暴击）当前通道不可得，
//      必须显式写「当前通道不可得」，不得留白、不得编数字。
//    · 身份未解析的角色显示「角色 #N（未解析）」，绝不编造名字或编号。
//
//  【离屏出图】沿用仓库既有约定（`NXRenderMode.isOffscreen`）：
//    真实窗口用 ScrollView + LazyVStack；离屏用固定 VStack 渲染前若干行，
//    并在末尾如实标注还有多少行未出图。

import SwiftUI

// MARK: - 小卡用的短标识

extension NXCharRecord {
    /// 小卡上显示的**短标识**（不打印完整长 id，避免撑爆卡片宽度）。
    ///
    /// 格式：`#` + `ownerID`（`slot:serial`）去掉分隔符后的**末 6 位**，
    /// 例如 `1011040422:418554679` → `#554679`。
    /// 身份未解析时没有 uid，退化为 `#<actorIndex>`（枚举序号是通道里的真实值，
    /// 不是编造的数字），并保留「未解析」语义由调用处决定是否加标记。
    var shortIdentifier: String {
        guard identityResolved, hasUid else { return "#\(actorIndex)" }
        let alphanumerics = ownerID.filter { $0.isLetter || $0.isNumber }
        return "#" + String(alphanumerics.suffix(6))
    }
}

// MARK: - 上 4/5：角色详情

struct NXPartyPanel: View {
    let records: [NXCharRecord]
    let state: NXChannelState

    /// 库存件数（只用于「库存管理」小胶囊上的数字，不参与任何布局计算）。
    var inventoryItemCount: Int = 0
    /// 点「库存管理」的回调。由大抽屉统一弹 sheet，避免同窗口两个 presenter。
    var onOpenInventory: (() -> Void)? = nil

    /// 离屏出图时最多渲染的角色行数（4 人队伍 + 余量）。
    private static let offscreenRowLimit = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(NXColor.hairlineSoft).frame(height: 1)
            content
        }
        .padding(11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: NXMetrics.radiusM, style: .continuous)
                .fill(Color.white.opacity(0.055))
        }
        .overlay {
            RoundedRectangle(cornerRadius: NXMetrics.radiusM, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        }
    }

    // MARK: 顶部

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            // 【窄窗换行而不是硬挤】880pt 窗口下右列只有约 310pt，一行塞不下
            //   「标题 + 库存胶囊 + 通道徽标」：实测标题被截成「上阵角色 4…」、
            //   徽标被压成两行「已连/接」。改为 `ViewThatFits`：先试整行，
            //   放不下就换成两行（标题 + 徽标 / 库存胶囊），任何宽度都不截断语义。
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) {
                    headerTitle
                    Spacer(minLength: 6)
                    if let onOpenInventory {
                        inventoryButton(action: onOpenInventory)
                    }
                    NXChannelBadge(state: state)
                }
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 7) {
                        headerTitle
                        Spacer(minLength: 6)
                        NXChannelBadge(state: state)
                    }
                    if let onOpenInventory {
                        inventoryButton(action: onOpenInventory)
                    }
                }
            }

            // 口径声明：这条通道是「世界里活着的角色」，不是「我拥有的角色」。
            Text(subtitle)
                .font(.system(size: NXFont.micro))
                .foregroundStyle(NXColor.textTertiary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            Text("世界存活实体（非背包名册）· 逐角色面板属性当前通道不可得")
                .font(.system(size: 10))
                .foregroundStyle(NXColor.textTertiary.opacity(0.85))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 8)
    }

    /// 标题行：图标 + 「上阵角色 N 名」。窄窗下允许省略号但保留计数语义。
    private var headerTitle: some View {
        HStack(spacing: 7) {
            Image(systemName: "person.3.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(NXColor.accent)
            Text(title)
                .font(.system(size: NXFont.title, weight: .bold))
                .foregroundStyle(NXColor.text)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .fixedSize()
        }
    }

    /// 「库存管理」入口：**保持小胶囊**，不因为它是库存入口就长成一条横条。
    /// 配方沿用大抽屉「退出」按钮的玻璃胶囊（`nxGlassChip`），数量直接写在上面。
    private func inventoryButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "shippingbox")
                    .font(.system(size: 10, weight: .semibold))
                Text("库存管理")
                    .font(.system(size: NXFont.micro, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
                Text("\(inventoryItemCount)")
                    .font(NXFont.mono(10, weight: .semibold))
                    .foregroundStyle(NXColor.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(NXColor.text)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .fixedSize()
            .nxGlassChip()
        }
        .buttonStyle(.plain)
        // 窄窗（880pt）下右列只有约 310pt，标题 + 胶囊 + 通道徽标会抢宽度。
        // 胶囊是入口不是装饰，必须整块放下：禁止它被压成两行。
        .layoutPriority(1)
        .help("打开库存面板（全部 \(inventoryItemCount) 件，含「已穿戴角色」视图）")
    }

    private var title: String {
        records.isEmpty ? "上阵角色 —" : "上阵角色 \(records.count) 名"
    }

    private var subtitle: String {
        // 「名」是角色、「件」是装备，两种单位绝不混用。
        // 这里只谈角色，装备一律不出现（装备在库存 sheet 的「已穿戴角色」）。
        let local = records.filter(\.localPlayer).count
        var parts: [String] = ["已上阵 \(records.count) 名"]
        if local > 0 { parts.append("含本地玩家 \(local) 名") }
        return parts.joined(separator: " · ")
    }

    /// 空态主行颜色：初始化失败是故障态，用 danger 与普通灰区分；
    /// 其余状态（未初始化/等待/空队伍）保持原有的三级灰。
    private var emptyStateColor: Color {
        if case .initFailed = state { return NXColor.danger }
        return NXColor.textTertiary
    }

    // MARK: 主体

    @ViewBuilder
    private var content: some View {
        if records.isEmpty {
            // 空态必须说明「为什么空」，而不是留一片白。
            VStack(alignment: .leading, spacing: 5) {
                Text(state.emptyPartyLabel)
                    .font(.system(size: NXFont.micro))
                    .foregroundStyle(emptyStateColor)
                if case .initFailed(let diagnostic) = state {
                    // 写端发布的原始诊断（英文）：如实展示、不翻译不编造。
                    // 用户靠它区分「反射服务还没起来」与「Profile 符号解析失败」。
                    Text(diagnostic)
                        .font(NXFont.mono(10))
                        .foregroundStyle(NXColor.danger.opacity(0.85))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("通道未就绪时无法枚举上阵队伍；进入场景后自动恢复。")
                        .font(.system(size: 10))
                        .foregroundStyle(NXColor.textTertiary.opacity(0.8))
                }
            }
            .padding(.top, 6)
        } else if NXRenderMode.isOffscreen {
            let visible = Array(records.prefix(Self.offscreenRowLimit))
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, record in
                    row(record, isLast: index == visible.count - 1)
                }
                if records.count > visible.count {
                    Text("另有 \(records.count - visible.count) 名未出图")
                        .font(.system(size: 10))
                        .foregroundStyle(NXColor.textTertiary)
                        .padding(.top, 4)
                }
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(records.enumerated()), id: \.element.id) { index, record in
                        row(record, isLast: index == records.count - 1)
                    }
                }
            }
        }
    }

    /// 单名角色的详情行：中文名 + 等级 / 生命条 + 数值 / 完整标识 / 属性说明。
    ///
    /// 【为什么这里保留完整 uid】上面 4/5 是「详情区」，用户点开就想看全；
    ///   短标识只用于下方 1/5 的小卡（见 `NXLoggedCharacterStrip`）。
    private func row(_ record: NXCharRecord, isLast: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(record.displayName(table: NXCharacterNames.displayTable))
                    .font(.system(size: NXFont.body, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if record.localPlayer {
                    Text("我")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(NXColor.accent)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Capsule().fill(NXColor.accent.opacity(0.18)))
                }
                Spacer(minLength: 4)
                Text(record.levelText)
                    .font(NXFont.mono(11, weight: .semibold))
                    .foregroundStyle(record.identityResolved ? NXColor.textSecondary : NXColor.textTertiary)
            }

            // 生命值：读到 hp 且读到 maxHp 才画条；只有 hp 没有 maxHp 时只写数值
            // ——没有分母的条就是编出来的比例。
            HStack(spacing: 6) {
                if let fraction = record.hpFraction {
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.10))
                            Capsule()
                                .fill(fraction > 0.3 ? NXColor.ok : NXColor.amber)
                                .frame(width: max(2, geometry.size.width * fraction))
                        }
                    }
                    .frame(height: 4)
                    .frame(maxWidth: .infinity)
                }
                Text(record.hpText)
                    .font(NXFont.mono(10, weight: .medium))
                    .foregroundStyle(record.hasVerifiedHp ? NXColor.textSecondary : NXColor.textTertiary)
                    .lineLimit(1)
                    .fixedSize()
            }

            // 完整标识（详情区允许长串）：uid 可直接与装备通道 join。
            HStack(spacing: 6) {
                if record.identityResolved {
                    Text("uid \(record.ownerID)")
                        .font(NXFont.mono(10))
                        .foregroundStyle(NXColor.textTertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    if record.characterID != 0 {
                        Text("id \(record.characterID)")
                            .font(NXFont.mono(10))
                            .foregroundStyle(NXColor.textTertiary)
                            .lineLimit(1)
                    }
                } else {
                    Text("身份未解析 · 序号 #\(record.actorIndex)")
                        .font(NXFont.mono(10))
                        .foregroundStyle(NXColor.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text("属性不可得")
                    .font(.system(size: 10))
                    .foregroundStyle(NXColor.textTertiary.opacity(0.75))
                    .lineLimit(1)
            }

            if !isLast {
                Rectangle().fill(NXColor.hairlineSoft).frame(height: 1).padding(.top, 4)
            }
        }
        .padding(.vertical, 6)
    }
}

// MARK: - 下 1/5：已登录角色（小卡条）

/// 右列底部 1/5 的「已登录角色」卡条。
///
/// 【为什么不打印完整 id】uid 形如 `1011040422:418554679`（20 字符），
///   在小卡上会把宽度撑到 180pt 以上，5 张卡横向就要 900pt，直接超出右列宽度。
///   故卡片只显示短标识（末 6 位），完整 id 放进点击后的详情 sheet 与 tooltip。
///
/// 【为什么卡片可点】用户要求「点卡片看该角色的完整详情」。这里用 `.sheet(item:)`
///   弹出 `NXCharacterDetailSheet`，不占用卡条自身的高度。
///
/// 【滚动】角色多时横向滚动（`showsIndicators: true`），不静默裁掉后面的角色。
struct NXLoggedCharacterStrip: View {
    let records: [NXCharRecord]
    let state: NXChannelState

    /// 当前点开详情的角色。`NXCharRecord` 是 `Identifiable`，可直接作为 item。
    @State private var selected: NXCharRecord?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(NXColor.hairlineSoft).frame(height: 1)
            cards
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // 与上方详情区同一套卡面配方（radiusM / 白 0.055 / 白 0.10 描边）。
        .background {
            RoundedRectangle(cornerRadius: NXMetrics.radiusM, style: .continuous)
                .fill(Color.white.opacity(0.055))
        }
        .overlay {
            RoundedRectangle(cornerRadius: NXMetrics.radiusM, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        }
        .sheet(item: $selected) { record in
            NXCharacterDetailSheet(record: record)
        }
    }

    private var header: some View {
        HStack(spacing: 5) {
            Image(systemName: "person.text.rectangle")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(NXColor.accent)
            Text("已登录角色")
                .font(.system(size: NXFont.micro, weight: .semibold))
                .foregroundStyle(NXColor.textSecondary)
                .lineLimit(1)
            Text("\(records.count)")
                .font(NXFont.mono(10, weight: .semibold))
                .foregroundStyle(NXColor.textTertiary)
            Spacer(minLength: 4)
            Text("点卡片看详情")
                .font(.system(size: 10))
                .foregroundStyle(NXColor.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            NXChannelBadge(state: state)
        }
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private var cards: some View {
        if records.isEmpty {
            Text(state.emptyPartyLabel)
                .font(.system(size: 10))
                .foregroundStyle(NXColor.textTertiary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if NXRenderMode.isOffscreen {
            // 离屏出图不绘制 ScrollView 内容，降级为固定 HStack。
            HStack(spacing: 6) {
                ForEach(records) { record in card(record) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 6) {
                    ForEach(records) { record in card(record) }
                }
                .padding(.bottom, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 单张角色小卡：短标识 + 等级 + 本地玩家标记。
    private func card(_ record: NXCharRecord) -> some View {
        Button {
            selected = record
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 3) {
                    Text(record.shortIdentifier)
                        .font(NXFont.mono(12, weight: .semibold))
                        .foregroundStyle(NXColor.text)
                        .lineLimit(1)
                    if record.localPlayer {
                        Text("我")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(NXColor.accent)
                    }
                }
                Text(record.levelText)
                    .font(NXFont.mono(9))
                    .foregroundStyle(record.identityResolved ? NXColor.textTertiary : NXColor.amber)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(minWidth: 74, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: NXMetrics.radiusS, style: .continuous)
                    .fill(Color.white.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: NXMetrics.radiusS, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help("\(record.displayName(table: NXCharacterNames.displayTable)) · 完整标识 \(record.ownerID) · 点击查看详情")
    }
}

// MARK: - 角色完整详情（点小卡弹出）

/// 单个角色的完整详情。小卡只给短标识，长串 uid 与全部已验证字段都在这里。
struct NXCharacterDetailSheet: View {
    let record: NXCharRecord

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(NXColor.accent)
                Text(record.displayName(table: NXCharacterNames.displayTable))
                    .font(.system(size: NXFont.headline, weight: .bold))
                    .foregroundStyle(NXColor.text)
                    .lineLimit(1)
                Spacer(minLength: 12)
                Button {
                    dismiss()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                        Text("关闭").font(.system(size: NXFont.body, weight: .medium))
                    }
                    .foregroundStyle(NXColor.text)
                    .padding(.horizontal, 13).padding(.vertical, 8)
                    .nxGlassChip()
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .frame(height: 52)

            Rectangle().fill(NXColor.hairlineSoft).frame(height: 1)

            VStack(alignment: .leading, spacing: 8) {
                detailRow("完整标识", record.identityResolved ? record.ownerID : "未解析")
                detailRow("序号", "#\(record.actorIndex)")
                detailRow("角色编号", record.characterID != 0 ? "\(record.characterID)" : "—")
                detailRow("等级", record.levelText)
                detailRow("生命", record.hpText)
                detailRow("本地玩家", record.localPlayer ? "是" : "否")
                detailRow("坐标", String(format: "x%.0f y%.0f z%.0f",
                                       record.worldX, record.worldY, record.worldZ))
                // 属性通道确实拿不到时显式说明，不留白、不编数字。
                Text("逐角色面板属性（攻击/防御/生命上限/暴击）：当前通道不可得")
                    .font(.system(size: NXFont.micro))
                    .foregroundStyle(NXColor.textTertiary)
                    .padding(.top, 2)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)

            Spacer(minLength: 0)
        }
        .frame(width: 420, height: 320, alignment: .topLeading)
        .background {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                Rectangle().fill(NXColor.space1.opacity(0.96))
            }
        }
        .preferredColorScheme(.dark)
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: NXFont.micro))
                .foregroundStyle(NXColor.textTertiary)
                .frame(width: 64, alignment: .leading)
            Text(value)
                .font(NXFont.mono(11))
                .foregroundStyle(NXColor.text)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Spacer(minLength: 0)
        }
    }
}
