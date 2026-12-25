// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NextAnomalyFullView.swift — Anomaly 全窗口大抽屉
//
//  【为什么从 336pt 窄抽屉搬到这里】Anomaly 的功能面会持续增长，窄抽屉
//    （NextPanels.swift 的 `anomaly(...)`）只有 336pt 宽、约 620pt 高，
//    7 张卡必须靠「状态/库存/管理」三组切换才装得下，用户得在一列窄条里翻。
//    整窗铺开后同屏能并排三列，内容一次看全，也给后续功能留出落位。
//
//  【不欺骗（沿用 NextPanels 文件头三条口径）】
//    ① 真实可达 → 显示真实值；
//    ② 后端有但无通道 → 显式标「待接线」；
//    ③ 后端没有 → 标「未实现」并说明缺什么。
//    本页据此**删掉**了窄抽屉管理组里的四张占位卡（感知与显示 / 插件管理 /
//    自动化 / 开发工具），其中「内建插件 40」是过期硬编码（磁盘实测 53 个
//    manifest），「热加载 支持」无任何后端依据。宁可留白，不补假数据凑满。
//
//  【数据来源】全部为既有真实接线，本文件不新增任何数据通道：
//    · `model.anomaly`（NXAnomalyRuntime，4Hz 轮询，进页即有数据）
//    · `NXMainBundleProbe.shared.pluginCount()`（扫 `Anomaly/plugins/*/manifest.json`）
//    · `model.anomaly.espState`（只读探测 /aurora_esp_v1）
//
//  【离屏出图约束】`--shot` 下 ScrollView 不绘制内容，故本页不用 ScrollView：
//    插件窗口与装备列表各自带分页 / 可视行数上限（组件内既有机制），
//    页码与「另有 N 项未显示」如实披露，不静默截断。

import SwiftUI

public struct NXAnomalyFullView: View {
    @Bindable var model: NXModel
    /// 顶部退出按钮回调。动画由 `NXModel.closeAnomalyFull()` 的事务驱动，
    /// 这里只负责发起，不自带 withAnimation（避免与事务叠加成两次动画）。
    let onClose: () -> Void

    /// 插件清单真实数量。nil = 扫盘失败（找不到仓库根 / 目录不可读）。
    /// 【为什么不写死 53】53 是今天磁盘上的实测值；插件增删后写死的数字
    /// 立刻变成假数据。扫不到就显示「清单未找到」，绝不回落硬编码。
    @State private var pluginCount: Int?

    /// 库存面板当前取景。nil = 未打开。
    ///
    /// 【为什么收敛到抽屉层】底部条带与装备面板头部都有「库存管理」入口，
    /// 若各自 `.sheet`，同一窗口会出现两个 presenter（实测第二个会被系统吞掉）。
    /// 这里用 `NXEquipInventoryMode` 作为 item：它的枚举值既是「开不开」也是
    /// 「开哪一屏」，一个 presenter 同时承载 `库存管理`（全部）与
    /// `查看角色携带物`（已穿戴角色）两条入口。
    @State private var inventoryMode: NXEquipInventoryMode?

    public init(model: NXModel, onClose: @escaping () -> Void) {
        self._model = Bindable(wrappedValue: model)
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            content
        }
        // 【铺满整个窗口】大抽屉要盖住首页全部内容（含 44pt 顶栏），
        // 所以这里**不留**窄抽屉那 44pt 占位，直接顶到窗口上沿。
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            // 与窄抽屉同一套「材质 + 深靛底」配方（NextPanels.swift:124-129），
            // 但底色更实：窄抽屉是侧边浮层、可以透出背后的内容；
            // 大抽屉铺满整窗，若沿用 0.82 会让首页文字从整页背后透出来，
            // 叠成两层可读文本。这里把不透明度提到 0.94，只留一点材质通透感。
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                Rectangle().fill(NXColor.space1.opacity(0.94))
            }
        }
        .overlay(alignment: .leading) {
            // 左缘描边：滑入 / 滑出过程中它是「这块板子的边」，
            // 静止后与内容区无冲突。
            Rectangle().fill(Color.white.opacity(0.12)).frame(width: 1)
        }
        .shadow(color: .black.opacity(NXShadow.drawerOpacity),
                radius: NXShadow.drawerRadius, x: NXShadow.drawerX, y: 0)
        // 全抽屉唯一的库存 presenter：条带两个入口与装备面板头部共用它。
        .sheet(item: $inventoryMode) { mode in
            NXEquipInventoryPanel(items: model.anomaly.equipItems,
                                  equippedCount: model.anomaly.equipItems.filter(\.equipped).count,
                                  state: model.anomaly.equipState,
                                  initialMode: mode)
        }
        .task(priority: .utility) {
            let count = await NXMainBundleProbe.shared.pluginCount()
            if !Task.isCancelled { pluginCount = count }
        }
        .onAppear {
            // 出图/验收旗标：等宿主窗口挂载后再打开（与 NXEquipmentPanel 原先的
            // 延迟一拍同理——窗口未就绪时 `.sheet` 的首次呈现会被系统丢掉）。
            let args = ProcessInfo.processInfo.arguments
            guard args.contains("--equip-inventory") else { return }
            let mode: NXEquipInventoryMode = args.contains("--equip-inventory-roster") ? .roster : .all
            DispatchQueue.main.async { inventoryMode = mode }
        }
    }

    // MARK: 顶栏（退出按钮在这里）

    private var header: some View {
        HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(0.07))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
                Image(systemName: NXDrawer.anomaly.icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(NXColor.accent)
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 1) {
                Text(NXDrawer.anomaly.title)
                    .font(.system(size: NXFont.headline, weight: .bold))
                    .foregroundStyle(NXColor.text)
                Text("插件平台 · 只读")
                    .font(.system(size: NXFont.micro))
                    .foregroundStyle(NXColor.textTertiary)
            }

            Spacer(minLength: 12)

            // 三条通道的实时状态常驻顶栏：进页第一眼就知道数据是不是活的，
            // 不必翻到某张卡里才看到「等待后端通道」。
            NXChannelBadge(state: model.anomaly.uiState)
            NXChannelBadge(state: model.anomaly.equipState)
            NXChannelBadge(state: model.anomaly.charState)

            Button(action: onClose) {
                HStack(spacing: 5) {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                    Text("退出").font(.system(size: NXFont.body, weight: .medium))
                }
                .foregroundStyle(NXColor.text)
                .padding(.horizontal, 13).padding(.vertical, 8)
                .nxGlassChip()
            }
            .buttonStyle(.plain)
            .help("关闭并返回首页")
        }
        .padding(.horizontal, NXMetrics.padL)
        .frame(height: 56)
        .overlay(alignment: .bottom) {
            Rectangle().fill(NXColor.hairlineSoft).frame(height: 1)
        }
    }

    // MARK: 内容（三列 + 底部库存条带）

    private var content: some View {
        GeometryReader { proxy in
            // 三列宽度按内容性质分配，而不是均分：
            //   左列是键值型状态卡（窄而高）→ 窄窗最先让位（基准 300，按 22% 收缩）；
            //   中列是插件界面（控件多、需要横向空间）→ 吃掉分配后的精确余量；
            //   右列是「上阵角色 + 装备树」→ 基准占窗口 36%，但绝不因此撑破窗口。
            //
            // 【为什么右列基准从 1/3 提到 36%】用户反馈队伍区「有点塞不下」。
            // 上阵卡片要同时放下「中文名 + 等级 + 生命条 + 逐角色属性」，
            // 1/3（1200 宽时 400pt）会让「角色 1011040422:418554679」这类标识与
            // 血条数值互相挤压；36%（432pt）才留得下整行。加宽的来源是左列状态卡：
            // 它只放键值行，收缩后仍可读；中列仍由「相减得到」，下限 240 不变。
            // 中列下限 240pt：低于此宽度插件控件（按钮/滑块）会互相压叠。
            // 具体的宽度公式与「三列之和恒 ≤ 窗口宽」不变式见下方分配处。
            // 【不变式：三列之和恒 ≤ 窗口宽，按构造成立，不靠运气】
            // 原先左列固定 300、右列 max(w/3, 360)、中列保底 320，三列下限相加
            // = pad*2 + 300 + 320 + 360 + gap*2 = 1048pt，而窗口最小宽度只有
            // 880pt（App/AuroraDriveApp.swift:1714），880～1048 之间 HStack 必然
            // 溢出，右列（装备列）被挤到窗口外——用户看到面板壳却没有数值。
            //
            // 现在改成「先算可用宽度，再按优先级分配，最后中列吃掉精确余量」：
            //   available = 窗口宽 - 左右内边距 - 列间距
            //   左列 = min(300, 窗口宽 * 0.22)          —— 窄窗第一个让位
            //   装备列 = min(max(窗口宽 * 0.36, 300), available - 左列 - 中列下限)
            //                                            —— 保持 36%，但绝不为它撑破窗口
            //   中列 = available - 左列 - 装备列          —— 余量，由构造保证恒 ≥ 下限
            // 因为中列是「相减得到」而不是「独立取 max」，三列之和恒等于 available，
            // 加上内边距与间距正好等于窗口宽，任何宽度下都不可能溢出或为负。
            //
            // 【纵向：没有整幅条带】曾试过「抽屉底部整幅横条放库存」，用户明确否决：
            //   横条跨满整个窗口宽，视觉上把三列切成两段。现在库存与角色卡都只发生在
            //   右列内部（4:1 纵向切分，见 rightColumn），三列各自吃满整个可用高度。
            //
            // 极窄窗（< 800pt）退化：隐藏左列状态卡，只留插件界面 + 装备列。
            // 800 这个阈值是算出来的：中列下限 240 时，三列可容纳的临界宽度约 780pt
            // （w - 68 - 0.22w - 300 ≥ 240 → w ≥ 779.5），留 20pt 余量。
            // 实测窗口地板是 880pt，所以这条分支是防御性的，正常缩放走不到。
            let gap = NXMetrics.gap
            let pad = NXMetrics.padL
            let width = proxy.size.width
            let height = proxy.size.height
            let midFloor: CGFloat = 240
            let leftHideThreshold: CGFloat = 800
            let showsLeftColumn = width >= leftHideThreshold

            // 列间距数量随列数变化：三列 2 个 gap，两列 1 个 gap。
            let gapCount: CGFloat = showsLeftColumn ? 2 : 1
            let available = max(width - pad * 2 - gap * gapCount, 0)
            let leftW = showsLeftColumn ? min(300, width * 0.22) : 0
            // 装备列先按 36% 取，再用「可用宽度减掉左列与中列下限」封顶，
            // 并兜住 0：即使窗口被压到荒谬的宽度也不会算出负数宽度。
            let equipCeiling = available - leftW - midFloor
            let equipW = max(min(max(width * 0.36, 300), equipCeiling), 0)
            let midW = max(available - leftW - equipW, 0)

            // 三列统一吃满可用高度（不再为任何底部条带让位）。
            let columnsH = max(height - pad * 2, 0)

            HStack(alignment: .top, spacing: gap) {
                if showsLeftColumn {
                    leftColumn.frame(width: leftW)
                }
                middleColumn.frame(width: midW)
                rightColumn.frame(width: equipW)
            }
            .frame(height: columnsH, alignment: .top)
            .padding(.horizontal, pad)
            .padding(.vertical, pad)
            .frame(width: width, height: height, alignment: .top)
        }
        // 内容超出一屏时裁剪而不是撑破容器：本页不用 ScrollView（离屏出图不绘制），
        // 各列内部已用分页 / 可视行数上限控制高度。
        .clipped()
    }

    // MARK: 左列：通道状态 + 插件清单

    private var leftColumn: some View {
        VStack(alignment: .leading, spacing: NXMetrics.gap) {
            NXSectionCard(title: "连接状态", icon: "bolt.horizontal") {
                channelRow("插件界面", state: model.anomaly.uiState)
                uiDataAgeRow
                channelRow("装备库存", state: model.anomaly.equipState)
                NXKVRow("装备条数", "\(model.anomaly.equipItems.count)")
                channelRow("上阵角色", state: model.anomaly.charState)
                NXKVRow("角色数", "\(model.anomaly.charRecords.count)")
                if model.anomaly.equipTruncated {
                    NXKVRow("截断", "部分条目未显示", valueColor: NXColor.amber)
                }
                if model.anomaly.equipDropped > 0 || model.anomaly.equipAttrErrors > 0 {
                    NXKVRow("丢弃 / 属性失败",
                            "\(model.anomaly.equipDropped) / \(model.anomaly.equipAttrErrors)",
                            valueColor: NXColor.amber)
                }
            }

            NXSectionCard(title: "插件清单", icon: "square.stack.3d.up") {
                if let n = pluginCount {
                    NXKVRow("磁盘 manifest", "\(n) 个")
                } else {
                    NXKVRow("磁盘 manifest", "清单未找到", valueColor: NXColor.textTertiary)
                }
                NXKVRow("当前可见窗口", "\(model.anomaly.uiWindows.count) 个")
                // 【为什么标未接线而不是「支持」】窄抽屉原写「热加载 支持」，
                // 全仓无任何依据；且插件启停没有写通道（全链路只读），
                // 标「支持」会让用户以为这里能启停插件。
                NXAnomalyNoteRow("插件启停",
                                 "全链路只读",
                                 badge: .missing("NextUI 只读，不支持启停"))
            }

            // ESP：真实探测结果。通道当前不存在（写端未加载进游戏进程），
            // 如实显示「未连接」，不写成「已关闭」——那会让人以为功能已实现只是关着。
            NXSectionCard(title: "实体 ESP", icon: "viewfinder") {
                switch model.anomaly.espState {
                case .missing:
                    NXAnomalyNoteRow("游戏核心", "未连接",
                                     badge: .pending("核心未加载"))
                case .ready(let count):
                    NXKVRow("实体", "\(count)")
                case .stale(let count):
                    NXKVRow("实体", "\(count) · 数据过期", valueColor: NXColor.amber)
                }
                NXKVRow("入口", "首页长条 · 诊断抽屉")
            }
        }
    }

    private func channelRow(_ label: String, state: NXChannelState) -> some View {
        HStack {
            Text(label).font(.system(size: NXFont.micro))
                .foregroundStyle(NXColor.textTertiary)
            Spacer()
            NXChannelBadge(state: state)
        }
    }

    /// 「数据有多久没变」——与上面的连接徽章是两件正交的事：
    /// 徽章回答写端还活着吗（heartbeat），这里回答内容静置了多久（built_at）。
    /// 插件界面天然静止，所以这里数值大是**正常**的，用中性色而不是告警色。
    @ViewBuilder
    private var uiDataAgeRow: some View {
        HStack {
            Text("数据静置").font(.system(size: NXFont.micro))
                .foregroundStyle(NXColor.textTertiary)
            Spacer()
            Text(NXUISnapshot.dataAgeText(model.anomaly.uiDataAge))
                .font(.system(size: NXFont.micro, weight: .medium))
                .foregroundStyle(NXColor.textSecondary)
                .help("插件界面内容距上次变化的时间；静止不代表连接异常")
        }
    }

    // MARK: 中列：插件界面（真实窗口）

    private var middleColumn: some View {
        VStack(alignment: .leading, spacing: NXMetrics.gap) {
            NXSectionCard(title: "插件界面", icon: "rectangle.3.group") {
                if model.anomaly.uiWindows.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("暂无插件面板")
                            .font(.system(size: NXFont.micro))
                            .foregroundStyle(NXColor.textTertiary)
                        Text("游戏未启动或插件尚未绘制界面都属正常状态；连接后每秒自动重试。")
                            .font(.system(size: 10))
                            .foregroundStyle(NXColor.textTertiary.opacity(0.8))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    // 大抽屉高度是窄抽屉的近两倍，一页放 2 个窗口而不是 1 个。
                    // 分页机制与文案都是 `NXPluginGroupsView` 既有的，此处只改每页条数。
                    NXPluginGroupsView(groups: model.anomaly.pluginGroups, windowsPerPage: 2)
                    if model.anomaly.uiDroppedControls > 0 {
                        Text("面板过长，已省略 \(model.anomaly.uiDroppedControls) 项")
                            .font(.system(size: 10))
                            .foregroundStyle(NXColor.amber)
                    }
                    if model.anomaly.uiDroppedWindows > 0 {
                        Text("窗口过多，已省略 \(model.anomaly.uiDroppedWindows) 个")
                            .font(.system(size: 10))
                            .foregroundStyle(NXColor.amber)
                    }
                }
            }
        }
    }

    // MARK: 右列：上 4/5 角色详情 + 下 1/5 已登录角色卡

    private var rightColumn: some View {
        // 【几何：右列内部 4:1 纵向切分】用户给的比喻是 10 高 × 5 宽的矩形：
        //   上面 8 高 × 5 宽 = 角色详情（大区），下面 2 高 × 5 宽 = 已登录角色小卡。
        //   两块**同宽**（都吃 equipW），所以这里只切纵向，宽度一律用
        //   `proxy.size.width` 透传，不出现任何跨窗口的横条。
        //
        // 【为什么详情区是 4/5】用户要求队伍区「装得下」：详情区要给中文名、
        //   等级、生命条 + 数值、完整标识与属性说明留出余量。1/5 的小卡条只需
        //   容下一行短标识 + 等级，横向滚动承载人数。
        //
        // 【gap 只扣一次】两块之间 10pt 间距，从 4:1 的可用高度里先扣掉，
        //   再按 80/20 分配，保证两块之和恒等于列高、不溢出。
        GeometryReader { proxy in
            let blockGap: CGFloat = 10
            let usableH = max(proxy.size.height - blockGap, 0)
            let detailH = usableH * 0.8
            let stripH = usableH * 0.2

            VStack(spacing: blockGap) {
                NXPartyPanel(records: model.anomaly.charRecords,
                             state: model.anomaly.charState,
                             inventoryItemCount: model.anomaly.equipItems.count,
                             onOpenInventory: { inventoryMode = .all })
                    .frame(height: detailH, alignment: .top)

                NXLoggedCharacterStrip(records: model.anomaly.charRecords,
                                       state: model.anomaly.charState)
                    .frame(height: stripH, alignment: .top)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
    }
}

// MARK: - 带接线标注的说明行

/// 键 + 值 + 接线徽标。用于「后端有但无通道 / 后端没有」两类如实标注，
/// 样式对齐 `NextPanels` 的 `nxStatusRow`（同一套 NXWiring 语义与徽标组件）。
private struct NXAnomalyNoteRow: View {
    let key: String
    let value: String
    let badge: NXWiring

    init(_ key: String, _ value: String, badge: NXWiring) {
        self.key = key; self.value = value; self.badge = badge
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(key).font(.system(size: NXFont.micro))
                .foregroundStyle(NXColor.textTertiary)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(value).font(.system(size: NXFont.micro, weight: .medium))
                .foregroundStyle(NXColor.text)
                .lineLimit(1)
            NXWiringBadgeView(badge: badge, compact: true)
        }
    }
}
