// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NXEquipmentPanel.swift — 装备树状面板（大区 · 单列连续 · 全展开）
//
//  【为什么新建而不是改 `NXEquipListView`】
//    `NXEquipListView`（AnomalyWidgets.swift:355）是「扁平行 + 12 行上限」的窄卡片，
//    它的职责是「在 336pt 窄抽屉里塞下尽量多行」。本次需求是相反方向：给装备
//    一整块约占窗口 1/3 的大区、单列连续、每件装备的字段/主属性/副属性全部展开。
//    两者对行数、高度、信息密度的取舍完全相反，硬塞进同一个组件只会互相拖累。
//    故新增本文件，`NXEquipListView` 原样保留（它仍被 `NextPanels.swift` 使用）。
//
//  【树怎么画】仓库里没有 DisclosureGroup / OutlineGroup 的先例（grep 0 命中），
//    也没有可复用的树控件。这里用最原始、最不依赖框架行为的做法：把整棵树
//    **拍平成一维行数组**（`NXEquipTreeRow`），每行带 `depth` / `isLast`，
//    再用 `Canvas` 在行首画连接线（竖脊 + 横钩）。拍平的好处：
//      · 没有嵌套 VStack，行高由文本自己决定，不会出现嵌套容器错位；
//      · 行 id 稳定（基于 uid），4Hz 轮询刷新时 SwiftUI 按 id 复用，不整片重建。
//
//  【性能】115 件 × 约 19 行 ≈ 2100 行。策略是「结构便宜、文本昂贵」：
//    · 拍平只做数组 append 与整数比较，不做任何字符串格式化（微秒级）；
//    · 真正的 `String(format:)` / 中文标签拼接只在**行被渲染时**发生；
//    · 真实窗口用 `LazyVStack`，只渲染视口内的行。
//    因此 0.25s 一次的快照替换不会把主线程拖住。
//
//  【离屏出图】`ImageRenderer` 不绘制 `ScrollView` 内容（仓库既有结论，见
//    `NextComponents.swift:20`、`NextAnomalyFullView.swift:24`）。沿用既有
//    `NXRenderMode.isOffscreen` 约定：真实窗口 = ScrollView + LazyVStack；
//    离屏 = 固定 VStack 渲染前若干行，并在末尾如实标注「另有 N 行未出图」。
//
//  【不欺骗】角色名在本仓库与通道里都不存在，故只显示 `owner_slot:owner_serial`
//    这一真实标识，并显式写「未解析名称」，绝不编造角色名。

import SwiftUI

// MARK: - 拍平后的树行

/// 一维树行。`depth` 决定缩进与连接线，`isLast` 决定竖脊是否只画半格。
struct NXEquipTreeRow: Identifiable {
    enum Kind {
        /// 分组标题（棋盘上 / 背包·类型·品质）
        case group(title: String, detail: String, count: Int)
        /// 装备节点本身
        case item(NXEquipItem)
        /// 装备字段行（uid / item_key / 棋盘位 …）
        case field(label: String, value: String)
        /// 「主属性 (2)」这种子分支标题
        case statGroup(label: String, count: Int)
        /// 单条属性
        case stat(NXEquipAttr, isMain: Bool)
        /// 面板级说明行（未解析名称、待核对等）
        case note(String)
    }

    let id: String
    let kind: Kind
    let depth: Int
    let isLast: Bool
}

// MARK: - 角色侧栏数据

/// 侧栏里的一个角色条目：真实标识 + 该角色名下件数 + 主区锚点 id。
///
/// 【为什么不放角色名】通道目前只有 `owner_slot:owner_serial`，没有名称字段；
///   本结构不预留 `name` 占位字段，避免有人往里塞假数据。名称通道就绪后由
///   `NXEquipInventoryPanel.sidebarLabel(for:)` 统一改为查名，条目结构不必动。
struct NXEquipRosterCharacter: Identifiable {
    /// `owner_slot:owner_serial` 原样标识（通道里的真实值）。
    let ownerID: String
    /// 该角色名下的已穿戴件数。
    let itemCount: Int
    /// 主区里该角色分组行的 id，供 `ScrollViewReader` 定位。
    let anchorID: String

    var id: String { ownerID }
}

/// 一次「请把主区滚到某个角色」的请求。
///
/// 【为什么带 token】只比较 `anchorID` 的话，连续点同一个角色不会再触发
///   `onChange`，用户手动滚走后再点它就没有反应；token 让每次点击都是新请求。
struct NXEquipScrollRequest: Equatable {
    let anchorID: String
    let token: Int
}

// MARK: - 树构建（纯函数，无 UI 依赖）

enum NXEquipTreeBuilder {

    /// 协议里 `board_slot` 的「未上阵」哨兵。
    private static let unplacedSlot = NXEquipItem.boardSlotUnplaced

    /// 是否在棋盘上：`record_flags` 的 placed 位与 `board_slot` 任一成立即算。
    ///
    /// 【为什么是「或」而不是「与」】实测 115 条里 46 条 placed 位与 board_slot
    /// 一致；两者若不一致（写端只更新了一处），按「棋盘上」显示并让面板里的
    /// 原始 flags 行如实暴露，比静默丢弃更接近事实。
    private static func isOnBoard(_ item: NXEquipItem) -> Bool {
        item.placed || item.boardSlot != unplacedSlot
    }

    /// 主面板：只列**已穿戴**的装备（`record_flags` 的 equipped 位），按归属角色分块。
    ///
    /// 【为什么按 owner 分块而不是全平铺】实测 115 件里 53 件已穿戴、分属 7 个
    ///   `owner_slot:owner_serial`；且每个角色有各自的棋盘，同一个「行1 列1」在不同
    ///   角色下会重复出现（实测 4 次），混排读起来像坐标重复的 bug。分块后每块坐标唯一。
    /// 【块顺序】棋盘上件数多者在前（玩家当前在用的角色自然靠前），
    ///   并列按已穿戴件数、再按 owner 标识升序，保证 4Hz 刷新下顺序稳定不跳动。
    static func buildRoster(_ items: [NXEquipItem]) -> [NXEquipTreeRow] {
        var rows: [NXEquipTreeRow] = []
        rows.reserveCapacity(items.count * 19)

        for bucket in orderedOwnerBuckets(items) {
            // 块内：棋盘上的按 行→列→格 在前；已穿戴但未上棋盘的按 名称→uid 排在后面。
            // 「已穿戴但不在棋盘上」是真实存在的状态（实测 7 件），不能并进别的组。
            let onBoard = bucket.onBoard
            let offBoard = bucket.offBoard
            // 分组标题只写「角色 <标识>」，数量一律带「件」，避免与「角色数」混淆。
            let ownerLabel = rosterGroupTitle(forOwner: bucket.ownerID)
            rows.append(.init(
                id: ownerGroupRowID(forOwner: bucket.ownerID),
                kind: .group(title: ownerLabel,
                             detail: "棋盘上 \(onBoard.count) 件",
                             count: bucket.all.count),
                depth: 0, isLast: false
            ))
            appendItems(onBoard + offBoard, depth: 0, into: &rows)
        }

        return rows
    }

    /// 侧栏数据：与 `buildRoster` 完全同序、同锚点，供库存面板的角色侧栏使用。
    ///
    /// 【为什么复用 `orderedOwnerBuckets`】侧栏按钮顺序必须与主区分组行顺序一致，
    ///   否则点第 3 个按钮却滚到第 5 个角色。两处各写一份排序迟早会走偏。
    static func rosterCharacters(_ items: [NXEquipItem]) -> [NXEquipRosterCharacter] {
        orderedOwnerBuckets(items).map { bucket in
            NXEquipRosterCharacter(
                ownerID: bucket.ownerID,
                itemCount: bucket.all.count,
                anchorID: ownerGroupRowID(forOwner: bucket.ownerID)
            )
        }
    }

    /// 分组行标题。`0:0` 是通道里「未归属」的真实哨兵值。
    private static func rosterGroupTitle(forOwner ownerID: String) -> String {
        ownerID == "0:0" ? "未归属角色" : "角色 \(ownerID)"
    }

    /// 分组行 id。侧栏与主区必须由同一个函数生成，保证锚点不会对不上。
    private static func ownerGroupRowID(forOwner ownerID: String) -> String {
        "g-owner-\(ownerID)"
    }

    /// 按归属角色分桶并排好序：块序与块内序都定死。
    ///
    /// 【块顺序】棋盘上件数多者在前（玩家当前在用的角色自然靠前），
    ///   并列按已穿戴件数、再按 owner 标识升序，保证 4Hz 刷新下顺序稳定不跳动。
    private static func orderedOwnerBuckets(
        _ items: [NXEquipItem]
    ) -> [(ownerID: String, onBoard: [NXEquipItem], offBoard: [NXEquipItem], all: [NXEquipItem])] {
        var byOwner: [String: [NXEquipItem]] = [:]
        for item in items { byOwner[item.ownerID, default: []].append(item) }

        let ownerOrder = byOwner.keys.sorted { lhs, rhs in
            let left = byOwner[lhs] ?? []
            let right = byOwner[rhs] ?? []
            let leftOnBoard = left.filter(isOnBoard).count
            let rightOnBoard = right.filter(isOnBoard).count
            if leftOnBoard != rightOnBoard { return leftOnBoard > rightOnBoard }
            if left.count != right.count { return left.count > right.count }
            return lhs < rhs
        }

        return ownerOrder.compactMap { ownerID in
            guard let bucket = byOwner[ownerID], !bucket.isEmpty else { return nil }
            let onBoard = bucket.filter(isOnBoard).sorted { a, b in
                if a.boardRow != b.boardRow { return a.boardRow < b.boardRow }
                if a.boardColumn != b.boardColumn { return a.boardColumn < b.boardColumn }
                if a.boardSlot != b.boardSlot { return a.boardSlot < b.boardSlot }
                return a.id < b.id
            }
            let offBoard = bucket.filter { !isOnBoard($0) }.sorted { a, b in
                if a.name != b.name { return a.name < b.name }
                return a.id < b.id
            }
            return (ownerID: ownerID, onBoard: onBoard, offBoard: offBoard, all: bucket)
        }
    }

    /// 库存面板：按 类型 → 品质（紫在蓝前）→ 名称 分组列出装备。
    ///
    /// 分组键取 (kind, quality)；组间先按 kind 升序（核心 1 在模块 2 前），
    /// 再按 quality **降序**（紫 3 在蓝 2 前），与需求「紫 before 蓝」一致。
    /// 组内按名称、再按 uid 排，保证 4Hz 刷新下顺序完全稳定、不跳动。
    ///
    /// - Parameter groupPrefix: 分组标题前缀。默认「背包」——主面板传进来的是
    ///   未穿戴子集，属实；库存 sheet 的「全部物品」视图会传「全部」，避免把
    ///   已穿戴的装备也标成「背包」。
    static func buildInventory(_ items: [NXEquipItem], groupPrefix: String = "背包") -> [NXEquipTreeRow] {
        var rows: [NXEquipTreeRow] = []
        rows.reserveCapacity(items.count * 19)

        var groups: [String: [NXEquipItem]] = [:]
        for item in items {
            let key = "\(item.kind)-\(item.quality)"
            groups[key, default: []].append(item)
        }
        let orderedKeys = groups.keys.sorted { lhs, rhs in
            let l = parseKey(lhs), r = parseKey(rhs)
            if l.kind != r.kind { return l.kind < r.kind }
            if l.quality != r.quality { return l.quality > r.quality }
            return lhs < rhs
        }

        for key in orderedKeys {
            guard let bucket = groups[key], !bucket.isEmpty else { continue }
            let sorted = bucket.sorted { a, b in
                if a.name != b.name { return a.name < b.name }
                return a.id < b.id
            }
            let kind = sorted[0].kind
            let quality = sorted[0].quality
            rows.append(.init(
                id: "g-\(key)",
                kind: .group(
                    title: "\(groupPrefix) · \(NXEquipLabels.kindName(UInt8(clamping: kind))) · \(NXEquipLabels.qualityName(UInt8(clamping: quality)))",
                    detail: "按名称排序",
                    count: sorted.count
                ),
                depth: 0, isLast: false
            ))
            appendItems(sorted, depth: 0, into: &rows)
        }

        return rows
    }

    private static func parseKey(_ key: String) -> (kind: Int, quality: Int) {
        let parts = key.split(separator: "-")
        let kind = parts.count > 0 ? (Int(parts[0]) ?? 0) : 0
        let quality = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
        return (kind, quality)
    }

    /// 把一组装备追加成「装备节点 + 字段 + 主属性 + 副属性」，全部展开不折叠。
    private static func appendItems(_ items: [NXEquipItem], depth: Int, into rows: inout [NXEquipTreeRow]) {
        for (index, item) in items.enumerated() {
            let isLastItem = index == items.count - 1
            rows.append(.init(id: "i-\(item.id)", kind: .item(item),
                              depth: depth, isLast: isLastItem))

            // 字段行：全部是协议里的真实字段，不做任何推测换算。
            //
            // 【数字一律先拼成 String】`Text("\(UInt64)")` 走 LocalizedStringKey，
            // 会按当前 locale 加千分位（实测 item_key 被渲染成 `261,652,04`）。
            // item_key / uid 是协议内的裸整数标识，分隔符会让它看起来像别的字段，
            // 故全部用 `String(describing:)` 生成字面量文本。
            let fields: [(String, String)] = [
                ("uid", "\(item.uidSlot):\(item.uidSerial)"),
                ("item_key", String(item.itemKey)),
                ("棋盘位", item.boardPositionText),
                ("形状", shapeText(item)),
                ("格数", String(item.gridCount)),
                ("等级", "\(item.level)/\(item.maxLevel)"),
                ("突破", String(item.breakthrough)),
                ("数量", String(item.amount)),
                ("标记", flagsText(item))
            ]
            for (i, f) in fields.enumerated() {
                let lastField = i == fields.count - 1 && item.mainStats.isEmpty && item.subStats.isEmpty
                rows.append(.init(id: "f-\(item.id)-\(i)",
                                  kind: .field(label: f.0, value: f.1),
                                  depth: depth + 1, isLast: lastField))
            }

            appendStats(item.mainStats, label: "主属性", isMain: true,
                        depth: depth + 1, isLastAfter: item.subStats.isEmpty,
                        itemID: item.id, into: &rows)
            appendStats(item.subStats, label: "副属性", isMain: false,
                        depth: depth + 1, isLastAfter: true,
                        itemID: item.id, into: &rows)
        }
    }

    private static func appendStats(_ stats: [NXEquipAttr], label: String, isMain: Bool,
                                    depth: Int, isLastAfter: Bool,
                                    itemID: String, into rows: inout [NXEquipTreeRow]) {
        guard !stats.isEmpty else { return }
        rows.append(.init(id: "sg-\(itemID)-\(label)",
                          kind: .statGroup(label: label, count: stats.count),
                          depth: depth, isLast: false))
        for (i, stat) in stats.enumerated() {
            let isLast = i == stats.count - 1 && isLastAfter
            rows.append(.init(id: "s-\(itemID)-\(label)-\(i)",
                              kind: .stat(stat, isMain: isMain),
                              depth: depth + 1, isLast: isLast))
        }
    }

    /// 形状文本：中文名（若有）+ 资产键 + 机器可读掩码。
    private static func shapeText(_ item: NXEquipItem) -> String {
        let mask = String(format: "0x%08X", item.shapeMask)
        guard !item.shape.isEmpty else { return "—  \(mask)" }
        if let zh = NXEquipLabels.shapeName(item.shape) {
            return "\(zh)  \(item.shape)  \(mask)"
        }
        return "\(item.shape)  \(mask)"
    }

    /// 记录标记：中文位名 + 原始字节。
    ///
    /// 原始字节一定要露出来 —— 位名是解读，字节是事实；两者并排才不会
    /// 让「解读写错了」变成无从核对的黑箱。
    private static func flagsText(_ item: NXEquipItem) -> String {
        var names: [String] = []
        if item.placed { names.append("已上阵") }
        if item.equipped { names.append("已穿戴") }
        if item.locked { names.append("已锁定") }
        if item.discarded { names.append("已丢弃") }
        if item.arenaUsed { names.append("竞技场") }
        let raw = String(format: "0x%02X", item.recordFlags)
        return names.isEmpty ? "无  \(raw)" : "\(names.joined(separator: "·"))  \(raw)"
    }
}

// MARK: - 面板

/// 主面板：**只放已穿戴的装备**，按归属角色分块；背包（未穿戴）走 `库存管理` 独立面板。
///
/// 【为什么主面板不再全量平铺 115 件】用户明确否决了「主窗口一次铺完 115 件」：
///   主面板只占窗口约 1/3，全量铺开后真正想看的「谁穿着什么」被 62 件背包货淹没。
///   现在主面板回答「每个角色身上有什么」，背包单独进大面板回答「我还有什么」。
struct NXEquipmentPanel: View {
    let items: [NXEquipItem]
    let state: NXChannelState

    /// 库存入口的外部回调。nil = 本面板自己弹 sheet（独立使用时的旧行为）。
    /// 非 nil = 由宿主（Anomaly 大抽屉）统一弹，避免同一窗口两个 sheet presenter。
    var onOpenInventory: (() -> Void)? = nil

    /// 离屏出图时最多渲染的行数。真实窗口不受此限（LazyVStack + 滚动）。
    ///
    /// 【为什么是 44】800pt 高窗口减顶栏/内边距后约 700pt 可用，行高 15–18pt，
    /// 44 行刚好铺满且不裁切。多于此值离屏出图会被裁掉半行，看起来像 bug。
    private static let offscreenRowLimit = 44

    /// 库存面板是否展开。
    ///
    /// 【为什么用 @State 而不是提到 NXModel】库存面板是「本面板的二级视图」，
    ///   与 Anomaly 大抽屉的开关同生命周期；提到 model 会多出一个跨文件状态，
    ///   而本次只允许改本文件。`--equip-inventory` 供出图/验收时直接展开。
    ///
    /// 【为什么初值恒为 false，再在出现后置位】`.sheet(isPresented:)` 的初值为
    ///   true 时，SwiftUI 在窗口尚未挂载的第一帧就把这次呈现丢掉了（实测：
    ///   窗口已可见、状态为 true，但 CGWindowList 里始终没有 sheet 窗口）。
    ///   故初值固定 false，由 `onAppear` 延后一拍再置位——此时宿主窗口已就绪。
    @State private var showsInventory = false

    /// 已穿戴（`record_flags` 的 equipped 位 = 0x08）。这是「身上穿着」的唯一口径。
    private var equippedItems: [NXEquipItem] { items.filter(\.equipped) }
    /// 背包：未穿戴。与已穿戴互补，两者相加恒等于总数（按位划分，不重不漏）。
    private var inventoryItems: [NXEquipItem] { items.filter { !$0.equipped } }

    private var rows: [NXEquipTreeRow] { NXEquipTreeBuilder.buildRoster(equippedItems) }
    private var inventoryRows: [NXEquipTreeRow] { NXEquipTreeBuilder.buildInventory(inventoryItems) }

    /// 已穿戴装备涉及的**角色数**（`owner_slot:owner_serial` 去重，0:0 不计）。
    ///
    /// 【这不是「上阵角色数」】通道里没有队伍/上阵字段（写端 owner = 装备归属角色），
    ///   7 个标识是「配过装备的角色」，可能包含后备/替补，故文案一律写「已穿戴角色」。
    private var equippedOwnerCount: Int {
        Set(equippedItems.filter(\.hasOwner).map(\.ownerID)).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(NXColor.hairlineSoft).frame(height: 1)
            treeContent
        }
        .padding(11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // 视觉配方与 `NXSectionCard`（NextComponents.swift:113）完全一致：
        // 同一套 radiusM / 白 0.055 填充 / 白 0.10 描边。这里另建容器只是因为
        // NXSectionCard 的 VStack 不会撑满高度，而本面板必须是「一整块竖区」。
        .background {
            RoundedRectangle(cornerRadius: NXMetrics.radiusM, style: .continuous)
                .fill(Color.white.opacity(0.055))
        }
        .overlay {
            RoundedRectangle(cornerRadius: NXMetrics.radiusM, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        }
        .sheet(isPresented: $showsInventory) {
            // 传全量 items：sheet 内可切到「已穿戴角色」，若只传背包就没得切。
            NXEquipInventoryPanel(items: items, equippedCount: equippedItems.count, state: state)
        }
        // 出图/验收旗标：等宿主窗口挂载后再打开 sheet（见 showsInventory 的注释）。
        // 由宿主托管时不接管该旗标——宿主会自己打开它的 presenter。
        .onAppear {
            guard onOpenInventory == nil else { return }
            guard ProcessInfo.processInfo.arguments.contains("--equip-inventory") else { return }
            DispatchQueue.main.async { showsInventory = true }
        }
    }

    // MARK: 顶部：角色标识 + 计数 + 库存入口

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(NXColor.accent)
                Text(characterTitle)
                    .font(.system(size: NXFont.title, weight: .bold))
                    .foregroundStyle(NXColor.text)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                inventoryButton
            }

            // 角色名在通道与整个 App 里都不存在（通道只带 owner_slot:owner_serial），
            // 所以这里必须明确写「未解析名称」，不能让人误以为上面那串数字是角色名。
            Text(characterSubtitle)
                .font(.system(size: NXFont.micro))
                .foregroundStyle(NXColor.textTertiary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            // 【口径声明】通道只给「装备归属角色」，没有队伍/上阵字段，
            //   必须写清楚，否则「已穿戴角色 7 名」会被读成「上阵 7 人」（上阵上限 4）。
            HStack(spacing: 6) {
                Text("通道只提供装备归属角色，不区分上阵/后备")
                    .font(.system(size: 10))
                    .foregroundStyle(NXColor.textTertiary.opacity(0.85))
                    .lineLimit(1)
                Spacer(minLength: 4)
                NXChannelBadge(state: state)
            }

            if !NXEquipLabels.isVerified {
                // 需求 6：翻译未经游戏内核对时，在面板头部给一行提示。
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                    Text("属性名称为人工整理，待游戏内核对")
                        .font(.system(size: 10))
                }
                .foregroundStyle(NXColor.amber)
                .padding(.top, 1)
            }
        }
        .padding(.bottom, 8)
    }

    /// 库存入口。沿用大抽屉「退出」按钮的玻璃胶囊配方（`nxGlassChip`），
    /// 不自造新的按钮观感；数量直接写在按钮上，点之前就知道会看到多少件。
    private var inventoryButton: some View {
        Button {
            if let onOpenInventory {
                onOpenInventory()
            } else {
                showsInventory = true
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "shippingbox")
                    .font(.system(size: 10, weight: .semibold))
                Text("库存管理")
                    .font(.system(size: NXFont.micro, weight: .medium))
                Text("\(inventoryItems.count)")
                    .font(NXFont.mono(10, weight: .semibold))
                    .foregroundStyle(NXColor.textSecondary)
            }
            .foregroundStyle(NXColor.text)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .nxGlassChip()
        }
        .buttonStyle(.plain)
        .help("打开背包面板（未穿戴的 \(inventoryItems.count) 件）")
    }

    /// 主角色：已穿戴件数最多的 owner（并列时取棋盘上件数多者，再并列按 id 稳定排序）。
    ///
    /// 【为什么不是「取第一条」】通道里 115 件分属 7 个 owner 标识（含 62 件 0:0
    /// 无归属）。取第一条会随写入顺序漂移；按「已穿戴最多」选能稳定落在玩家当前
    /// 实际在用的那个角色上。
    private var primaryOwner: (id: String, onBoard: Int, total: Int)? {
        var stat: [String: (onBoard: Int, total: Int)] = [:]
        for item in equippedItems {
            guard item.hasOwner else { continue }
            var entry = stat[item.ownerID] ?? (0, 0)
            entry.total += 1
            if item.placed || item.boardSlot != NXEquipItem.boardSlotUnplaced { entry.onBoard += 1 }
            stat[item.ownerID] = entry
        }
        return stat
            .sorted { a, b in
                if a.value.total != b.value.total { return a.value.total > b.value.total }
                if a.value.onBoard != b.value.onBoard { return a.value.onBoard > b.value.onBoard }
                return a.key < b.key
            }
            .first
            .map { (id: $0.key, onBoard: $0.value.onBoard, total: $0.value.total) }
    }

    private var characterTitle: String {
        // 【为什么必须加「当前主角色」】通道里已穿戴装备分属多个 owner 标识，
        // 这里只是按「已穿戴件数最多」挑出来的一个，写成 `角色 <id>` 会让人
        // 以为整个面板只属于这一个角色，而下面树的每一块其实是不同 owner 的。
        if let owner = primaryOwner { return "角色 \(owner.id)（当前主角色）" }
        if items.isEmpty { return "角色 —" }
        return "角色 未知"
    }

    private var characterSubtitle: String {
        // 【计数口径】「名」是角色、「件」是装备，两种单位绝不混用。
        //
        // 旧实现把 placed 件数写成「已上阵 N」并紧挨着「角色标识」，用户读成
        // 「N 个角色已上阵」，而角色上限只有 4 个，直接成了不可能的数字。
        // 实测 115 条：flags=9（placed+equipped）46 件、flags=8（equipped 未 placed）
        // 7 件、flags=0（都没有）62 件 → 已穿戴 46+7=53 件、背包 62 件。
        // 数字全部现算：换角色/换配装后写死的值立刻失真。
        let equippedCount = equippedItems.count
        var parts: [String] = []
        if equippedOwnerCount > 0 {
            parts.append("已穿戴角色 \(equippedOwnerCount) 名 · 已穿戴 \(equippedCount) 件")
        } else {
            parts.append("已穿戴角色 无 · 已穿戴 \(equippedCount) 件")
        }
        parts.append("背包 \(inventoryItems.count) 件")
        return parts.joined(separator: " · ")
    }

    // MARK: 树主体

    @ViewBuilder
    private var treeContent: some View {
        if equippedItems.isEmpty {
            // 空态必须说明「为什么空」，而不是留一片白。
            Text(items.isEmpty ? state.emptyEquipLabel : "通道有 \(items.count) 件装备，但没有一件处于已穿戴状态")
                .font(.system(size: NXFont.micro))
                .foregroundStyle(NXColor.textTertiary)
                .padding(.top, 6)
        } else {
            NXEquipTreeScroll(rows: rows, limit: Self.offscreenRowLimit)
        }
    }
}

// MARK: - 库存管理面板

/// 库存面板的两种取景：同一批 115 件，换一种分组口径看。
///
/// 【为什么是「视图切换」而不是两个面板】用户把「谁穿着什么」这个视图从主窗口
///   搬进了库存 sheet：两视图共享同一份快照、同一个行渲染器，只有分组函数不同。
///   做两个面板会让计数口径与空态文案在两处慢慢走偏。
enum NXEquipInventoryMode: String, CaseIterable, Identifiable {
    /// 全部 115 件（已穿戴 + 背包），沿用 `buildInventory` 的 类型→品质 分组。
    case all
    /// 只列已穿戴，按归属角色分块 —— 直接复用主面板的 `buildRoster`，不另写一套。
    case roster

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部物品"
        case .roster: "已穿戴角色"
        }
    }
}

/// 库存面板：整窗呈现，可切换「全部物品 / 已穿戴角色」，细节层级与主面板完全一致。
///
/// 【为什么用 .sheet 而不是再造一层 overlay】`.sheet` 是窗口级模态，天然铺满并
///   自带关闭语义（Esc/点外部），不需要在 `NXRootView` 里加一个 zIndex 分支——
///   而本次只允许改本文件。视觉配方与主面板同一套卡面。
///
/// 【为什么入参是「全量 items + 已穿戴件数」】两个取景要的输入不同（全部要全量、
///   角色要已穿戴），但都已在本面板外算好；传全量进来再本地过滤，可以让两视图
///   共用同一个 `equippedItems` 派生，避免调用方把「背包」误当成「全部」。
struct NXEquipInventoryPanel: View {
    /// 通道里的全量装备（已穿戴 + 背包）。
    let items: [NXEquipItem]
    /// 已穿戴件数，由调用方按 `record_flags` 的 equipped 位算好后传入，
    /// 保证与主面板副标题的「已穿戴 N 件」是同一个数。
    let equippedCount: Int
    let state: NXChannelState

    /// 初始取景。默认「全部物品」；底部条带的「查看角色携带物」入口传 `.roster`。
    ///
    /// 【为什么用入参而不是让调用方改 @State】`mode` 是私有状态，外部无法设置。
    ///   加一个带默认值的入参既不改变既有调用点（`NXEquipmentPanel` 不传 → `.all`），
    ///   又让条带的两个入口能各自直达对应取景。
    var initialMode: NXEquipInventoryMode = .all

    /// 大面板行数上限：整窗高度约 760pt，行高 15–18pt，留出顶栏后取 120 行。
    private static let rowLimit = 120

    /// 离屏出图时侧栏最多画几个角色：`ImageRenderer` 不绘制 ScrollView 内容，
    /// 与 `rowLimit` 同理，只画前若干个并在末尾如实标注剩余数量。
    private static let offscreenSidebarLimit = 12

    /// 当前取景。默认「全部物品」。
    ///
    /// 【为什么用 @State + 启动参数】`--equip-inventory` 只负责「打开 sheet」；
    ///   出图验收还需要能直接落到「已穿戴角色」，故另加 `--equip-inventory-roster`
    ///   把初始值设为 `.roster`（不影响正常启动的默认值）。
    @State private var mode: NXEquipInventoryMode

    /// 显式 init：`@State` 的初值必须在这里写入，才能同时满足
    /// 「启动参数优先」与「调用方指定初始取景」两条规则。
    init(items: [NXEquipItem],
         equippedCount: Int,
         state: NXChannelState,
         initialMode: NXEquipInventoryMode = .all) {
        self.items = items
        self.equippedCount = equippedCount
        self.state = state
        self.initialMode = initialMode
        // 出图参数优先级最高：它只在验收进程里出现，正常使用不会命中。
        let argumentMode: NXEquipInventoryMode? =
            ProcessInfo.processInfo.arguments.contains("--equip-inventory-roster") ? .roster : nil
        _mode = State(initialValue: argumentMode ?? initialMode)
    }

    /// 侧栏当前选中的角色标识（`owner_slot:owner_serial`）。nil = 尚未初始化。
    ///
    /// 【为什么存标识而不是下标】4Hz 快照刷新可能让角色数/顺序变化，下标会漂移；
    ///   标识在通道里是稳定的。
    @State private var selectedOwnerID: String?

    /// 主区滚动请求。token 单调递增，保证「重复点同一个角色」也能重新定位。
    @State private var scrollRequest: NXEquipScrollRequest?

    /// 侧栏条目：顺序与锚点都与 `buildRoster` 的分组行一致。
    private var rosterCharacters: [NXEquipRosterCharacter] {
        NXEquipTreeBuilder.rosterCharacters(equippedItems)
    }

    /// 侧栏实际选中的角色：没选过、或选中的角色已不在通道里时，落到第一个。
    ///
    /// 【为什么要兜底】快照刷新后某个角色可能整块消失（装备全卸下），此时高亮
    ///   不能停在一个不存在的条目上，否则侧栏无高亮、主区也没有对应锚点。
    private var effectiveSelectedOwnerID: String? {
        let characters = rosterCharacters
        if let selected = selectedOwnerID, characters.contains(where: { $0.ownerID == selected }) {
            return selected
        }
        return characters.first?.ownerID
    }

    /// 侧栏按钮文案。
    ///
    /// 名称通道就绪后在此改用中文名，现按标识降级：通道目前只有
    /// `owner_slot:owner_serial`，没有角色名字段，故如实显示标识，绝不编造名字。
    private func sidebarLabel(for owner: NXEquipRosterCharacter) -> String {
        owner.ownerID == "0:0" ? "未归属角色" : "角色 \(owner.ownerID)"
    }

    /// 点侧栏：选中 + 请求主区滚到该角色分组行。
    private func selectRosterCharacter(_ character: NXEquipRosterCharacter) {
        selectedOwnerID = character.ownerID
        scrollRequest = NXEquipScrollRequest(
            anchorID: character.anchorID,
            token: (scrollRequest?.token ?? 0) + 1
        )
    }

    private var equippedItems: [NXEquipItem] { items.filter(\.equipped) }
    private var inventoryItems: [NXEquipItem] { items.filter { !$0.equipped } }

    /// 已穿戴装备涉及的**角色数**（`owner_slot:owner_serial` 去重，0:0 不计）。
    private var equippedOwnerCount: Int {
        Set(equippedItems.filter(\.hasOwner).map(\.ownerID)).count
    }

    /// 当前取景的行。两视图共用 `NXEquipTreeScroll` 与同一套中文标签。
    private var rows: [NXEquipTreeRow] {
        switch mode {
        case .all: NXEquipTreeBuilder.buildInventory(items, groupPrefix: "全部")
        case .roster: NXEquipTreeBuilder.buildRoster(equippedItems)
        }
    }

    /// 顶栏计数：口径随取景切换，数字全部现算。
    private var countSummary: String {
        switch mode {
        case .all:
            // 全部 = 已穿戴 + 背包，三项相加恒等于 items.count。
            return "全部 \(items.count) 件 · 已穿戴 \(equippedCount) 件 · 背包 \(inventoryItems.count) 件"
        case .roster:
            return "已穿戴角色 \(equippedOwnerCount) 名 · 已穿戴 \(equippedItems.count) 件"
        }
    }

    /// 排序/分组口径说明，随取景切换。
    private var orderingNote: String {
        switch mode {
        case .all: "全部装备按 类型 → 品质 → 名称 排序；品质紫在前。"
        case .roster: "已穿戴装备按归属角色分块；块内棋盘上的按 行→列→格 在前。"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "shippingbox")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(NXColor.accent)
                Text("库存管理")
                    .font(.system(size: NXFont.headline, weight: .bold))
                    .foregroundStyle(NXColor.text)
                modePicker
                Spacer(minLength: 12)
                NXChannelBadge(state: state)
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
            .frame(height: 56)

            Rectangle().fill(NXColor.hairlineSoft).frame(height: 1)

            HStack(spacing: 6) {
                Text(countSummary)
                    .font(.system(size: NXFont.micro, weight: .medium))
                    .foregroundStyle(NXColor.textSecondary)
                Spacer(minLength: 8)
                Text(orderingNote)
                    .font(.system(size: 10))
                    .foregroundStyle(NXColor.textTertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.top, 7)

            treeContent
        }
        // 【为什么给死最小尺寸】`.sheet` 默认按内容 ideal size 收紧，115 件的树
        //   会被压成一条窄条；这里明确要求「整窗级」大面板。
        .frame(minWidth: 1000, minHeight: 640)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // 与 Anomaly 大抽屉同一套「材质 + 深靛底」，但更实（0.96）：
        // sheet 是模态层，背后不该再透出可读文本叠成两层。
        .background {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                Rectangle().fill(NXColor.space1.opacity(0.96))
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: 取景切换

    /// 二段切换：`全部物品` / `已穿戴角色`。
    ///
    /// 【为什么自绘而不是 `Picker(.segmented)`】仓库里 `Picker(.segmented)` 只出现在
    ///   表单卡片内（`NextDriveView.swift:695`），其外观由系统接管、与全 App 自绘
    ///   风格不一致；且本面板需要参与离屏出图验收，自绘按钮的选中态是确定的。
    ///   配方照抄 `MissionConsole.swift:6488` 的互斥小按钮：选中填充 + 描边 + 高亮文字。
    private var modePicker: some View {
        HStack(spacing: 4) {
            ForEach(NXEquipInventoryMode.allCases) { candidate in
                let isSelected = candidate == mode
                Button {
                    mode = candidate
                } label: {
                    Text(candidate.title)
                        .font(.system(size: NXFont.micro, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? NXColor.accent : NXColor.textTertiary)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSelected ? NXColor.accent.opacity(0.16) : Color.white.opacity(0.045))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(isSelected ? NXColor.accent.opacity(0.55) : Color.white.opacity(0.10),
                                              lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help(candidate == .all ? "查看全部 \(items.count) 件装备" : "按归属角色查看已穿戴的 \(equippedCount) 件")
            }
        }
        .padding(.leading, 4)
    }

    // MARK: 树主体

    @ViewBuilder
    private var treeContent: some View {
        // 空态必须说明「为什么空」，而不是留一片白。
        if rows.isEmpty {
            Text(emptyText)
                .font(.system(size: NXFont.micro))
                .foregroundStyle(NXColor.textTertiary)
                .padding(16)
            Spacer(minLength: 0)
        } else if mode == .roster {
            rosterLayout
        } else {
            // 「全部物品」保持原样：整幅全宽、单栏，不出现侧栏。
            NXEquipTreeScroll(rows: rows, limit: Self.rowLimit)
                .padding(.horizontal, 10)
                .padding(.top, 2)
        }
    }

    /// 「已穿戴角色」专用布局：左固定宽角色侧栏 + 右详情树。
    ///
    /// 【为什么侧栏固定 170pt】树行最长的是属性行「基础攻击力 (25090872)  672」，
    ///   侧栏再宽就会挤压它；170 是「角色 1011040422:418554679」+ 件数能整行放下的
    ///   最小宽度（156 会把标识截成「角色 1011…:18554679」，而标识正是当前唯一可区分信息）。
    private var rosterLayout: some View {
        HStack(alignment: .top, spacing: 0) {
            rosterSidebar
            Rectangle()
                .fill(NXColor.hairlineSoft)
                .frame(width: 1)
                .padding(.vertical, 8)
            NXEquipTreeScroll(rows: rows, limit: Self.rowLimit, scrollRequest: scrollRequest)
                .padding(.horizontal, 10)
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            // 默认选中第一个角色：面板打开即有高亮，且主区与高亮指向同一个角色。
            if selectedOwnerID == nil { selectedOwnerID = rosterCharacters.first?.ownerID }
        }
    }

    /// 角色侧栏：固定宽度、自身可滚动（角色多时不会把整列撑出面板）。
    private var rosterSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: "person.2.fill").font(.system(size: 10))
                Text("角色").font(.system(size: NXFont.micro, weight: .semibold))
                Spacer(minLength: 4)
                Text("\(rosterCharacters.count)")
                    .font(NXFont.mono(10, weight: .semibold))
            }
            .foregroundStyle(NXColor.textTertiary)
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 6)

            if NXRenderMode.isOffscreen {
                // 离屏出图不绘制 ScrollView 内容（仓库既有结论），这里用固定 VStack
                // 并如实标注未出图的角色数，避免侧栏在截图里变成一片空白。
                VStack(spacing: 4) {
                    ForEach(rosterCharacters.prefix(Self.offscreenSidebarLimit)) { character in
                        rosterButton(character)
                    }
                    if rosterCharacters.count > Self.offscreenSidebarLimit {
                        Text("另有 \(rosterCharacters.count - Self.offscreenSidebarLimit) 名未出图")
                            .font(.system(size: 10))
                            .foregroundStyle(NXColor.textTertiary)
                            .padding(.top, 4)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 4) {
                        ForEach(rosterCharacters) { character in
                            rosterButton(character)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 10)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(width: 170, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.white.opacity(0.028))
    }

    /// 单个角色按钮：名称 + 件数，选中态 = 强调色底 + 左侧强调竖条。
    private func rosterButton(_ character: NXEquipRosterCharacter) -> some View {
        let isSelected = character.ownerID == effectiveSelectedOwnerID
        return Button {
            selectRosterCharacter(character)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(sidebarLabel(for: character))
                    .font(.system(size: NXFont.micro, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? NXColor.text : NXColor.textSecondary)
                    .lineLimit(1)
                    // 标识是当前唯一可区分信息，宁可缩一点也不要截成「1011…:18554679」。
                    .minimumScaleFactor(0.82)
                    .truncationMode(.middle)
                Text("\(character.itemCount) 件")
                    .font(NXFont.mono(10, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? NXColor.accent : NXColor.textTertiary)
            }
            .padding(.leading, 11)
            .padding(.trailing, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: NXMetrics.radiusS, style: .continuous)
                    .fill(isSelected ? NXColor.accent.opacity(0.16) : Color.white.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: NXMetrics.radiusS, style: .continuous)
                    .strokeBorder(isSelected ? NXColor.accent.opacity(0.55) : Color.white.opacity(0.10),
                                  lineWidth: 1)
            )
            .overlay(alignment: .leading) {
                // 左侧强调竖条：色块之外的第二重选中信号，色弱也能分辨。
                if isSelected {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(NXColor.accent)
                        .frame(width: 3)
                        .padding(.vertical, 6)
                }
            }
        }
        .buttonStyle(.plain)
        .help("滚动到 \(sidebarLabel(for: character)) 的 \(character.itemCount) 件已穿戴装备")
    }

    private var emptyText: String {
        switch mode {
        case .all:
            return "通道里没有装备记录"
        case .roster:
            return items.isEmpty
                ? state.emptyEquipLabel
                : "通道有 \(items.count) 件装备，但没有一件处于已穿戴状态"
        }
    }

    @Environment(\.dismiss) private var dismiss
}

// MARK: - 树滚动容器（主面板与库存面板共用）

/// 树体渲染：离屏出图用固定 VStack（ScrollView 不绘制内容），真实窗口用 LazyVStack。
///
/// 【为什么抽这一层】主面板与库存面板的行渲染逻辑完全相同，只有行数上限不同；
///   复制两份会让「另有 N 行未出图」这类诚实披露在两处慢慢走偏。
private struct NXEquipTreeScroll: View {
    let rows: [NXEquipTreeRow]
    let limit: Int
    /// 外部请求「滚到某个锚点」。主面板不传（默认 nil），行为与改动前完全一致。
    ///
    /// 【为什么放在这里而不是另写一个渲染器】侧栏与主区必须共用同一套行渲染，
    ///   否则「另有 N 行未出图」这类披露、缩进与连接线会在两处慢慢走偏。
    var scrollRequest: NXEquipScrollRequest? = nil

    var body: some View {
        if NXRenderMode.isOffscreen {
            let visible = Array(rows.prefix(limit))
            VStack(alignment: .leading, spacing: 0) {
                ForEach(visible) { row in
                    NXEquipTreeRowView(row: row)
                }
                if rows.count > visible.count {
                    Text("另有 \(rows.count - visible.count) 行未出图（真实窗口可滚动查看）")
                        .font(.system(size: 10))
                        .foregroundStyle(NXColor.textTertiary)
                        .padding(.top, 6)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            NXEquipTreeRowView(row: row)
                                // 锚点挂在每一行上：分组行即角色锚点，其余行是无害的多余 id。
                                .id(row.id)
                        }
                    }
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // 【更新时机】挂在 token 上：每次点击都是新 token，重复点同一个角色
                //   也会重新定位；而 4Hz 快照刷新不换 token，不会把用户的滚动位置抢回来。
                .onChange(of: scrollRequest?.token) { _, _ in
                    guard let request = scrollRequest else { return }
                    withAnimation(.easeInOut(duration: 0.22)) {
                        proxy.scrollTo(request.anchorID, anchor: .top)
                    }
                }
                // 首次出现就定位到默认选中的角色，避免面板打开时主区停在顶部、
                // 与侧栏高亮的角色不是同一个。这里不挂 id：只做一次。
                // 等一帧让 LazyVStack 先建立锚点，否则首次 scrollTo 会落空。
                .task {
                    guard let request = scrollRequest else { return }
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    proxy.scrollTo(request.anchorID, anchor: .top)
                }
            }
        }
    }
}

// MARK: - 单行渲染

private struct NXEquipTreeRowView: View {
    let row: NXEquipTreeRow

    /// 每级缩进宽度。14pt 是「一眼能看出层级、又不浪费横向空间」的折中：
    /// 本面板约占窗口 1/3（1280 宽时约 427pt），4 级缩进 56pt 仍留得下
    /// `基础攻击力 (25090872)  672` 这一整行。
    private static let indentUnit: CGFloat = 14

    var body: some View {
        content
            .padding(.leading, CGFloat(row.depth) * Self.indentUnit)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .topLeading) {
                // 连接线画在 overlay 里，不参与布局：行高仍由文本决定。
                if row.depth > 0 { connectors }
            }
    }

    private var verticalPadding: CGFloat {
        switch row.kind {
        case .group: 5
        case .item: 4
        case .statGroup: 3
        case .field, .stat: 1.5
        case .note: 2
        }
    }

    @ViewBuilder
    private var content: some View {
        switch row.kind {
        case .group(let title, let detail, let count):
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: NXFont.caption, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
                Text("\(count)")
                    .font(NXFont.mono(10, weight: .semibold))
                    .foregroundStyle(NXColor.textSecondary)
                Spacer(minLength: 4)
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(NXColor.textTertiary)
            }
            .padding(.top, 2)

        case .item(let item):
            itemRow(item)

        case .field(let label, let value):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(label)
                    .font(.system(size: NXFont.micro))
                    .foregroundStyle(NXColor.textTertiary)
                    .frame(width: 58, alignment: .leading)
                Text(value)
                    .font(NXFont.mono(10))
                    .foregroundStyle(NXColor.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    // 同上：数据是载荷，名字可截断。标签列已固定 58pt，这里让值先于
                    // 尾部 Spacer 拿到剩余宽度，窄窗下至少保留可读的一段而不是被挤没。
                    .layoutPriority(1)
                Spacer(minLength: 0)
            }

        case .statGroup(let label, let count):
            HStack(spacing: 5) {
                Text(label)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(NXColor.textTertiary)
                Text("(\(count))")
                    .font(NXFont.mono(9.5))
                    .foregroundStyle(NXColor.textTertiary)
                Spacer(minLength: 0)
            }

        case .stat(let attr, let isMain):
            statRow(attr, isMain: isMain)

        case .note(let text):
            Text(text)
                .font(.system(size: 10))
                .foregroundStyle(NXColor.textTertiary)
        }
    }

    private func itemRow(_ item: NXEquipItem) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(nxEquipQualityColor(item.quality))
                .frame(width: 7, height: 7)
            // 【为什么不额外再渲染一个品质文字】`NXEquipLabels.itemName` 的返回值
            // 已经带品质（如「3格L形(左上)·紫色」），首版又在后面追加了一个「紫色」，
            // 实测截图里出现「紫色 … 紫色」重复。品质信息以「颜色点 + 名称内词」表达；
            // 翻译缺失（只显示资产名）时，资产名本身就带 `_Purple` 后缀，仍可辨。
            Text(displayItemName(item))
                .font(.system(size: NXFont.body, weight: .medium))
                .foregroundStyle(NXColor.text)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Text(levelText(item))
                .font(NXFont.mono(10))
                .foregroundStyle(NXColor.textSecondary)
                // 数据是载荷，名字可截断：等级与数值同理，窄窗下不能被长名字挤掉。
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            if item.locked {
                Image(systemName: "lock.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(NXColor.amber)
            }
        }
    }

    /// 等级文本。同 `statRow` 的理由：避免 Text 的本地化数字格式化。
    private func levelText(_ item: NXEquipItem) -> String {
        "Lv.\(item.level)/\(item.maxLevel)"
    }

    /// 中文名（有则加）与资产键并排：`L形3格  cell3_style4_1_Purple`。
    /// 翻译缺失时**只显示资产键**，不留空白、也不拿 id 冒充名称。
    private func displayItemName(_ item: NXEquipItem) -> String {
        let raw = item.name.isEmpty ? "未命名装备" : item.name
        if let zh = NXEquipLabels.itemName(assetName: raw) { return "\(zh)  \(raw)" }
        return raw
    }

    private func statRow(_ attr: NXEquipAttr, isMain: Bool) -> some View {
        // 需求 5：中文名与 id 并排，形如 `基础攻击力 (25090872)  672`。
        //
        // 【为什么分成两种写法】`statLabelOrFallback` 在查不到中文时已经返回
        // `属性#<id>`，若再统一追加 `(<id>)` 就变成 `属性#25090840 (25,090,840)`
        // ——同一个 id 出现两遍（首版实测截图正是这样）。故：有中文才追加 id；
        // 没中文时只保留 fallback 里那一个 id。
        //
        // 【为什么 id 用 String 先拼好】`Text("(\(id))")` 是 LocalizedStringKey，
        // 数字插值会走本地化格式化，实测被加上千分位变成 `(25,090,872)`，
        // 而协议里的 id 是裸整数，加分隔符会被误读成多个字段。
        let nameText: String
        if let zh = NXEquipLabels.statName(id: attr.attrID) {
            nameText = "\(zh) (\(attr.attrID))"
        } else {
            nameText = NXEquipLabels.statLabelOrFallback(id: attr.attrID)
        }
        let value = NXEquipLabels.statValueLabel(
            value: attr.value, maxValue: attr.maxValue, percent: attr.percent
        )
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(nameText)
                .font(.system(size: NXFont.micro, weight: isMain ? .medium : .regular))
                .foregroundStyle(isMain ? NXColor.text : NXColor.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            Text(value)
                .font(NXFont.mono(10, weight: isMain ? .semibold : .regular))
                .foregroundStyle(isMain ? NXColor.text : NXColor.textSecondary)
                .lineLimit(1)
                // 【为什么数值优先、名字可截断】数据是载荷，名字可截断。
                // 名字（`攻击力 (25090872)`）是长文本且可省略，数值是这一行唯一的信息载荷。
                // 二者默认同为 layoutPriority 0 时，HStack 先满足靠前的名字，窄窗里名字
                // 吃光可用宽度，数值被压成 0 宽、整列消失（用户截图即此现象）。
                // fixedSize 让数值按理想宽度占位、layoutPriority 让它在分配顺序上先于名字，
                // 于是窄窗下由名字退让（middle 截断），数值始终完整可见。
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
        }
    }

    // MARK: 连接线

    private var connectors: some View {
        Canvas { context, size in
            for level in 0..<row.depth {
                let x = CGFloat(level) * Self.indentUnit + Self.indentUnit / 2
                var path = Path()
                if level == row.depth - 1 {
                    // 最后一级：竖脊到本行中线后拐横钩；是最后一个子项则只画半格。
                    let midY = size.height / 2
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: row.isLast ? midY : size.height))
                    path.move(to: CGPoint(x: x, y: midY))
                    path.addLine(to: CGPoint(x: x + Self.indentUnit / 2, y: midY))
                } else {
                    // 祖先层级：连续竖脊，穿过整行，形成「同一条枝干」的观感。
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                }
                context.stroke(
                    path,
                    with: .color(Color.white.opacity(level == row.depth - 1 ? 0.22 : 0.10)),
                    lineWidth: 1
                )
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 品质配色

/// 品质色。与 `NXEquipListView` 内部的 `qualityColor`（AnomalyWidgets.swift:424）
/// 取同一组颜色；那边是 private，跨文件不可见，故在此重写一份。
/// 之所以不抽公共函数：仓库里品质色目前只有这两处用法，抽公共层属于
/// 「为两处调用造一层抽象」，收益低于维护成本。
private func nxEquipQualityColor(_ quality: Int) -> Color {
    switch quality {
    case 0: Color(white: 0.75)
    case 1: NXColor.ok
    case 2: Color(red: 0.36, green: 0.62, blue: 1.0)
    case 3: NXColor.auroraViolet
    case 4: NXColor.amber
    case 5: NXColor.danger
    default: NXColor.textTertiary
    }
}
