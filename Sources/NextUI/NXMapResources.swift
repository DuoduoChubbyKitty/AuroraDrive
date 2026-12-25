// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NXMapResources.swift — 新 UI 地图的二进制资源层（图标 / 路网）
//
//  【只读契约】本文件只读 `models/` 下的资源，不写、不转格式、不复制。
//  与 `NXMapData.swift` 分开是因为「json 数据」与「二进制资源」的失败模式
//  不同（前者缺了地图就空，后者缺了只是少个图标/少条路），分开便于分别降级。
//
//  【为什么图标要缓存】面板/画布每次重绘都会取图标；不缓存就是每帧几十次
//  磁盘 IO。缺失也要「记住缺」（负缓存），否则每帧重试一次失败的读盘。
//  这与旧实现 `MapIconStore`（CategoryPanel.swift:335-390）是同一套做法。

import CoreGraphics
import Foundation
import AppKit
import Observation

// MARK: - 图标

/// 点位图标（`models/map_icons/*.webp`）的懒加载缓存。
///
/// 【为什么是 CGImage 而不是 NSImage】画布走 `Canvas`/`GraphicsContext`，
/// 只接受 `CGImage`（`Image(decorative:)`）；NSImage 每帧转换一次是纯浪费。
@MainActor
final class NXMapIconStore {
    static let shared = NXMapIconStore()

    /// 文件名（含扩展名，如 `ys.webp`）→ 已解码位图（nil = 已确认缺失）
    private var cache: [String: CGImage?] = [:]
    private var directory: URL?
    private var configured = false

    private(set) var loadedCount = 0
    private(set) var missingCount = 0

    private init() {}

    var isReady: Bool {
        ensureConfigured()
        return directory != nil
    }

    private func ensureConfigured() {
        // ⚠️ 先取数据源再置 configured：若首帧数据尚未就绪，`rootURL` 还是 nil，
        //    此时置 true 会导致**永久**找不到目录（之后数据到位也不会再探测）。
        guard !configured else { return }
        // 与 json 同源：都用 NXMapStore 解析出的项目根
        guard let root = NXMapStore.shared.rootURL else { return }
        let dir = root.appendingPathComponent("models/map_icons")
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue {
            directory = dir
            configured = true
        }
    }

    /// 按「分类 id」取图标（走 `map_icon_map.json` 的映射）。
    func image(categoryID: String) -> CGImage? {
        guard let file = NXMapStore.shared.iconFiles[categoryID] else { return nil }
        return image(fileName: file)
    }

    /// 按「文件名」取图标（点位自带的 `iconName` 已是 basename）。
    ///
    /// 数据里的 `iconName` 不带扩展名（`MapWiring.iconBase` 已去扩展名），
    /// 这里补 `.webp`；若同名 `.png` 存在也接受（历史资源混用）。
    func image(iconName: String?) -> CGImage? {
        guard let iconName, !iconName.isEmpty else { return nil }
        if let hit = image(fileName: "\(iconName).webp") { return hit }
        return image(fileName: "\(iconName).png")
    }

    private func image(fileName: String) -> CGImage? {
        ensureConfigured()
        if let hit = cache[fileName] { return hit }   // 含负缓存命中
        guard let directory else { return nil }
        let url = directory.appendingPathComponent(fileName)
        guard let img = NSImage(contentsOf: url),
              let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            cache.updateValue(nil, forKey: fileName)
            missingCount += 1
            return nil
        }
        cache[fileName] = cg
        loadedCount += 1
        return cg
    }

    var metricsLine: String {
        "图标：已载 \(loadedCount) · 缺 \(missingCount) · 缓存 \(cache.count) 项"
    }
}

// MARK: - 路网

/// 一条路网折线（已展平为地图像素点）。
struct NXMapPolyline {
    let points: [CGPoint]
    /// 包围盒（视口剔除用）
    let box: CGRect
}

/// 路网骨架（`models/route_graph.json`，13056 像素空间）。
///
/// 【为什么要有】底图只有地形，没有「这条路通向哪」。旧地图把
/// `route_graph.json` 的 932 条折线叠在底图上当路网（MapLayers.swift:616-657
/// 记录了它的 schema 踩坑：每条边是 `[a, b, len_m, poly]` **4 个元素**，
/// 初版误按 5 元素读，把「米数」当节点下标，连出一堆跨全图直线）。
/// 这里沿用**修正后**的读法：优先用 `e[3]` 的形状折线。
@MainActor
@Observable
final class NXMapRoadStore {
    static let shared = NXMapRoadStore()

    private(set) var polylines: [NXMapPolyline] = []
    private(set) var isReady = false
    private(set) var loadError: String?
    private var didStart = false

    private init() {}

    func ensureLoaded() {
        if didStart { return }
        didStart = true
        // 项目根在进后台队列前取好：`rootURL` 是 @MainActor 状态，
        // 在 `DispatchQueue.global` 闭包里直接读是跨 actor 访问。
        let root = NXMapStore.resolvedRoot
        DispatchQueue.global(qos: .utility).async {
            let result = Self.loadFromDisk(root: root)
            DispatchQueue.main.async { [weak self] in
                self?.polylines = result
                self?.isReady = true
                if result.isEmpty {
                    self?.loadError = "models/route_graph.json 缺失或解析失败（路网层留空）"
                }
            }
        }
    }

    /// 同步加载（离屏出图专用，理由同 NXMapStore.ensureLoadedSync）。
    func ensureLoadedSync() {
        if isReady { return }
        didStart = true
        polylines = Self.loadFromDisk(root: NXMapStore.resolvedRoot)
        isReady = true
        if polylines.isEmpty {
            loadError = "models/route_graph.json 缺失或解析失败（路网层留空）"
        }
    }

    nonisolated private static func loadFromDisk(root: URL) -> [NXMapPolyline] {
        let url = root.appendingPathComponent("models/route_graph.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let edges = obj["edges"] as? [[Any]] else { return [] }

        var out: [NXMapPolyline] = []
        out.reserveCapacity(edges.count)
        for e in edges {
            // schema：[a, b, len_m, poly]，形状折线在 e[3]
            guard e.count >= 4,
                  let shape = e[3] as? [[Double]], shape.count >= 2 else { continue }
            var pts: [CGPoint] = []
            pts.reserveCapacity(shape.count)
            var minX = Double.greatestFiniteMagnitude
            var minY = Double.greatestFiniteMagnitude
            var maxX = -Double.greatestFiniteMagnitude
            var maxY = -Double.greatestFiniteMagnitude
            for pair in shape {
                guard pair.count >= 2 else { continue }
                let x = pair[0], y = pair[1]
                pts.append(CGPoint(x: x, y: y))
                if x < minX { minX = x }
                if y < minY { minY = y }
                if x > maxX { maxX = x }
                if y > maxY { maxY = y }
            }
            guard pts.count >= 2 else { continue }
            out.append(NXMapPolyline(points: pts,
                                     box: CGRect(x: minX, y: minY,
                                                 width: maxX - minX, height: maxY - minY)))
        }
        return out
    }

    /// 视口内可见折线（包围盒相交测试）
    func visible(in rect: CGRect) -> [NXMapPolyline] {
        polylines.filter { $0.box.intersects(rect) }
    }

    var metricsLine: String {
        "路网：\(polylines.count) 条折线" + (loadError.map { "（\($0)）" } ?? "")
    }
}
