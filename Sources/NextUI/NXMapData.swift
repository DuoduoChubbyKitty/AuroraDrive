// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NXMapData.swift — 新 UI 的地图数据层（只读消费 models/ 资源）
//
//  【为什么新 UI 不能直接 import MapDatabase】
//  `AuroraNextUI` 是独立 target（Package.swift:98-104），依赖只有它自己，
//  不依赖 `AuroraDrive`。这是刻意的边界：新 UI 不许把驾驶/定位/训练整条线
//  拖进预览进程。所以这里重新实现「读同一批只读资源」的最小数据层，
//  而不是把旧 target 的代码复制过来。
//
//  【与旧实现的契约必须逐项对齐】否则会出现「旧地图对、新地图错」这种
//  最难排查的偏差。对齐点在每个常量旁都有出处注释：
//    · 坐标系：`map_locations.json` 的 mapX/mapY **已是 13056 像素**，
//      与 `DriveState.worldToMapPixel` 输出同系（MapWiring.swift:360-377 的
//      `parseLocation` 注释写明「已是地图像素，不再 ×mapPixels」）。
//      故本文件**不做任何坐标变换** —— 做了就是错。
//    · 聚类：52 屏幕像素格 + 格原点世界对齐（MarkerCluster.swift:69-217）。
//    · 图标：`models/map_icons/<name>.webp`，name 取数据里的 basename
//      （MapWiring.swift:379-388）。
//
//  【资源缺失时的行为】不得空白、不得崩溃：`loadState` 会带上失败原因，
//  渲染层据此在画布底部显示一条可见提示 —— 静默空图是最坏的失败。

import AppKit
import CoreGraphics
import Foundation
import SwiftUI

/// Both maps use the long screen edge for the span. Crop the short edge without stretching it.
struct NXMapViewport {
    static let extent = 13056.0
    static func contains(x: Double, y: Double) -> Bool {
        x >= 0 && x < extent && y >= 0 && y < extent
    }

    let scale: CGFloat
    let visibleRect: CGRect

    init?(center: CGPoint, size: CGSize, span: Double) {
        guard center.x.isFinite, center.y.isFinite, size.width > 0, size.height > 0,
              size.width.isFinite, size.height.isFinite, span.isFinite, span > 0 else { return nil }
        scale = max(size.width, size.height) / span
        let w = size.width / scale, h = size.height / scale
        visibleRect = CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h)
    }

    func project(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - visibleRect.minX) * scale, y: (point.y - visibleRect.minY) * scale)
    }

    func tileRange(_ lower: CGFloat, _ upper: CGFloat) -> Range<Int> {
        let side = NXMapTileStore.tileSide
        let lo = Int(floor(min(Self.extent, max(0, lower)) / side))
        let hi = Int(ceil(min(Self.extent, max(0, upper)) / side))
        return lo..<max(lo, hi)
    }
}

// MARK: - 数据模型

/// 一个地图点位（只保留渲染需要的字段）。
///
/// 字段与 `models/map_locations.json` 一一对应，**不做坐标换算**（见文件头）。
struct NXMapPoint: Identifiable {
    let id: String
    let name: String
    /// 地图像素 X（13056 空间，与旧 UI 同一坐标源）
    let mapX: Double
    /// 地图像素 Y（13056 空间）
    let mapY: Double
    /// 细分分类 id（如 `oracle-stone`）
    let category: String
    /// 语义组 id（explore / resource / travel / monster / service / shop / landmark）
    let group: String
    /// 语义组中文名（「传送点」等），直接显示
    let groupLabel: String
    /// 原始 icon basename（不含目录与扩展名）
    let iconName: String?
    /// 所属区域（数据里的 district）
    let district: String
}

/// 一个语义组（7 组，来自 `map_categories.json` 的 groups）
struct NXMapGroup: Identifiable, Hashable {
    let id: String
    let label: String
    let order: Int
    let defaultOn: Bool
    /// 组色（hex 字符串，如 "4CC9FF"）
    let colorHex: String
    let count: Int
    /// 空组原因（`shop` / `landmark` 在本数据集里为真 0，必须显示原因）
    let emptyReason: String?

    var color: Color { NXMapColor.parse(hex: colorHex) }
}

/// 一个细分分类（57 类，来自 `map_categories.json` 的 categories）
struct NXMapCategory: Identifiable, Hashable {
    let id: String
    let label: String
    let group: String
    let groupLabel: String
    let colorHex: String
    let count: Int
    /// `models/map_icons/` 下的文件名（如 `ys.webp`）；nil = 无图标
    let iconFile: String?
}

// MARK: - 颜色解析

enum NXMapColor {
    /// "4CC9FF" / "#4CC9FF" → Color。非法输入回落青玉强调色（不崩、不黑）。
    static func parse(hex: String) -> Color {
        let t = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard let v = UInt32(t, radix: 16) else { return NXColor.accent }
        return Color(red: Double((v >> 16) & 0xFF) / 255.0,
                     green: Double((v >> 8) & 0xFF) / 255.0,
                     blue: Double(v & 0xFF) / 255.0)
    }
}

// MARK: - 聚类

/// 一个聚团（或单个未成团的点）。
///
/// `id` 的构造与旧实现同源：未成团用点位 id；成团用「代表点 id + 成员数」。
/// 不用格子序号 —— 格子序号会随视野平移整体漂移，SwiftUI 会认为所有元素都是新的。
struct NXMapCluster: Identifiable {
    let id: String
    /// 代表点（团内优先级最高者）
    let representative: NXMapPoint
    /// 团内点位总数（含代表点）。1 = 未成团
    let count: Int
    /// 团的形心（地图像素）—— 比代表点位置更能代表整团
    let centerX: Double
    let centerY: Double

    var isCluster: Bool { count > 1 }
}

/// 网格聚类（与 `MarkerCluster.swift` 的 `MarkerClusterer` 同一套规则）。
///
/// 【为什么格边长是「屏幕像素」而不是「地图像素」】
/// 这样屏幕上每个格子的视觉大小恒定（52px），与缩放级别无关。
/// 若用固定地图像素格：放大时格子越来越稀疏（近处该合并的没合并），
/// 缩小时又把整片糊成一坨。
enum NXMapClusterer {
    /// 聚类格边长（屏幕像素）。默认 52，与旧实现 `MarkerCluster.swift:88` 一致。
    static let clusterPx: Double = 52

    /// 代表点优先级：传送点 > 探索度 > 资源 > 商店 > 服务 > 怪物 > 地标。
    /// 与 `MarkerCluster.swift:104-105` 的 `priorityCached` 默认值逐项一致。
    static let priority: [String: Int] = [
        "travel": 0, "explore": 1, "resource": 2,
        "shop": 3, "service": 4, "monster": 5, "landmark": 6
    ]

    /// 网格聚类。
    ///
    /// - Parameters:
    ///   - points: 已按组/分类过滤后的点位（**必须先过滤再聚类**：
    ///     若先聚类再过滤，团的 count 会把被隐藏的点算进去，用户看到 +12
    ///     点开只有 3 个 —— 数字骗人比没数字更糟，见 MarkerCluster.swift:219-231）
    ///   - spanPx: 视野边长（**地图像素**）
    ///   - viewWidth: 视野在屏幕上的宽度（点），决定「屏幕格」的地图像素尺寸
    static func cluster(_ points: [NXMapPoint],
                        spanPx: Double,
                        viewWidth: Double) -> [NXMapCluster] {
        guard !points.isEmpty, spanPx > 0, viewWidth > 1 else { return [] }
        // 52 屏幕 px 对应多少地图像素
        let cell = max(1.0, (clusterPx / viewWidth) * spanPx)

        // 格原点**世界坐标对齐**（不是视野左上角）：拖动时格线钉死在世界里，
        // 团稳定；只有缩放（cell 变）才重划格。旧实现为此刻意改过一次
        // （MarkerCluster.swift:143-164 记录「旧版以视野左上角为原点，拖动时
        // 格线跟着平移，满屏数字在闪」），这里沿用修正后的行为。
        //
        // 键的打包：21 位字段 + 10⁶ 偏移。旧实现实测过「13 位字段会溢出污染
        // 低位」（cell=1 时 gx 可达 13056，+4096 超过 2¹³），故这里同样用
        // 21 位 + 大偏移。
        let cellBits: Int64 = 1 << 21
        let cellBias: Int64 = 1_000_000
        func cellKey(_ x: Double, _ y: Double) -> Int64 {
            let gx = Int64((x / cell).rounded(.down)) + cellBias
            let gy = Int64((y / cell).rounded(.down)) + cellBias
            return gx &* cellBits &+ gy
        }

        var buckets: [Int64: [NXMapPoint]] = [:]
        buckets.reserveCapacity(points.count / 2 + 16)
        for p in points {
            buckets[cellKey(p.mapX, p.mapY), default: []].append(p)
        }

        var out: [NXMapCluster] = []
        out.reserveCapacity(buckets.count)
        for (_, members) in buckets {
            if members.count == 1 {
                let m = members[0]
                out.append(NXMapCluster(id: m.id, representative: m, count: 1,
                                        centerX: m.mapX, centerY: m.mapY))
                continue
            }
            // 选代表：优先级最高；同优先级取离形心最近的（视觉更居中）
            var sx = 0.0, sy = 0.0
            for m in members { sx += m.mapX; sy += m.mapY }
            let cx = sx / Double(members.count), cy = sy / Double(members.count)
            var best = members[0]
            var bestKey = (priority[best.group] ?? 99, Double.infinity)
            for m in members {
                let d = (m.mapX - cx) * (m.mapX - cx) + (m.mapY - cy) * (m.mapY - cy)
                let key = (priority[m.group] ?? 99, d)
                if key < bestKey { bestKey = key; best = m }
            }
            out.append(NXMapCluster(id: "c:\(best.id):\(members.count)",
                                    representative: best, count: members.count,
                                    centerX: cx, centerY: cy))
        }
        // 稳定输出顺序：先按优先级，再按坐标。
        // Dictionary 遍历顺序随机，不排序会导致同一输入每次出图都不同，无法 A/B 比对。
        var keyed: [(rank: Int, y: Double, x: Double, c: NXMapCluster)] = []
        keyed.reserveCapacity(out.count)
        for c in out {
            keyed.append((priority[c.representative.group] ?? 99, c.centerY, c.centerX, c))
        }
        keyed.sort {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            if $0.y != $1.y { return $0.y < $1.y }
            return $0.x < $1.x
        }
        return keyed.map { $0.c }
    }
}

// MARK: - 数据仓库

/// 地图数据的唯一入口。进程内只加载一次。
///
/// 【为什么是 @Observable 单例】地图覆盖层是「打开/关闭」的瞬时视图，
/// 数据加载是异步的；用可观察对象才能在加载完成后驱动视图刷新，
/// 而不是靠 `.onAppear` 里再读一遍静态变量。
@MainActor
@Observable
final class NXMapStore {
    static let shared = NXMapStore()

    // ── 加载状态 ──
    private(set) var isReady = false
    private(set) var loadError: String?
    private(set) var loadMs: Double = 0

    // ── 数据 ──
    private(set) var points: [NXMapPoint] = []
    private(set) var districtNames: [String] = []
    private var byDistrict: [String: [NXMapPoint]] = [:]
    private(set) var groups: [NXMapGroup] = []
    private(set) var groupColors: [String: Color] = [:]
    private(set) var categories: [NXMapCategory] = []
    /// 分类 id → 图标文件名（来自 `map_icon_map.json` 的 map 字段）
    private(set) var iconFiles: [String: String] = [:]

    /// 数据源文件命中的路径（诊断/证据用）
    private(set) var locationsPath: String?
    /// 项目根（瓦片/图标等资源与 json 必须来自同一处）
    private(set) var rootURL: URL?
    /// 全部点位的包围盒（地图像素）—— 初始视野据此居中，避免开图看到空白角落
    private(set) var dataBounds: CGRect = .zero
    /// 点位分布中心（包围盒中心）。数据未就绪时为地图几何中心。
    private(set) var dataCenter: CGPoint = CGPoint(x: 13056 / 2, y: 13056 / 2)

    private var didStart = false

    private init() {}

    /// 幂等异步加载。UI 首次出现时调用。
    func ensureLoaded() {
        if didStart { return }
        didStart = true
        // 读盘 + 解析放后台：`map_locations.json` 有 1MB / 2860 条，
        // 在 SwiftUI body 求值期同步读会卡住窗口构建
        // （旧实现踩过：MapWiring.swift:237-265 记录了主线程读 7.2MB 导致启动卡死）。
        //
        // ⚠️ 项目根必须在**进入后台队列之前**取好：`rootURL` 是 @MainActor 状态，
        // 在 `DispatchQueue.global` 闭包里直接读是跨 actor 访问（Swift 6 会报错）。
        let root = NXMapStore.resolvedRoot
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Self.loadFromDisk(root: root)
            DispatchQueue.main.async { [weak self] in
                self?.apply(result)
            }
        }
    }

    /// 同步加载（**离屏出图专用**）。
    ///
    /// `ImageRenderer` 不触发 `onAppear`，异步加载在出图那一刻可能还没完成，
    /// 结果就是「截图里没有点位」的假失败。与旧实现
    /// `MapDatabase.ensureLoadedSyncLegacy` 是同一个理由、同一套做法。
    func ensureLoadedSync() {
        if isReady { return }
        didStart = true
        apply(Self.loadFromDisk(root: NXMapStore.resolvedRoot))
    }

    private struct LoadResult {
        var points: [NXMapPoint] = []
        var byDistrict: [String: [NXMapPoint]] = [:]
        var groups: [NXMapGroup] = []
        var categories: [NXMapCategory] = []
        var iconFiles: [String: String] = [:]
        var path: String?
        var root: URL?
        var error: String?
        var ms: Double = 0
    }

    private func apply(_ r: LoadResult) {
        points = r.points
        byDistrict = r.byDistrict
        districtNames = r.byDistrict.keys.filter { !$0.isEmpty && $0 != "全地图" }.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        groups = r.groups.sorted { $0.order < $1.order }
        groupColors = Dictionary(groups.map { ($0.id, $0.color) }, uniquingKeysWith: { first, _ in first })
        categories = r.categories
        iconFiles = r.iconFiles
        locationsPath = r.path
        rootURL = r.root
        computeExtent()
        loadError = r.error
        loadMs = r.ms
        isReady = true
        if let e = r.error {
            NSLog("[NXMAP] ✗ %@", e)
        } else {
            NSLog("[NXMAP] 已加载 %@ · %d 点 · %d 组 · %d 类 · %.1fms",
                  r.path ?? "?", r.points.count, r.groups.count, r.categories.count, r.ms)
        }
    }

    /// 计算点位包围盒与中心（只在数据落入后跑一次）。
    private func computeExtent() {
        guard let first = points.first else {
            dataBounds = .zero
            dataCenter = CGPoint(x: 13056 / 2, y: 13056 / 2)
            return
        }
        var minX = first.mapX, maxX = first.mapX
        var minY = first.mapY, maxY = first.mapY
        for p in points {
            if p.mapX < minX { minX = p.mapX }
            if p.mapX > maxX { maxX = p.mapX }
            if p.mapY < minY { minY = p.mapY }
            if p.mapY > maxY { maxY = p.mapY }
        }
        dataBounds = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        dataCenter = CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
    }

    /// 后台线程：纯 I/O + 解析，不触碰任何 UI 状态。
    ///
    /// `nonisolated`：本函数只读盘 + 解析，不读任何实例状态；项目根由调用方
    /// 在进入后台队列前以参数传进来（见 `ensureLoaded`）。
    nonisolated private static func loadFromDisk(root: URL) -> LoadResult {
        let t0 = Date()
        var r = LoadResult()

        // ── map_locations.json ──
        let locationsURL = root.appendingPathComponent("models/map_locations.json")
        guard let data = try? Data(contentsOf: locationsURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = obj["locations"] as? [[String: Any]] else {
            r.error = "未找到或无法解析 models/map_locations.json（期望 \(locationsURL.path)）"
            r.ms = Date().timeIntervalSince(t0) * 1000
            return r
        }

        var pts: [NXMapPoint] = []
        pts.reserveCapacity(raw.count)
        for item in raw {
            guard let mx = (item["mapX"] as? NSNumber)?.doubleValue,
                  let my = (item["mapY"] as? NSNumber)?.doubleValue,
                  NXMapViewport.contains(x: mx, y: my) else { continue }
            let name = (item["name"] as? String) ?? ""
            let category = (item["category"] as? String) ?? "landmark"
            let id = (item["id"] as? String)
                ?? "synth:\(category)#\(name)#\(Int(mx))#\(Int(my))"
            pts.append(NXMapPoint(
                id: id,
                name: name,
                mapX: mx,
                mapY: my,
                category: category,
                group: (item["group"] as? String) ?? "landmark",
                groupLabel: (item["groupLabel"] as? String) ?? "地标",
                iconName: iconBase(item["iconName"] as? String),
                district: (item["district"] as? String) ?? ""
            ))
        }
        r.points = pts
        r.byDistrict = Dictionary(grouping: pts, by: \.district)
        r.path = locationsURL.path
        r.root = root

        // ── map_categories.json（组 + 分类）──
        let categoriesURL = root.appendingPathComponent("models/map_categories.json")
        if let cdata = try? Data(contentsOf: categoriesURL),
           let cobj = try? JSONSerialization.jsonObject(with: cdata) as? [String: Any] {
            if let gs = cobj["groups"] as? [[String: Any]] {
                r.groups = gs.compactMap { g in
                    guard let gid = g["id"] as? String,
                          let label = g["label"] as? String else { return nil }
                    return NXMapGroup(
                        id: gid,
                        label: label,
                        order: (g["order"] as? NSNumber)?.intValue ?? 0,
                        defaultOn: (g["defaultOn"] as? Bool) ?? true,
                        colorHex: (g["color"] as? String) ?? "4CC9FF",
                        count: (g["count"] as? NSNumber)?.intValue ?? 0,
                        emptyReason: g["emptyReason"] as? String
                    )
                }
            }
            if let cs = cobj["categories"] as? [[String: Any]] {
                r.categories = cs.compactMap { c in
                    guard let cid = c["id"] as? String else { return nil }
                    return NXMapCategory(
                        id: cid,
                        label: (c["label"] as? String) ?? cid,
                        group: (c["group"] as? String) ?? "",
                        groupLabel: (c["groupLabel"] as? String) ?? "",
                        colorHex: (c["color"] as? String) ?? "4CC9FF",
                        count: (c["count"] as? NSNumber)?.intValue ?? 0,
                        iconFile: nil
                    )
                }
            }
        } else {
            r.error = (r.error.map { $0 + " / " } ?? "")
                + "models/map_categories.json 缺失（分组与筛选不可用）"
        }

        // ── map_icon_map.json（分类 id → 图标文件名）──
        let iconMapURL = root.appendingPathComponent("models/map_icon_map.json")
        if let idata = try? Data(contentsOf: iconMapURL),
           let iobj = try? JSONSerialization.jsonObject(with: idata) as? [String: Any],
           let map = iobj["map"] as? [String: String] {
            r.iconFiles = map
            // 把图标文件回填到分类上（分类表本身不含 iconFile 字段）
            r.categories = r.categories.map { c in
                NXMapCategory(id: c.id, label: c.label, group: c.group,
                              groupLabel: c.groupLabel, colorHex: c.colorHex,
                              count: c.count, iconFile: map[c.id])
            }
        } else {
            r.error = (r.error.map { $0 + " / " } ?? "")
                + "models/map_icon_map.json 缺失（分类图标不可用，将走颜色兜底）"
        }

        r.ms = Date().timeIntervalSince(t0) * 1000
        return r
    }

    /// icon 原始串 → basename（去目录、去扩展名）。
    /// `".../YH_UI_Taxi_02.webp"` → `"YH_UI_Taxi_02"`。
    /// 与 `MapWiring.swift:383-388` 的 `iconBase` 逐字同规则。
    ///
    /// `nonisolated`：纯字符串处理，被 `nonisolated loadFromDisk` 调用。
    nonisolated private static func iconBase(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let base = raw.split(separator: "/").last.map(String.init) ?? raw
        let noExt = base.split(separator: ".").first.map(String.init) ?? base
        return noExt.isEmpty ? nil : noExt
    }

    /// 定位项目根（与 AuroraPaths.resolveRoot 同一套候选，去掉对 AuroraDrive 的依赖）。
    ///
    /// 候选顺序：
    ///   ① 可执行文件目录逐级上溯（`.build/debug/AuroraNextUIPreview` → 项目根）
    ///   ② 当前工作目录
    /// 项目根解析结果。
    ///
    /// `nonisolated`：可在后台队列读（`URL` 是 `Sendable`，且解析本身是纯文件探测）。
    /// 与 `AuroraPaths.projectRoot()`（Sources/AuroraDrive/Core/AuroraPaths.swift）
    /// 同一套候选顺序，但不能直接用它 —— 那是 AuroraDrive target 的类型，
    /// 新 UI target 不依赖它（见文件头）。候选：可执行文件上溯 → 当前工作目录。
    nonisolated static var resolvedRoot: URL { resolveProjectRoot() }

    /// 定位项目根（纯文件探测，线程安全）。
    nonisolated private static func resolveProjectRoot() -> URL {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            var dir = execDir
            for _ in 0..<8 {
                candidates.append(dir)
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        candidates.append(URL(fileURLWithPath: fm.currentDirectoryPath))
        for c in candidates {
            if fm.fileExists(atPath: c.appendingPathComponent("models/map_locations.json").path)
                || fm.fileExists(atPath: c.appendingPathComponent("Package.swift").path) {
                return c
            }
        }
        return candidates.first ?? URL(fileURLWithPath: fm.currentDirectoryPath)
    }

    // MARK: - 查询

    /// 按区域筛选（`district` 精确匹配；「全地图」/ nil = 不过滤）。
    func points(inDistrict district: String?) -> [NXMapPoint] {
        guard let district, district != "全地图" else { return points }
        return byDistrict[district] ?? []
    }

    /// 按组过滤（**必须在聚类前调用**，理由见 NXMapClusterer.cluster 参数说明）。
    func points(inDistrict district: String?, enabledGroups: Set<String>) -> [NXMapPoint] {
        guard !enabledGroups.isEmpty else { return [] }
        return points(inDistrict: district).filter { enabledGroups.contains($0.group) }
    }
}

// MARK: - 离屏出图预载

/// 离屏出图（`ImageRenderer`）的同步预载入口。
///
/// 【为什么需要】`ImageRenderer` 不触发 `onAppear`，异步加载在渲染那一刻
/// 可能还没落数据 —— 截图会得到「没有点位」的假失败。
/// 与旧实现 `MapDatabase.ensureLoadedSyncLegacy` 是同一个理由。
///
/// 用法：预览器在 `--shot` 前调用一次，之后视图 `init` 就能读到就绪数据
/// （见 `NextMapOverlay.init`）。
///
/// `@MainActor`：被调用的两个 store 都是主 actor 隔离的（它们的 `apply` 会写
/// @Observable 状态，必须在主线程）。预览器本身就在主线程调用，无额外成本。
@MainActor
public enum NXMapPreload {
    public static func run() {
        NXMapStore.shared.ensureLoadedSync()
        NXMapRoadStore.shared.ensureLoadedSync()
    }
}

// MARK: - 底图瓦片

/// 底图瓦片仓库（`models/map_tiles/{x}_{y}.png`，24×24 张 544²）。
///
/// 【为什么不直接用 `models/bigworldmap-13056.jpg`】
/// 那张图解码后是 13056²×4 ≈ **650MB** 位图。直接交给 SwiftUI 每帧重采样
/// 会打满主线程（旧实现 MapLayers.swift 文件头记录了这次事故：
/// 「UI 进程 25-36% CPU 常年不降、WindowServer 44%+、整机发烫」）。
/// 离线切好的 544² PNG 瓦片，运行时只解码视野覆盖到的那几张（单张 1-3ms）。
///
/// 【负缓存】缺片要记住「缺」，否则每帧重试一次失败的读盘。
/// 缺片时该区域留空（不崩、不黑屏），并在诊断计数里可见。
@MainActor
final class NXMapTileStore {
    static let shared = NXMapTileStore()

    /// 瓦片边长（源图像素）。13056 / 544 = 24，整除。
    nonisolated static let tileSide: Double = 544
    /// 网格边长（24×24）
    static let gridSide: Int = 24

    // A full pan can touch all 576 tiles. Keep two viewports plus some drag margin.
    static let capacity = 64
    private var cache: [Int: (image: CGImage, lastUse: UInt64)] = [:]
    private var misses: Set<Int> = []
    private var access: UInt64 = 0
    private var directory: URL?
    private var configured = false

    private(set) var loadedCount = 0
    private(set) var missingCount = 0
    private(set) var renderCount = 0

    private init() {}

    var isReady: Bool {
        ensureConfigured()
        return directory != nil
    }

    private func ensureConfigured() {
        // ⚠️ 先取数据源再置 configured：若首帧数据尚未就绪，
        //    `locationsPath` 还是 nil，此时置 true 会导致**永久**找不到目录
        //    （之后即使数据到位也不会再探测一次）。
        guard !configured else { return }
        guard let locationsPath = NXMapStore.shared.locationsPath else { return }
        // 与 NXMapStore 同一套根探测：瓦片与 json 必须来自同一个 models/
        //
        // ⚠️ 2026-12-03 修正（出图实测抓到的真 bug）：这里原来把**项目根本身**
        //    当成瓦片目录，于是去找 `<项目根>/8_10.png` —— 该文件不存在，
        //    每张瓦片都返回 nil，地图区域 78.34% 的像素退化成画布底色
        //    （实测：地图区域 78.34% 与背景 RGB(7,10,20) 完全同值）。
        //    瓦片真实位置是 `<项目根>/models/map_tiles/`。
        let modelsDir = URL(fileURLWithPath: locationsPath).deletingLastPathComponent()
        let candidates: [URL] = [
            modelsDir.appendingPathComponent("map_tiles"),
            Bundle.main.executableURL?.deletingLastPathComponent()
                .appendingPathComponent("models/map_tiles"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("models/map_tiles")
        ].compactMap { $0 }
        for c in candidates {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: c.path, isDirectory: &isDir), isDir.boolValue {
                directory = c
                configured = true
                return
            }
        }
        // 一个都没找到：不置 configured，等数据/路径变化后再试一次
    }

    /// 取一张瓦片。缺片返回 nil（负缓存，不重复读盘失败的路径）。
    func image(tileX: Int, tileY: Int) -> CGImage? {
        ensureConfigured()
        guard let directory,
              tileX >= 0, tileX < Self.gridSide,
              tileY >= 0, tileY < Self.gridSide else { return nil }
        let key = tileY * Self.gridSide + tileX
        access &+= 1
        if let hit = cache[key] {
            cache[key]?.lastUse = access
            return hit.image
        }
        guard !misses.contains(key) else { return nil }
        let url = directory.appendingPathComponent("\(tileX)_\(tileY).png")
        guard let img = NSImage(contentsOf: url),
              let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            misses.insert(key)
            missingCount += 1
            return nil
        }
        if cache.count >= Self.capacity, let oldest = cache.min(by: { $0.value.lastUse < $1.value.lastUse }) {
            cache.removeValue(forKey: oldest.key)
        }
        cache[key] = (cg, access)
        loadedCount += 1
        return cg
    }

    /// 当前缓存占用（诊断用）
    var cachedTileCount: Int { cache.count }

    var metricsLine: String {
        "底图瓦片：已载 \(loadedCount) · 缺 \(missingCount) · 缓存 \(cachedTileCount) 张"
    }
}
