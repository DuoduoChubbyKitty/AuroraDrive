// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NextMapOverlay.swift — 大地图（点小地图/地图按钮打开）
//
//  窗口内全屏覆盖：顶栏（关闭/搜索/定位）+ 左栏（区域 + 按种类筛选）+ 地图画布。
//
//  ══════════════════════════════════════════════════════════════════════
//  【2026-12-03 换真源】本文件原先画的是**手绘示意**：13 个假圆点 +
//  两条假路线 + 假的「455 点」。现在接的是真实数据：
//    · 底图  = models/map_tiles/*.png（24×24 张 544² 瓦片，拼成 13056²）
//    · 点位  = models/map_locations.json（2860 条）
//    · 分类  = models/map_categories.json（7 组 / 57 类）
//    · 图标  = models/map_icons/*.webp（经 map_icon_map.json 映射）
//    · 路网  = models/route_graph.json（932 条折线）
//  数据层见 `NXMapData.swift` / `NXMapResources.swift`。
//
//  【为什么不能直接复用旧 UI 的 MapDatabase】`AuroraNextUI` 是独立 target，
//  不依赖 `AuroraDrive`（Package.swift:98-104）。详见 NXMapData.swift 文件头。
//
//  【视觉红线】配色/圆角/阴影/字号全部取自 `NextTheme.swift` 的既有 token，
//  本文件不得引入新色值与新的圆角常量 —— 地图内容可以变，风格不能变。
//  ══════════════════════════════════════════════════════════════════════

import SwiftUI
import CoreGraphics

struct NXMapOverlay: View {
    @Bindable var model: NXModel
    let onClose: () -> Void

    /// 地图数据（进程内单例，只读 models/）
    @State private var store = NXMapStore.shared
    /// 路网数据
    @State private var roads = NXMapRoadStore.shared

    // ── 视口状态（地图像素空间，13056×13056）──
    /// 视口中心 X
    @State private var centerX: Double = 0
    /// 视口中心 Y
    @State private var centerY: Double = 0
    /// 视口边长（地图像素）
    @State private var spanPx: Double = 0
    /// 拖动起点（用 .gesture 的增量，不用 offset，保证与底图同一套几何）
    @State private var dragStart: CGPoint?
    @State private var waitingForFirstFix = true

    // ── 筛选状态 ──
    /// 已启用（显示中）的组 id
    @State private var enabledGroups: Set<String> = []
    /// 搜索词
    @State private var searchText = ""
    /// 当前区域（nil / 「全地图」= 不过滤）
    @State private var district: String? = nil

    /// 已初始化视口（避免每帧重算默认值把用户拖动覆盖掉）
    @State private var viewportReady = false

    // ── 底图调色（必须与旧 UI 同参，否则地图读不出来）──
    //
    /// 底图亮度偏移 + 对比度，合起来近似 **gamma 0.70**。
    ///
    /// 【为什么必须有】`models/bigworldmap-13056.jpg` 本体极暗：实测均值
    /// 11.4/255、88.8% 像素 < 20，而画布底色亮度约 7.8 —— 图底同值，
    /// 陆地/海岸/城区网格全部读不出来，整块画布看起来像"什么都没有"。
    /// 旧 UI 已在 `MapTileImage`（MissionConsole.swift:3047-3062）用这对参数
    /// 修过同一个问题，并把判据写成「海陆是否分得开」。这里**沿用同一对数值**，
    /// 不另调一套 —— 两套调色会让新旧地图观感不一致。
    ///
    /// 为什么不改成单纯提亮：`brightness +0.10` 会把海一起抬到 37，
    /// 水陆区分消失（见 MissionConsole.swift:3064-3078 的离线实测）。
    private static let baseMapBrightness: Double = 0.16
    private static let baseMapContrast: Double = 1.286

    private static var diagCount = 0

    /// 打一次地图渲染诊断，供验收核对「点位数量」。
    ///
    /// 关键一项是 `clusterSum`：聚团成员数之和。它必须等于 `filtered`——
    /// 若不等，说明有点位在聚类里被丢了（这正是验收要排除的情况）。
    @MainActor
    @discardableResult
    private static func diagOnce(total: Int, filtered: Int, inViewport: Int,
                                 clusters: Int, clusterSum: @autoclosure () -> Int,
                                 spanPx: Double, viewWidth: Double) -> Int {
        guard diagCount < 4 else { return 0 }
        diagCount += 1
        NSLog("[NXMAP-DIAG] 总点位=%d 筛选后=%d 视口内=%d 聚团=%d 聚团成员合计=%d span=%.0fpx 画布宽=%.0fpt %@ %@",
              total, filtered, inViewport, clusters, clusterSum(), spanPx, viewWidth,
              NXMapTileStore.shared.metricsLine as NSString,
              NXMapIconStore.shared.metricsLine as NSString)
        return 1
    }

    /// ══════════════════════════════════════════════════════════════════════
    /// 为什么要在 init 里落视口
    /// ══════════════════════════════════════════════════════════════════════
    /// `ImageRenderer` **不触发 `onAppear`**（MapLayers.swift:509 有同样记录）。
    /// 离屏出图时若只靠 onAppear 初始化视口，`spanPx` 恒为 0 → 画布整块空白，
    /// 截图就变成「没有点位」的假失败。
    /// 真机路径不受影响：数据未就绪时这里什么也不做，仍由 onAppear 接管。
    init(model: NXModel, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
        if NXMapStore.shared.isReady {
            let c = NXMapStore.shared.dataCenter
            _centerX = State(initialValue: c.x)
            _centerY = State(initialValue: c.y)
            _spanPx = State(initialValue: Self.defaultSpanPx)
            _viewportReady = State(initialValue: true)
            let defaults = NXMapStore.shared.groups.filter(\.defaultOn).map(\.id)
            _enabledGroups = State(initialValue: Set(defaults))
        }
    }

    // MARK: - 默认视口

    /// 默认视野（地图像素）。与旧 UI 默认 1200m 同量级：
    /// 1200m × (13056px / 7963.6m) ≈ 1967px。
    ///
    /// ⚠️ 缩放（滚轮/手势）与 120m~整图 的范围尚未接线：当前只有拖动平移。
    /// 这是**已知缺口**，不是遗漏 —— 聚类本身已按 `spanPx` 参数化
    /// （`NXMapClusterer`），接缩放时只改视口值即可，不需要动聚类算法。
    private static let defaultSpanPx: Double = 1967

    var body: some View {
        let filtered = filteredPoints
        VStack(spacing: 0) {
            topBar(count: filtered.count)
            // 左栏宽度随窗口自适应（2026-12-03 lead 批准修缺陷 1+3）：
            // 1280 宽时仍是 232pt（与改动前**逐像素一致**），窄窗口按 20% 收窄，
            // 下限 186pt（再窄两列网格会挤不下「新赫兰德 / 455 点」）。
            // 为什么用 GeometryReader 而不是 containerRelativeFrame：后者在
            // HStack 里的"容器"语义不确定（可能是 HStack 自身，造成循环约束）；
            // GeometryReader 拿到的就是这一行的确定尺寸，行为可预测。
            GeometryReader { geo in
                let leftWidth = Self.sidebarWidth(for: geo.size.width)
                HStack(spacing: 0) {
                    filterBar(width: leftWidth)
                    canvas(points: filtered)
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .background(Color(red: 0.04, green: 0.035, blue: 0.07))
        .onAppear {
            // 异步加载（真机路径）：数据到位后 isReady 翻转，视图自动重算
            store.ensureLoaded()
            roads.ensureLoaded()
        }
    }

    // MARK: - 派生数据

    /// 当前筛选后的点位（**先过滤再聚类**，否则团的 count 会骗人）
    private var filteredPoints: [NXMapPoint] {
        var base = store.points(inDistrict: district, enabledGroups: enabledGroups)
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return base }
        base = base.filter {
            $0.name.localizedCaseInsensitiveContains(q)
                || $0.groupLabel.localizedCaseInsensitiveContains(q)
                || $0.district.localizedCaseInsensitiveContains(q)
        }
        return base
    }

    // MARK: - 顶栏

    private func topBar(count: Int) -> some View {
        HStack(spacing: 7) {
            Button(action: onClose) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(.system(size: 10, weight: .bold))
                    Text("关闭").font(.system(size: NXFont.micro, weight: .medium))
                }
                .foregroundStyle(NXColor.text)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .nxGlassChip()
            }
            .buttonStyle(.plain)

            NXChip(text: "地图")

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10)).foregroundStyle(NXColor.textTertiary)
                TextField("搜索地点 / 传送点 / 目标", text: $searchText)
                    .textFieldStyle(.plain).font(.system(size: NXFont.micro))
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(maxWidth: 280)
            .background(RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.28)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(NXColor.hairline, lineWidth: 1))

            Spacer()

            // 数据状态：加载中 / 就绪 / 失败，三态都要如实显示
            if !store.isReady {
                NXChip(text: "加载地图数据…", dot: NXColor.amber)
            } else if let err = store.loadError {
                NXChip(text: "数据异常", dot: NXColor.danger)
                    .help(err)
            } else {
                // 定位状态：真实文案由主 target 经 NXPanelHooks.locateStatusText 注入
                // （nil = 预览程序无数据源，如实显示，不得写「LOCK」冒充已锁定）。
                // 只调用一次 provider：重复调用意味着同帧两次 IPC 读。
                let locateText = NXPanelHooks.shared.locateStatusText?() ?? "定位 · 预览无数据源"
                NXChip(text: locateText,
                       dot: locateText.contains("已锁定") ? NXColor.ok : NXColor.textTertiary)
            }
            NXChip(text: "\(district ?? "全地图") · \(count) 点")
        }
        .padding(.horizontal, 12)
        .frame(height: 50)
        .background(Color.white.opacity(0.025))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.09)).frame(height: 1)
        }
    }

    // MARK: - 左栏

    /// 左栏宽度：默认 232pt 不变，窗口变窄时按 20% 收窄，最低 186pt。
    ///
    /// 取值依据（2026-12-03 实测）：980×640 时 232pt 占宽 **23.7%**，地图被挤到
    /// 749pt（70.4% 画面）；按 20% 算得 196pt（占 20.0%），地图宽度 749 → 785pt，
    /// 多出 **36pt（= 72px @2x）**。
    /// 1280×800 时 `1280×0.20 = 256 > 232`，取 min 后仍是 **232pt** ——
    /// 与改动前完全一致，不影响既有基线与视觉。
    private static func sidebarWidth(for totalWidth: CGFloat) -> CGFloat {
        min(232, max(186, totalWidth * 0.20))
    }

    private func filterBar(width: CGFloat) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("选择区域")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(NXColor.textTertiary)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    regionButton(name: "全地图", points: store.points.count)
                    ForEach(store.districtNames, id: \.self) { name in
                        regionButton(name: name, points: store.points(inDistrict: name).count)
                    }
                }

                Text("按种类筛选")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(NXColor.textTertiary)
                    .padding(.top, 3)

                if !store.isReady {
                    Text("数据加载中…")
                        .font(.system(size: NXFont.micro))
                        .foregroundStyle(NXColor.textTertiary)
                } else {
                    ForEach(store.groups) { g in
                        groupRow(g)
                    }
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 12)
        }
        // 可见滚动提示（2026-12-03 lead 批准修缺陷 2）：
        // ① 强制显示系统滚动条 —— 小窗口下 7 个语义组会溢出，没提示用户会
        //    以为下面没内容；② 底部加一层 26pt 渐隐（渐到面板底色，不引入新色），
        //    让"还有内容"在视觉上可感知。
        // 注意：`ImageRenderer` 不绘制 ScrollView 内容（MapWindow.swift:536 已记录），
        // 所以离屏截图里看不到列表与滚动条，这不是缺陷。
        .scrollIndicators(.visible, axes: .vertical)
        .overlay(alignment: .bottom) {
            LinearGradient(colors: [.clear, Color(red: 0.04, green: 0.035, blue: 0.07)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 26)
                .allowsHitTesting(false)
        }
        .frame(width: width)
        .background(Color.white.opacity(0.02))
        .overlay(alignment: .trailing) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1)
        }
    }

    private func regionButton(name: String, points: Int) -> some View {
        let isSelected = (district ?? "全地图") == name
        return Button {
            district = (name == "全地图") ? nil : name
            model.region = name
            model.selectedRegion = name
            waitingForFirstFix = district == nil
            if district == nil {
                centerX = store.dataCenter.x
                centerY = store.dataCenter.y
                centerOnFirstFix()
            } else {
                let local = store.points(inDistrict: name)
                guard !local.isEmpty else { return }
                centerX = local.reduce(0) { $0 + $1.mapX } / Double(local.count)
                centerY = local.reduce(0) { $0 + $1.mapY } / Double(local.count)
            }
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.system(size: NXFont.micro, weight: .medium))
                Text("\(points) 点").font(.system(size: 9.5))
                    .foregroundStyle(NXColor.textTertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 7)
                .fill(isSelected
                      ? NXColor.accent.opacity(0.14) : Color.white.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 7)
                .strokeBorder(isSelected ? NXColor.accent : .clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .foregroundStyle(NXColor.text)
    }

    /// 一个语义组（真实 7 组，含空组原因）
    private func groupRow(_ g: NXMapGroup) -> some View {
        let isOn = enabledGroups.contains(g.id)
        let isEmpty = g.count == 0
        return Button {
            guard !isEmpty else { return }   // 空组不可点，但必须可见 + 带原因
            if isOn { enabledGroups.remove(g.id) } else { enabledGroups.insert(g.id) }
        } label: {
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(isOn ? g.color : g.color.opacity(0.25))
                    .frame(width: 11, height: 11)
                    .overlay {
                        if isOn {
                            Image(systemName: "checkmark")
                                .font(.system(size: 7, weight: .black))
                                .foregroundStyle(NXColor.space0)
                        }
                    }
                VStack(alignment: .leading, spacing: 0) {
                    Text("\(g.label) \(g.count)")
                        .font(.system(size: NXFont.micro))
                        .foregroundStyle(isEmpty ? NXColor.textTertiary : NXColor.textSecondary)
                    if let reason = g.emptyReason {
                        Text(reason)
                            .font(.system(size: 9))
                            .foregroundStyle(NXColor.textTertiary)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(g.emptyReason ?? "\(g.label) · \(g.count) 点")
    }

    // MARK: - 画布

    private func canvas(points: [NXMapPoint]) -> some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let center = CGPoint(x: centerX, y: centerY)

            ZStack {
                // 底色：数据未就绪时也有稳定背景，不闪黑
                Color(red: 0.03, green: 0.04, blue: 0.08)

                if store.isReady, let view = NXMapViewport(center: center, size: geo.size, span: spanPx) {
                    tileLayer(view)
                    roadLayer(view)
                    markerLayer(view, points: points)
                    NXMapPositionLayer(viewport: view)
                }

                legendOverlay

                if !store.isReady {
                    loadingOverlay
                } else if let err = store.loadError {
                    errorOverlay(err)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .gesture(dragGesture(w: w, h: h))
            .onChange(of: store.isReady, initial: true) { _, ready in
                if ready {
                    seedViewportIfNeeded()
                    centerOnFirstFix()
                }
            }
            .onChange(of: waitingForFirstFix && NXMiniMapPlayer.shared.position != nil) { _, available in
                if available { centerOnFirstFix() }
            }
        }
    }

    private func centerOnFirstFix() {
        guard waitingForFirstFix, viewportReady, let p = NXMiniMapPlayer.shared.position else { return }
        centerX = p.x
        centerY = p.y
        waitingForFirstFix = false
    }

    /// 首次数据就绪后把视口放到点位分布中心（否则开图可能落在空白角落）
    private func seedViewportIfNeeded() {
        guard !viewportReady, store.isReady else { return }
        viewportReady = true
        centerX = store.dataCenter.x
        centerY = store.dataCenter.y
        spanPx = Self.defaultSpanPx
        if enabledGroups.isEmpty {
            enabledGroups = Set(store.groups.filter(\.defaultOn).map(\.id))
        }
    }

    // ── 底图瓦片 ──

    /// 按视口只取覆盖到的瓦片（24×24 网格），避免解码整张 13056²（≈650MB）。
    private func tileLayer(_ view: NXMapViewport) -> some View {
        let rect = view.visibleRect
        let tile = NXMapTileStore.tileSide
        let xRange = view.tileRange(rect.minX, rect.maxX)
        let yRange = view.tileRange(rect.minY, rect.maxY)
        let tileScreen = tile * view.scale

        return ZStack {
            ForEach(yRange, id: \.self) { ty in
                ForEach(xRange, id: \.self) { tx in
                    if let cg = NXMapTileStore.shared.image(tileX: tx, tileY: ty) {
                        let center = CGPoint(x: (Double(tx) + 0.5) * tile, y: (Double(ty) + 0.5) * tile)
                        Image(decorative: cg, scale: 1)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: tileScreen, height: tileScreen)
                            .brightness(Self.baseMapBrightness)
                            .contrast(Self.baseMapContrast)
                            .position(view.project(center))
                    }
                }
            }
        }
    }

    // ── 路网 ──

    private func roadLayer(_ view: NXMapViewport) -> some View {
        let visible = roads.visible(in: view.visibleRect)

        return Canvas { ctx, _ in
            guard !visible.isEmpty else { return }
            var path = Path()
            for line in visible {
                guard let first = line.points.first else { continue }
                path.move(to: view.project(first))
                for p in line.points.dropFirst() {
                    path.addLine(to: view.project(p))
                }
            }
            // 极光青玉：与 NXColor.accent 同色，低不透明度作为"地面"
            ctx.stroke(path, with: .color(NXColor.accent.opacity(0.16)),
                       style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
        }
        .allowsHitTesting(false)
    }

    // ── 点位（聚类）──

    private func markerLayer(_ view: NXMapViewport, points: [NXMapPoint]) -> some View {
        let colors = store.groupColors
        let side = spanPx * view.scale

        // ══════════════════════════════════════════════════════════════════
        // 先裁视口、再聚类（对齐旧实现 `MapDatabase.markersInViewAll`）
        // ══════════════════════════════════════════════════════════════════
        // 旧实现是「取视野内全部标记 → 聚类」，本文件初版误把**整张图的
        // 2763 个点**全丢进聚类，再在 Canvas 里靠 `guard x >= -40` 丢掉视口外的。
        // 后果：① 每次重绘白算约 2000 个用不到的点；
        //       ② 跨视口边界的格子会把**看不见的点**算进聚团数字
        //          （用户看到「+9」点开却只有 3 个 —— 数字骗人）。
        let visiblePoints = points.filter {
            view.visibleRect.contains(CGPoint(x: $0.mapX, y: $0.mapY))
        }
        let clusters = NXMapClusterer.cluster(visiblePoints,
                                              spanPx: spanPx,
                                              viewWidth: side)

        // 诊断（每进程前 4 次）：验收要的「点位数量证据」直接从这里取。
        // `clusterSum` 必须等于 `inViewport` —— 不等就说明聚类丢点了。
        let _ = Self.diagOnce(total: store.points.count,
                              filtered: points.count,
                              inViewport: visiblePoints.count,
                              clusters: clusters.count,
                              clusterSum: clusters.reduce(0) { $0 + $1.count },
                              spanPx: spanPx,
                              viewWidth: side)

        return Canvas { ctx, _ in
            for c in clusters {
                let pt = view.project(CGPoint(x: c.centerX, y: c.centerY))
                let x = pt.x, y = pt.y
                let color = colors[c.representative.group] ?? NXColor.accent

                if c.isCluster {
                    // 聚团：实心圆 + 数量。半径随数量对数增长，避免大团糊成一片
                    let r = 9.0 + min(8.0, log2(Double(c.count) + 1) * 2.2)
                    let rect = CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)
                    ctx.fill(Path(ellipseIn: rect), with: .color(color.opacity(0.22)))
                    ctx.stroke(Path(ellipseIn: rect),
                               with: .color(color.opacity(0.85)), lineWidth: 1.5)
                    let text = Text("\(c.count)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(NXColor.text)
                    ctx.draw(text, at: CGPoint(x: x, y: y), anchor: .center)
                } else {
                    // 单点：优先真图标（models/map_icons/*.webp），缺图回落圆点
                    let r = 9.0
                    let rect = CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)
                    if let icon = NXMapIconStore.shared.image(iconName: c.representative.iconName) {
                        ctx.draw(Image(decorative: icon, scale: 1), in: rect)
                    } else {
                        ctx.fill(Path(ellipseIn: rect.insetBy(dx: r * 0.45, dy: r * 0.45)),
                                 with: .color(color))
                        ctx.stroke(Path(ellipseIn: rect),
                                   with: .color(color.opacity(0.55)), lineWidth: 1)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    // ── 图例 / 坐标 ──

    private var legendOverlay: some View {
        VStack {
            Spacer()
            HStack(alignment: .bottom) {
                HStack(spacing: 5) {
                    if store.isReady {
                        ForEach(store.groups.filter { $0.count > 0 }.prefix(4)) { g in
                            NXChip(text: "● \(g.label)")
                        }
                    } else {
                        NXChip(text: "● 加载中")
                    }
                }
                Spacer()
                Text(String(format: "X %.1f · Y %.1f · 视野 %.0f m",
                            centerX, centerY, spanPx / (13056.0 / 7963.6)))
                    .font(NXFont.mono(10))
                    .foregroundStyle(NXColor.textTertiary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.45)))
            }
        }
        .padding(11)
        .allowsHitTesting(false)
    }

    private var loadingOverlay: some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.small).tint(NXColor.accent)
            Text("正在加载地图数据…")
                .font(.system(size: NXFont.micro))
                .foregroundStyle(NXColor.textSecondary)
        }
    }

    private func errorOverlay(_ msg: String) -> some View {
        VStack {
            Spacer()
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(NXColor.danger)
                Text(msg)
                    .font(.system(size: NXFont.micro))
                    .foregroundStyle(NXColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(.black.opacity(0.65)))
            .padding(.bottom, 38)
            Spacer()
        }
    }

    // ── 手势 ──

    private func dragGesture(w: CGFloat, h: CGFloat) -> some Gesture {
        let side = max(w, h)
        return DragGesture(minimumDistance: 1)
            .onChanged { value in
                guard spanPx > 0, side > 0 else { return }
                let k = side / CGFloat(spanPx)
                let start = dragStart ?? CGPoint(x: centerX, y: centerY)
                if dragStart == nil {
                    dragStart = start
                    waitingForFirstFix = false
                }
                // 手指右移 = 地图右移 = 视口中心左移
                let nx = start.x - Double(value.translation.width / k)
                let ny = start.y - Double(value.translation.height / k)
                // 夹进地图范围，避免拖到无限远处一片空白
                centerX = min(13056, max(0, nx))
                centerY = min(13056, max(0, ny))
            }
            .onEnded { _ in dragStart = nil }
    }
}

/// Position updates need not re-filter or re-cluster the whole map.
struct NXMapPositionLayer: View {
    let viewport: NXMapViewport

    var body: some View {
        let player = NXMiniMapPlayer.shared
        if let point = player.position, viewport.visibleRect.contains(point) {
            let color = player.isStale ? NXColor.amber : NXColor.accent
            ZStack {
                Circle().fill(color.opacity(0.18)).frame(width: 26, height: 26)
                Circle().fill(color).frame(width: 9, height: 9)
                    .overlay(Circle().stroke(NXColor.space0.opacity(0.50), lineWidth: 1.5))
            }
            .position(viewport.project(point))
            .allowsHitTesting(false)
        }
    }
}
