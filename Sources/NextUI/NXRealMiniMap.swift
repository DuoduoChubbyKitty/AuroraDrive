// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NXRealMiniMap.swift — Hub 首页的「实时定位局部地图」小地图
//
//  【2026-12-04 重做】旧版画的是整张 13056 全域缩略（2860 点位 + 932 路网），
//  用户强烈反对：小窗口里看大地图 = 让用户在大脑里遍历全图找自己的位置。
//  现在改成**游戏小地图式局部视图**：
//    · 以**玩家当前位置**为中心，只画附近半径内的路网 / 点位
//    · 中心有醒目的「我在这里」标记（圆点 + 光晕，heading 可用时画方向箭头）
//    · 玩家移动时视口跟着平移（视口中心 = 玩家坐标，自动随数据源刷新）
//    · 拿不到定位时**如实显示「等待定位」**，绝不用假坐标假装在某个位置
//
//  【定位数据从哪来】bridge-impl 正在设计 `/aurora_locate_v1` 纯 C 定位通道。
//  设计批下来后，由 bridge 把每帧定位写进 `NXMiniMapPlayer.shared.position`
//  （13056 地图像素空间）与可选的 `heading`（弧度）。本组件**不自造坐标**：
//  没有注入源时 `position == nil` → 显示「等待定位」。
//
//  【为什么要瓦片底图】用户明确要求「底图也给我放进去」「底图没显示出来」。
//  仓库里有真素材：`models/map_tiles/{x}_{y}.png`（24×24 张 544²，恰好拼成
//  13056）。原实现刻意省掉底图，理由是「小地图只有百余 pt，解码吃亏」——
//  但视野缩到 450px 后，**只需要 1-2 张瓦片**（450/544 < 1，跨 2×2 最多），
//  解码成本几乎为零，这个理由不再成立。
//  旧 UI 的小地图就是画底图的（MissionConsole.swift:1964 `MiniMapCanvas` →
//  `MapTileImage(centerMapX:centerMapY:spanMeters:)`），新 UI 属于漏画。
//
//  【坐标框架】统一用 13056 地图像素空间（与点位 / 路网 / 大地图同一套，见
//  NXMapData.swift 文件头的坐标系契约）。局部视口 = 以玩家为中心的
//  `localSpanPx` 见方地图像素，玩家恒在视口中心（游戏小地图的标准做法）。

import SwiftUI
import CoreGraphics
// 显式导入：`@Observable` 宏来自 Observation，cos/sin(Double) 来自 Foundation/Darwin。
// 虽然 SwiftUI 会转导出，但显式依赖更稳，也避免换 SDK 后隐式转导出变化导致编译失败。
import Observation
import Foundation

// ============================================================================
// MARK: - 玩家位置注入点（bridge 接 /aurora_locate_v1 后写入）
// ============================================================================

/// 玩家当前位置（13056 地图像素空间）的**唯一状态源**。
///
/// 桥接层（`AuroraDrive` 的 bridge）每帧读到定位后写：
///   `NXMiniMapPlayer.shared.position = CGPoint(x: mapX, y: mapY)`
///   （可选）`NXMiniMapPlayer.shared.heading = 弧度`
/// `position == nil` 表示尚未定位 —— 小地图显示「等待定位」，**不得**注入
/// 任何猜测坐标。`@Observable` 保证 position 变化时 Hub 的小地图自动重绘。
@MainActor
@Observable
public final class NXMiniMapPlayer {
    public static let shared = NXMiniMapPlayer()
    private init() {}

    /// 玩家当前位置（13056 地图像素）。nil = 未定位。
    public var position: CGPoint?
    public internal(set) var isStale = false
    /// 朝向（弧度，屏幕坐标：0 = 指向右，正值顺时针即屏幕向下）。
    /// nil = 未知朝向（画圆点不画箭头）。
    public var heading: Double?
}

// ============================================================================
// MARK: - 局部小地图
// ============================================================================

struct NXRealMiniMap: View {
    @State private var store = NXMapStore.shared
    /// 玩家位置状态（共享 @Observable）。在 body 里读 `player.position` 会自动
    /// 注册观察 → 玩家移动时视口跟着平移。
    @State private var player = NXMiniMapPlayer.shared

    /// 局部视口边长（地图像素，13056 空间）。
    ///
    /// 局部视口边长（地图像素，13056 空间）。
    ///
    /// **450px ≈ 275 米**（1px ≈ 0.61m）。推导（用户明确要求「放大内容、看得更近」）：
    ///   用户原话「本来能显示 100 条道路，给它缩成只能显示 25 条」——
    ///   道路在平面均匀分布时，视野内条数与**面积**成正比；
    ///   条数 100→25 即面积 1/4，故边长（span）1/2：900 × 1/2 = **450**。
    ///   132pt 画布上 1 像素 ≈ 2 米，一栋房子/一个路口在屏上 20-50px，能看清脚下。
    ///
    /// ⚠️ 曾误取 1800-2600（看得更远、道路更多更小），方向与用户诉求相反，已纠正。
    /// 若实际看着偏挤/偏空，在 400-520 区间微调；**不要**跳回 900 以上。
    private static let localSpanPx: Double = 450

    var body: some View {
        ZStack {
            Color(red: 0.03, green: 0.04, blue: 0.07)
            if let pos = player.position, NXMapViewport.contains(x: pos.x, y: pos.y) {
                localView(center: pos)
            } else {
                waitingForFix
            }
        }
        .onAppear {
            NXMapRoadStore.shared.ensureLoaded()
            store.ensureLoaded()
        }
        // 尺寸完全交给父容器（NextHubView 决定 88 / 132 / 140 pt），本组件不写死。
        // 离屏 ImageRenderer（--shot）不触发 onAppear：preview 需先 NXMapPreload.run()；
        // 未预载时如实显示骨架占位，不伪造地图。
    }

    // MARK: - 已定位：局部视图

    private func localView(center: CGPoint) -> some View {
        // Register dependencies while building the view, before Canvas draws.
        let roads = NXMapRoadStore.shared.polylines
        let points = store.points
        let groupColors = store.groupColors
        let heading = player.heading
        let markerColor = player.isStale ? NXColor.amber : NXColor.accent
        let ready = store.isReady
        return Canvas { ctx, size in
            guard let view = NXMapViewport(center: center, size: size, span: Self.localSpanPx) else { return }
            let viewRect = view.visibleRect

            // ══════════════════════════════════════════════════════════════
            // ── 底图瓦片（最下层）：models/map_tiles/{x}_{y}.png ──
            // ══════════════════════════════════════════════════════════════
            // span=450 时 450/544 < 1，视野最多跨 2×2 张（含边界余量 3×3），
            // 不会碰全量 24×24。缺片跳过（留底色），不伪造。
            // 调色对齐大地图 `NextMapOverlay.swift`：brightness 0.16 / contrast 1.286
            // （≈gamma 0.70）——「先照大地图参数，看着太暗再由 root lead 定」。
            let tileSide = NXMapTileStore.tileSide          // 544
            let xs = view.tileRange(viewRect.minX, viewRect.maxX)
            let ys = view.tileRange(viewRect.minY, viewRect.maxY)
            if ready, !xs.isEmpty, !ys.isEmpty {
                // 整层一次施加滤镜（brightness 0.16 / contrast 1.286，对齐大地图）。
                // 为什么包一层 drawLayer 而不是逐张瓦片加滤镜：
                //   ① 滤镜只作用于 drawLayer 内的绘制内容，这是 GraphicsContext
                //      施加滤镜的唯一方式（直接对已画完的内容加滤镜不可行）；
                //   ② 包整层只加一次，比每张瓦片各加一次省；
                //   ③ brightness/contrast 是逐像素函数，相邻瓦片在同一边界上
                //      像素值相同 → 变换后仍相同，不会出接缝。
                ctx.drawLayer { layer in
                    layer.addFilter(.brightness(0.16))
                    layer.addFilter(.contrast(1.286))
                    for ty in ys {
                        for tx in xs {
                            guard let cg = NXMapTileStore.shared.image(tileX: tx, tileY: ty) else {
                                continue   // 缺片留底色，不伪造
                            }
                            // 瓦片左上角在地图像素空间的位置 → 画布坐标
                            let tileLeft = Double(tx) * tileSide
                            let tileTop = Double(ty) * tileSide
                            let origin = view.project(CGPoint(x: tileLeft, y: tileTop))
                            let side = tileSide * view.scale
                            let rect = CGRect(origin: origin, size: CGSize(width: side, height: side))
                            layer.draw(Image(decorative: cg, scale: 1), in: rect)
                        }
                    }
                }
            }

            // ── 路网（只画视口内）：白细线当"地面" ──
            if !roads.isEmpty {
                var path = Path()
                for line in roads where line.box.intersects(viewRect) {
                    guard let first = line.points.first else { continue }
                    path.move(to: view.project(first))
                    for p in line.points.dropFirst() {
                        path.addLine(to: view.project(p))
                    }
                }
                ctx.stroke(path, with: .color(Color.white.opacity(0.16)),
                           style: StrokeStyle(lineWidth: 0.8, lineCap: .round, lineJoin: .round))
            }

            // ── 点位（只画视口内的附近点，组色来自 map_categories.json）──
            let r: CGFloat = 2.4
            for p in points {
                let mapPoint = CGPoint(x: p.mapX, y: p.mapY)
                guard viewRect.contains(mapPoint) else { continue }
                let pt = view.project(mapPoint)
                let color = groupColors[p.group] ?? NXColor.accent
                let rect = CGRect(x: pt.x - r, y: pt.y - r,
                                  width: r * 2, height: r * 2)
                ctx.fill(Path(ellipseIn: rect), with: .color(color.opacity(0.95)))
                ctx.stroke(Path(ellipseIn: rect), with: .color(.black.opacity(0.35)),
                           lineWidth: 0.5)
            }

            // ── 「我在这里」：恒在视口中心（玩家即中心）──
            let centerPt = CGPoint(x: size.width / 2, y: size.height / 2)
            // 光晕
            ctx.fill(Path(ellipseIn: CGRect(x: centerPt.x - 8, y: centerPt.y - 8,
                                            width: 16, height: 16)),
                     with: .color(markerColor.opacity(0.18)))
            // 朝向箭头（heading 已知时）或圆点（未知）
            if let heading, heading.isFinite {
                var tri = Path()
                // 显式用 Double 做三角运算再转 CGFloat：避免 CGFloat×Double 混算
                // 依赖隐式转换（SE-0307），类型推导更稳。
                let R: Double = 7
                let cxd = Double(centerPt.x), cyd = Double(centerPt.y)
                let a0 = heading - .pi / 7, a1 = heading + .pi / 7
                tri.move(to: CGPoint(x: cxd + R * cos(a0), y: cyd + R * sin(a0)))
                tri.addLine(to: CGPoint(x: cxd, y: cyd))
                tri.addLine(to: CGPoint(x: cxd + R * cos(a1), y: cyd + R * sin(a1)))
                tri.closeSubpath()
                ctx.fill(tri, with: .color(markerColor))
                ctx.stroke(tri, with: .color(NXColor.space0.opacity(0.6)), lineWidth: 0.8)
            } else {
                ctx.fill(Path(ellipseIn: CGRect(x: centerPt.x - 3.5, y: centerPt.y - 3.5,
                                                width: 7, height: 7)),
                         with: .color(markerColor))
                ctx.stroke(Path(ellipseIn: CGRect(x: centerPt.x - 5.5, y: centerPt.y - 5.5,
                                                  width: 11, height: 11)),
                           with: .color(markerColor.opacity(0.5)), lineWidth: 1)
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: - 未定位：按通道状态如实分三态（零伪造状态）

    /// 通道状态源（`@Observable`，`AuroraDriveApp.swift:148` 启动它）。
    /// 读 `state` 会在 body 里注册观察 → 通道状态变化时文案自动更新。
    @State private var locateRuntime = NXLocateRuntime.shared

    /// 主文案：区分「通道没通」和「通道通了但没定位数据」。
    ///
    /// 【为什么必须分】用户原话：游戏没打开时网络定位本来就没有数据，
    /// 此时若一律写「定位通道未接入」，会把"通道正常、只是暂时没 fix"
    /// 误报成"功能没接"——违反项目零伪造状态红线。
    ///
    /// 判据（`NXChannelState`，AnomalyShm.swift:73-86）：
    ///   · unavailable / gone / incompatible → 通道不存在 / 已断 / 协议不符
    ///     = 真的没接上 → 「定位通道未接入」
    ///   · waiting / ready / stale / invalidFrame → 写端活着（或曾有数据），
    ///     只是当前没有有效定位 → 「等待网络定位」
    private var waitingTitle: String {
        switch locateRuntime.state {
        case .unavailable, .gone, .incompatible:
            return "定位未启动"
        case .waiting, .ready, .stale, .dataStale, .invalidFrame, .initFailed:
            return "正在连接"
        }
    }

    /// 副文案：把具体状态说清楚（同样小字号灰字，不占额外布局）。
    private var waitingDetail: String {
        switch locateRuntime.state {
        case .unavailable:
            return "游戏未启动"
        case .gone:
            return "连接已断开"
        case .incompatible:
            return "版本不兼容"
        case .waiting:
            return "正在连接，等待定位数据"
        case .initFailed:
            return "定位通道初始化失败"
        case .ready:
            return "已连接，暂无有效定位"
        case .stale, .dataStale:
            return "定位数据已过期，等待更新"
        case .invalidFrame:
            return "数据无效，正在重试"
        }
    }

    private var waitingForFix: some View {
        VStack(spacing: 4) {
            Image(systemName: "location.slash")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(NXColor.textTertiary)
            Text(waitingTitle)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(NXColor.textSecondary)
            Text(waitingDetail)
                .font(.system(size: 8.5))
                .foregroundStyle(NXColor.textTertiary)
        }
    }
}
