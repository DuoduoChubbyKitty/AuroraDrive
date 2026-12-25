// esp_ipc_probe.swift — 无窗口消费者探针（真实 EspIpc.swift 读端）
//
// 把产品真实源文件 Sources/AuroraDrive/Core/EspIpc.swift 与 AuroraFlags.swift
// 原样编译进来，只调 EspChannelReader.readFrame(now:) —— 不创建任何窗口。
// 它与 EspOverlayWindow.refresh 的读取路径相同（生产通道名 /aurora_esp_v1），
// 用来验证「esp_publish → shm → 真实消费者」这一段的端到端行为。
//
// 用法：
//   esp_ipc_probe --seconds 5                    # 观察模式：打印帧状态，读到过帧即退出 0
//   esp_ipc_probe --seconds 5 --expect-count 2 --expect-invalid 0
//   esp_ipc_probe --seconds 5 --expect-invalid 1 --expect-count 0
//   esp_ipc_probe --seconds 5 --expect-label '测试标签' --expect-first-x 0.125
//
// 期望断言全部满足立即 PASS 退 0；超时未满足打印最后状态并退 1。

import Foundation

struct ProbeOptions {
    var seconds = 3.0
    var interval = 0.1
    var expectCount: Int?
    var expectInvalid: Int?
    var expectReflection: Int?
    var expectCollision: UInt32?
    var expectStale: Int?
    var expectLabel: String?
    var expectLabelContains: String?
    var expectFirstX: Double?
    var expectFirstY: Double?
    var expectFirstW: Double?
    var expectFirstH: Double?

    var hasExpectations: Bool {
        expectCount != nil || expectInvalid != nil || expectReflection != nil ||
            expectCollision != nil || expectStale != nil || expectLabel != nil ||
            expectLabelContains != nil || expectFirstX != nil || expectFirstY != nil ||
            expectFirstW != nil || expectFirstH != nil
    }

    static func parse(_ args: [String]) -> ProbeOptions {
        var o = ProbeOptions()
        var i = 1
        func next() -> String { i += 1; return i < args.count ? args[i] : "" }
        while i < args.count {
            switch args[i] {
            case "--seconds": o.seconds = Double(next()) ?? o.seconds
            case "--interval": o.interval = max(0.005, Double(next()) ?? o.interval)
            case "--expect-count": o.expectCount = Int(next())
            case "--expect-invalid": o.expectInvalid = Int(next())
            case "--expect-reflection": o.expectReflection = Int(next())
            case "--expect-collision": o.expectCollision = UInt32(next())
            case "--expect-stale": o.expectStale = Int(next())
            case "--expect-label": o.expectLabel = next()
            case "--expect-label-contains": o.expectLabelContains = next()
            case "--expect-first-x": o.expectFirstX = Double(next())
            case "--expect-first-y": o.expectFirstY = Double(next())
            case "--expect-first-w": o.expectFirstW = Double(next())
            case "--expect-first-h": o.expectFirstH = Double(next())
            case "--help", "-h":
                print("""
                用法: esp_ipc_probe [--seconds N] [--interval S] [期望断言...]
                  --expect-count N / --expect-invalid 0|1 / --expect-reflection 0|1
                  --expect-collision 0|1|2 / --expect-stale 0|1 / --expect-label TEXT
                  --expect-label-contains TEXT / --expect-first-x|y|w|h V
                """)
                exit(0)
            default:
                FileHandle.standardError.write("未知参数: \(args[i])\n".data(using: .utf8)!)
                exit(2)
            }
            i += 1
        }
        return o
    }
}

func describeFrame(_ frame: EspFrame) -> String {
    var parts: [String] = []
    parts.append("n=\(frame.entities.count)")
    parts.append("invalid=\(frame.isInvalid ? 1 : 0)")
    parts.append("reflection=\(frame.isReflectionReady ? 1 : 0)")
    parts.append("collision=\(frame.collision.rawValue)")
    parts.append("stale=\(frame.heartbeatStale ? 1 : 0)")
    for (index, e) in frame.entities.enumerated().prefix(8) {
        let r = Int((e.red * 255).rounded())
        let g = Int((e.green * 255).rounded())
        let b = Int((e.blue * 255).rounded())
        let a = Int((e.alpha * 255).rounded())
        parts.append(String(format: "[%d x=%.4f y=%.4f w=%.4f h=%.4f r=%d g=%d b=%d a=%d cat=%d label=%@]",
                            index, e.x, e.y, e.width, e.height, r, g, b, a,
                            e.category.rawValue, e.label.debugDescription))
    }
    return parts.joined(separator: " ")
}

func close(_ a: Double?, _ b: Double, tolerance: Double = 1e-3) -> Bool {
    guard let a else { return true }
    return abs(a - b) <= tolerance
}

func frameMatches(_ frame: EspFrame, _ o: ProbeOptions) -> Bool {
    if let n = o.expectCount, frame.entities.count != n { return false }
    if let v = o.expectInvalid, (frame.isInvalid ? 1 : 0) != v { return false }
    if let v = o.expectReflection, (frame.isReflectionReady ? 1 : 0) != v { return false }
    if let v = o.expectCollision, frame.collision.rawValue != v { return false }
    if let v = o.expectStale, (frame.heartbeatStale ? 1 : 0) != v { return false }
    if let label = o.expectLabel, !frame.entities.contains(where: { $0.label == label }) { return false }
    if let part = o.expectLabelContains,
       !frame.entities.contains(where: { $0.label.contains(part) }) { return false }
    if o.expectFirstX != nil || o.expectFirstY != nil || o.expectFirstW != nil || o.expectFirstH != nil {
        guard let first = frame.entities.first else { return false }
        if !close(o.expectFirstX, first.x) { return false }
        if !close(o.expectFirstY, first.y) { return false }
        if !close(o.expectFirstW, first.width) { return false }
        if !close(o.expectFirstH, first.height) { return false }
    }
    return true
}

@MainActor
func runProbe(_ o: ProbeOptions) {
    let reader = EspChannelReader()  // 生产通道 /aurora_esp_v1（与浮层 refresh 相同）
    let deadline = Date().addingTimeInterval(o.seconds)
    var lastPrinted = ""
    var frames = 0
    var readAttempts = 0
    var nilReads = 0
    var lastLine = "(no frame)"
    while Date() < deadline {
        let now = ProcessInfo.processInfo.systemUptime
        _ = reader.attachIfNeeded(now: now)
        if !reader.isOpen {
            Thread.sleep(forTimeInterval: o.interval)
            continue
        }
        readAttempts += 1
        if let frame = reader.readFrame(now: now) {
            frames += 1
            let line = describeFrame(frame)
            lastLine = line
            if line != lastPrinted {
                print("frame: \(line)")
                fflush(stdout)
                lastPrinted = line
            }
            if o.hasExpectations {
                if frameMatches(frame, o) {
                    print("PASS matched expectations after \(frames) frames")
                    print("summary: attempts=\(readAttempts) frames=\(frames) nilReads=\(nilReads) attached=\(reader.isOpen)")
                    exit(0)
                }
            }
        } else {
            nilReads += 1
        }
        Thread.sleep(forTimeInterval: o.interval)
    }
    print("last: \(lastLine)")
    print("summary: attempts=\(readAttempts) frames=\(frames) nilReads=\(nilReads) attached=\(reader.isOpen)")
    if o.hasExpectations {
        print("FAIL expectations not matched before timeout")
        exit(1)
    }
    if frames == 0 {
        print("FAIL no frame was read")
        exit(1)
    }
    print("OBSERVED ok")
    exit(0)
}

@main
struct EspIpcProbe {
    static func main() async {
        let options = ProbeOptions.parse(CommandLine.arguments)
        await MainActor.run { runProbe(options) }
    }
}
