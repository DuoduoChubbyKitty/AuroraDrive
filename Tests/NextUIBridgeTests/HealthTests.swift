// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
import SwiftUI
@testable import AuroraDrive
@testable import AuroraNextUI

@MainActor
final class HealthTests: XCTestCase {
    private final class Payload {}
    private final class Reference {
        weak var value: Payload?
        init(_ value: Payload?) { self.value = value }
    }

    func testCacheReleasesLinkedValuesOnClearAndDeinit() throws {
        try XCTSkipUnless(AuroraCacheSwitch.enabled)
        var cache: AuroraCache<Int, Payload>? = .init(name: "release", capacity: 3)
        cache?.insert(Payload(), for: 1)
        cache?.insert(Payload(), for: 2)
        let first = Reference(cache?.peek(1))
        XCTAssertNotNil(first.value)
        cache?.invalidateAll()
        XCTAssertNil(first.value)
        cache?.insert(Payload(), for: 3)
        cache?.insert(Payload(), for: 4)
        let last = Reference(cache?.peek(4))
        XCTAssertNotNil(last.value)
        cache = nil
        XCTAssertNil(last.value)
    }

    func testCacheInvalidationWhileComputing() throws {
        try XCTSkipUnless(AuroraCacheSwitch.enabled)
        let cache = AuroraCache<Int, String>(name: "late", capacity: 4)
        // Re-enter in the unlocked compute phase to reproduce a late write deterministically.
        XCTAssertEqual(cache.value(for: 1) { cache.invalidateGeneration(); return "old" }, "old")
        XCTAssertNil(cache.peek(1))
        _ = cache.value(for: 2) { cache.invalidateAll(); return "old" }
        XCTAssertNil(cache.peek(2))
        XCTAssertEqual(cache.generation, 1)
        _ = cache.value(for: 3) { cache.invalidate { $0 == 3 }; return "old" }
        XCTAssertNil(cache.peek(3))
        _ = cache.value(for: 4) { cache.insert("new", for: 4); return "old" }
        XCTAssertEqual(cache.peek(4), "new")
        XCTAssertEqual(cache.metrics.misses, 4)
    }

    func testCachePromotesAndEvictsByCost() throws {
        try XCTSkipUnless(AuroraCacheSwitch.enabled)
        let cache = AuroraCache<Int, Int>(name: "lru", capacity: 3, costLimit: 7, cost: { $0 })
        for key in 1...3 { cache.insert(key, for: key) }
        XCTAssertEqual(cache.value(for: 1) { 99 }, 1)
        cache.insert(3, for: 4)
        XCTAssertNil(cache.peek(2))
        XCTAssertEqual(cache.peek(1), 1)
        XCTAssertEqual(cache.metrics.bytes, 7)
        XCTAssertEqual(cache.metrics.evictions, 1)
        XCTAssertEqual(cache.metrics.hits, 1)
        cache.insert(.max, for: 5)
        XCTAssertNil(cache.peek(5))
        XCTAssertEqual(cache.peek(4), 3)
        XCTAssertEqual(cache.metrics.bytes, 7)
    }

    func testMissingMapIconIsOnlyProbedOncePerExtension() throws {
        NXMapStore.shared.ensureLoadedSync()
        let icons = NXMapIconStore.shared
        try XCTSkipUnless(icons.isReady, "Missing optional map resources")
        let name = UUID().uuidString
        let before = icons.missingCount
        for _ in 0..<5 { XCTAssertNil(icons.image(iconName: name)) }
        XCTAssertEqual(icons.missingCount - before, 2)
    }

    func testSingleDigitLogHourAndShortInput() throws {
        let tap = NXLogTap.shared
        tap.ingest(Data("6:58:40 [LOCATE] test\n".utf8))
        let entry = try XCTUnwrap(tap.recentEntries.last)
        XCTAssertEqual(entry.time, "6:58:40")
        XCTAssertEqual(entry.tag, "LOCATE")
        XCTAssertEqual(entry.text, "test")
        tap.ingest(Data("6:58:40".utf8))
        XCTAssertEqual(tap.recentEntries.last?.text, "6:58:40")
    }

    func testLogWindowWraparoundAndClearPreserveRevision() {
        let tap = NXLogTap.shared
        tap.clear()
        let start = tap.count
        for i in 0..<437 { tap.ingest(Data("[TEST] \(i)".utf8)) }
        XCTAssertEqual(tap.recentEntries.map(\.text), (237..<437).map(String.init))
        tap.clear()
        XCTAssertTrue(tap.recentEntries.isEmpty)
        XCTAssertEqual(tap.count, start + 437)
        tap.ingest(Data("[TEST] first".utf8))
        XCTAssertEqual(tap.recentEntries.map(\.text), ["first"])
    }

    func testLogWritesSerializeAndKeepDestinationsSeparate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for sync in [true, false] {
            let file = dir.appendingPathComponent("test-\(sync).log")
            let fallback = dir.appendingPathComponent("fallback-\(sync).log")
            let sink = LogSink(forceSync: sync, fallbackPaths: [fallback.path])
            let prefix = String(repeating: "a", count: 100)
            DispatchQueue.concurrentPerform(iterations: 8) { worker in
                for i in 0..<50 {
                    sink.append(Data("\(prefix)\(worker):\(i)\n".utf8), to: file.path)
                    if i == 24 { sink.flushNow() }
                }
            }
            sink.append(Data("fallback\n".utf8), to: dir.path)
            sink.append(Data("tail\n".utf8), to: file.path)
            sink.flushNow()
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            XCTAssertEqual(lines.count, 401)
            XCTAssertEqual(lines.last, "tail")
            let expected = (0..<8).flatMap { worker in (0..<50).map { "\(prefix)\(worker):\($0)" } }
            XCTAssertEqual(Set(lines.dropLast().map(String.init)), Set(expected))
            XCTAssertEqual(try String(contentsOf: fallback, encoding: .utf8), "fallback\n")
        }
    }

    func testLogRotationPreservesOriginalOnFailure() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = dir.appendingPathComponent("test.log")
        let backup = dir.appendingPathComponent("test.log.1")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = Data("original\n".utf8)
        XCTAssertTrue(LogFile.append(original, to: file.path))
        XCTAssertFalse(LogFile.rotateIfNeeded(path: file.path, limit: 1))
        XCTAssertEqual(try Data(contentsOf: file), original)
        try FileManager.default.removeItem(at: backup)
        try Data("previous".utf8).write(to: backup)
        XCTAssertTrue(LogFile.rotateIfNeeded(path: file.path, limit: 1))
        XCTAssertTrue(LogFile.append(Data("next".utf8), to: file.path))
        XCTAssertEqual(try Data(contentsOf: backup), original)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "next")
        XCTAssertTrue(LogFile.append(original, to: file.path, truncateAbove: 3))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testOfflineMapAuditDistinguishesBrowserFromMap() {
        let cloud = "AuroraDrive/App/CloudGameWindow.swift"
        let map = "NextUI/NextMapOverlay.swift"
        XCTAssertEqual(MapDependencyAudit.matches("import WebKit", relativePath: cloud), [])
        XCTAssertEqual(MapDependencyAudit.matches("  /// WKWebView", relativePath: map), [])
        XCTAssertEqual(MapDependencyAudit.matches("let v = WKWebView()", relativePath: map), ["WKWebView"])
        XCTAssertEqual(MapDependencyAudit.matches("import WebKit", relativePath: map), ["import WebKit"])
        XCTAssertEqual(MapDependencyAudit.matches("https://maante.org/", relativePath: cloud), ["maante.org"])
    }

    func testMapProjectionAndTileEdges() throws {
        let center = CGPoint(x: 1000, y: 2000)
        for size in [CGSize(width: 800, height: 400), CGSize(width: 400, height: 800)] {
            let view = try XCTUnwrap(NXMapViewport(center: center, size: size, span: 1600))
            XCTAssertEqual(view.project(center), CGPoint(x: size.width / 2, y: size.height / 2))
            let moved = view.project(CGPoint(x: 1040, y: 2020))
            XCTAssertEqual(moved, CGPoint(x: size.width / 2 + 20, y: size.height / 2 + 10))
            XCTAssertFalse(view.visibleRect.contains(CGPoint(x: 1510, y: 2510)))
            XCTAssertEqual(view.tileRange(-40, 544), 0..<1)
            XCTAssertEqual(view.tileRange(544, 1088), 1..<2)
            XCTAssertEqual(view.tileRange(13_000, 14_000), 23..<24)
            XCTAssertTrue(view.tileRange(-500, -100).isEmpty)
            XCTAssertTrue(view.tileRange(13_056, 14_000).isEmpty)
        }
        XCTAssertNil(NXMapViewport(center: center, size: .zero, span: 450))
    }

    func testPositionLayerMovesAndClearsPixels() throws {
        let player = NXMiniMapPlayer.shared
        let previous = player.position
        defer { player.position = previous }
        let view = try XCTUnwrap(NXMapViewport(center: CGPoint(x: 800, y: 400),
                                               size: CGSize(width: 320, height: 160), span: 640))
        let renderer = ImageRenderer(content: NXMapPositionLayer(viewport: view).frame(width: 320, height: 160))
        renderer.scale = 1
        func brightness(at x: Int) throws -> UInt8 {
            let image = try XCTUnwrap(renderer.cgImage)
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 320, height: 160, bitsPerComponent: 8,
                                              bytesPerRow: 320, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue))
            ctx.setFillColor(gray: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 160))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 320, height: 160))
            return try XCTUnwrap(ctx.data).load(fromByteOffset: 80 * 320 + x, as: UInt8.self)
        }
        player.position = CGPoint(x: 640, y: 400)
        XCTAssertGreaterThan(try brightness(at: 80), 30)
        XCTAssertEqual(try brightness(at: 240), 0)
        player.position = CGPoint(x: 960, y: 400)
        // SwiftUI delivers observation changes on a later main-loop turn.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(try brightness(at: 80), 0)
        XCTAssertGreaterThan(try brightness(at: 240), 30)
        player.position = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(try brightness(at: 240), 0)
        XCTAssertEqual(try brightness(at: 160), 0)
    }

    func testTelemetryRejectsNonFiniteValues() {
        let state = DriveState.shared
        let original = (state.fps, state.confidence, state.screenSize, state.speedLimit)
        defer { (state.fps, state.confidence, state.screenSize, state.speedLimit) = original }
        let adapter = NXDriveSourceAdapter(state: state)
        state.fps = .infinity
        state.confidence = .nan
        state.screenSize = CGSize(width: CGFloat.infinity, height: 480)
        adapter.refreshRevision()
        XCTAssertNil(adapter.fps)
        XCTAssertNil(adapter.confidence)
        XCTAssertNil(adapter.screenSize)
        adapter.setSpeedLimit(.nan)
        adapter.setSpeedLimit(.infinity)
        XCTAssertEqual(state.speedLimit, original.3)
    }

    func testFrameRateRequiresFreshPublishedFrame() {
        func text(_ fresh: Bool, _ sequence: UInt64, _ fps: UInt32) -> String {
            NXFrameProbe.FrameSample(width: 1, height: 1, activePage: 0, frameSeq: sequence,
                                     fpsMilli: fps, pageSize: 4, isFresh: fresh).fpsText
        }
        XCTAssertEqual(text(true, 1, 59_900), "60 Hz")
        XCTAssertEqual(text(false, 1, 59_900), text(true, 0, 59_900))
        XCTAssertEqual(text(false, 1, 59_900), text(true, 1, 0))
        XCTAssertFalse(text(false, 1, 59_900).contains("60"))
    }

    func testPositionContinuityAndFreshness() {
        var history = MapFixHistory<Int>()
        func observe(_ id: Int, _ x: Double, _ time: Double) {
            history.observe(id, x: x, y: 300, at: time, window: 18)
        }
        observe(0, .nan, 0)
        XCTAssertNil(history.accepted)
        observe(1, 200, 1)
        observe(2, 200, 1.1)
        XCTAssertEqual(history.accepted?.time, 1.1, "stationary updates are new observations")
        observe(3, 1200, 16.1)
        XCTAssertEqual(history.accepted?.value, 3, "slow update cadence can cover a large distance")
        for _ in 0..<50 { observe(4, 4000, 16.2) }
        observe(5, 4001, 16.3)
        observe(6, 4001, 16.15)
        XCTAssertEqual(history.accepted?.value, 3)
        XCTAssertEqual(history.accepted?.time, 16.1)
        observe(7, 1210, 16.4)
        XCTAssertEqual(history.accepted?.value, 7, "return to last position recovers immediately")
        observe(8, 2200, 52.15)
        observe(9, 2200, 52.25)
        XCTAssertEqual(history.accepted?.value, 7)
        observe(10, 13_056, 52.35)
        observe(11, 2201, 52.45)
        observe(12, 2202, 52.55)
        XCTAssertEqual(history.accepted?.value, 7, "invalid point breaks candidate continuity")
        observe(13, 2204, 52.65)
        XCTAssertEqual(history.accepted?.value, 13)
        observe(14, 999, .infinity)
        XCTAssertEqual(history.accepted?.time, 52.65)
    }

    func testPositionAgeDoesNotBecomeLiveWhileConfirming() {
        XCTAssertEqual(CoordinateCapture.mapTier(age: 18, awaitingConfirmation: false), .live)
        XCTAssertEqual(CoordinateCapture.mapTier(age: 40, awaitingConfirmation: false), .recent)
        XCTAssertEqual(CoordinateCapture.mapTier(age: 90, awaitingConfirmation: false), .stale)
        XCTAssertEqual(CoordinateCapture.mapTier(age: 0.1, awaitingConfirmation: true), .stale)
        for age in [90.3, -1, .nan, .infinity] {
            XCTAssertEqual(CoordinateCapture.mapTier(age: age, awaitingConfirmation: true), .lost)
            XCTAssertEqual(CoordinateCapture.mapTier(age: age, awaitingConfirmation: false), .lost)
        }
    }

    func testMapTileBoundAndHotTileReuse() throws {
        NXMapStore.shared.ensureLoadedSync()
        let tiles = NXMapTileStore.shared
        try XCTSkipUnless(tiles.isReady, "Missing optional tiles")
        let first = try XCTUnwrap(tiles.image(tileX: 0, tileY: 0))
        for i in 1...(NXMapTileStore.capacity + 3) {
            _ = tiles.image(tileX: i % 24, tileY: i / 24)
            XCTAssertTrue(tiles.image(tileX: 0, tileY: 0) === first)
        }
        XCTAssertEqual(tiles.cachedTileCount, NXMapTileStore.capacity)
    }

    func testDistrictIndexMatchesSourceAndFiltersBeforeClustering() throws {
        let map = NXMapStore.shared
        map.ensureLoadedSync()
        try XCTSkipUnless(map.loadError == nil, "Missing optional map resources")
        XCTAssertFalse(map.districtNames.isEmpty)
        XCTAssertEqual(map.points(inDistrict: "全地图").count, map.points.count)
        let groups: Set<String> = ["travel", "explore"]
        let names = Set(map.points.map(\.district)).subtracting(["", "全地图"])
        XCTAssertEqual(Set(map.districtNames), names)
        for name in names {
            let expected = map.points.filter { $0.district == name && groups.contains($0.group) }
            let points = map.points(inDistrict: name, enabledGroups: groups)
            XCTAssertEqual(points.map(\.id), expected.map(\.id))
            let clusters = NXMapClusterer.cluster(points, spanPx: 1967, viewWidth: 800)
            XCTAssertEqual(clusters.reduce(0) { $0 + $1.count }, points.count)
        }
        XCTAssertTrue(map.points(inDistrict: nil, enabledGroups: []).isEmpty)
    }

    func testLocateFrameAndDisplayStates() throws {
        typealias L = NXLocateChannelLayout
        let p = UnsafeMutableRawPointer.allocate(byteCount: L.totalSize, alignment: 8)
        defer { p.deallocate() }
        p.initializeMemory(as: UInt8.self, repeating: 0, count: L.totalSize)
        for (offset, value) in [(L.offMagic, L.magic), (L.offVersion, L.version),
                                (L.offHeaderSize, L.headerSize), (L.offCapacity, L.capacity),
                                (L.offStride, L.stride), (L.offCount, L.capacity)] {
            p.storeBytes(of: value, toByteOffset: offset, as: UInt32.self)
        }
        func decode(_ heartbeat: Double, x: Double = 100, mode: UInt32 = 1,
                    flags: UInt32 = L.fixHasFix) -> NXLocateResult {
            p.storeBytes(of: heartbeat, toByteOffset: L.offHeartbeat, as: Double.self)
            p.storeBytes(of: x, toByteOffset: L.recordOffset + L.recOffX, as: Double.self)
            p.storeBytes(of: 200.0, toByteOffset: L.recordOffset + L.recOffY, as: Double.self)
            p.storeBytes(of: mode, toByteOffset: L.recordOffset + L.recOffMode, as: UInt32.self)
            p.storeBytes(of: flags, toByteOffset: L.recordOffset + L.recOffFixFlags, as: UInt32.self)
            return NXLocateReader.decode(p)
        }
        let now = ProcessInfo.processInfo.systemUptime
        XCTAssertEqual(decode(0).state, .waiting)
        XCTAssertEqual(decode(now - 6).state, .gone)
        for t in [now + 60, .nan, .infinity, -1] { XCTAssertEqual(decode(t).state, .invalidFrame) }
        for x in [-1.0, 13_056, .infinity, .nan, .greatestFiniteMagnitude] {
            XCTAssertEqual(decode(now, x: x).state, .invalidFrame)
        }
        let runtime = NXLocateRuntime.shared
        let player = NXMiniMapPlayer.shared
        defer { runtime.stop() }
        runtime.applyToPlayer(decode(now).snapshot)
        XCTAssertEqual(player.position, CGPoint(x: 100, y: 200))
        XCTAssertFalse(player.isStale)
        for snap in [decode(now, mode: 2), decode(now, flags: L.fixHasFix | L.fixCoordStale), decode(now - 3)] {
            runtime.applyToPlayer(snap.snapshot)
            XCTAssertEqual(player.position, CGPoint(x: 100, y: 200))
            XCTAssertTrue(player.isStale)
        }
        runtime.applyToPlayer(decode(now, flags: 0).snapshot)
        XCTAssertNil(player.position)
        XCTAssertFalse(player.isStale)
        runtime.applyToPlayer(decode(now, x: 500, mode: 3).snapshot)
        XCTAssertEqual(player.position, CGPoint(x: 500, y: 200))
        runtime.stop()
        XCTAssertNil(player.position)
    }
}
