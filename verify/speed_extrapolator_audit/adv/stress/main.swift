// 压力/崩溃探测：生产默认配置 + 极端输入数量/时间跨度；只打印真实结果
import Foundation

let base = Date(timeIntervalSince1970: 1_700_000_000)
func at(_ s: Double) -> Date { base.addingTimeInterval(s) }

var crashes = 0
func probe(_ tag: String, _ body: () -> String) {
    let r = body()
    print("\(tag): \(r)")
}

print("=== 压力 1：100 万样本同刻（去重后应保持最后值）===")
do {
    var e = SpeedExtrapolator()   // 生产默认
    let t = at(1.0)
    let start = Date()
    // 同刻样本无法被窗口裁剪，record 内 prune 每次全量扫描 → O(n²)；用 2 万测（1e6 会 runaway）
    for i in 0..<20_000 { e.recordValid(speed: Double(i % 400), at: t) }
    let v = e.estimatedSpeed(at: t)
    let secs = Date().timeIntervalSince(start)
    print("  2e4 同刻 samples, est=\(v ?? .nan), 耗时≈\(String(format: "%.3f", secs))s, hasValid=\(e.hasValidReading)")
}

print("=== 压力 2：100 万样本递增（每秒一条，窗口 2s 应裁剪到≈3 条）===")
do {
    var e = SpeedExtrapolator()
    let start = Date()
    var cursor = 0.0
    for i in 0..<300_000 {
        cursor += 0.5
        e.recordValid(speed: Double(i % 300), at: at(cursor))
    }
    let v = e.estimatedSpeed(at: at(cursor))
    let secs = Date().timeIntervalSince(start)
    print("  3e5 递增 samples, est=\(v ?? .nan), 耗时≈\(String(format: "%.3f", secs))s")
}

print("=== 压力 3：时间跨度 ±1e300 交替（溢出/失真）===")
do {
    var e = SpeedExtrapolator()
    e.recordValid(speed: 10, at: Date(timeIntervalSince1970: -1e300))
    e.recordValid(speed: 20, at: Date(timeIntervalSince1970: 1e300))
    e.recordValid(speed: 30, at: at(0))
    let v = e.estimatedSpeed(at: at(1))
    print("  ±1e300 时间样本, est=\(v.map { "\($0)" } ?? "nil") finite=\(v?.isFinite ?? false)")
}

print("=== 压力 4：record/estimatedSpeed/reset 交替 20 万次（状态一致性）===")
do {
    var e = SpeedExtrapolator()
    var bad = 0
    for i in 0..<200_000 {
        e.recordValid(speed: Double(i % 200), at: at(Double(i % 1000)))
        if i % 3 == 0 { _ = e.estimatedSpeed(at: at(Double(i % 1200))) }
        if i % 5000 == 0 { e.reset() }
        if let v = e.estimatedSpeed(at: at(Double(i % 1200))), !v.isFinite || v < 0 || v > 300 { bad += 1 }
    }
    print("  20 万次交替，越界/非有限计数=\(bad)")
}

print("=== 压力 5：查询 now 为 Date.distantPast / distantFuture（有限极端）===")
do {
    var e = SpeedExtrapolator()
    e.recordValid(speed: 40, at: at(0))
    e.recordValid(speed: 50, at: at(1))
    let p = e.estimatedSpeed(at: Date.distantPast)
    let f = e.estimatedSpeed(at: Date.distantFuture)
    print("  distantPast=\(p.map{"\($0)"} ?? "nil") distantFuture=\(f.map{"\($0)"} ?? "nil") finite=\((p?.isFinite ?? false) && (f?.isFinite ?? false))")
}
print("=== 完成（无崩溃）===")
