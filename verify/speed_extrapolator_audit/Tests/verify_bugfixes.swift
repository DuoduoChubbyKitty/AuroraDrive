// 验证边界测试发现的 4 个 bug 已修复（独立编译，与 main.swift 隔离）
import Foundation

var pass = 0, fail = 0
func check(_ n: String, _ ok: Bool, _ d: String = "") {
    if ok { pass += 1; print("  ✓ \(n)") } else { fail += 1; print("  ✗ \(n)  \(d)") }
}
func approx(_ a: Double, _ b: Double, _ e: Double = 1e-6) -> Bool { abs(a-b) <= e }
let base = Date(timeIntervalSince1970: 1_700_000_000)
func at(_ s: Double) -> Date { base.addingTimeInterval(s) }

@main
struct VerifyMain {
    static func main() {
        // BUG-1: maxExtrapolationSec=+∞ + Date(+∞) + 斜率0 → 曾 NaN
        do {
            var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: .infinity, maxSpeedKmh: 300)
            e.recordValid(speed: 60, at: at(0))
            e.recordValid(speed: 60, at: at(1))
            let v = e.estimatedSpeed(at: Date(timeIntervalSince1970: .infinity))
            check("BUG-1 无穷外推窗+无穷时刻 不再 NaN", v != nil && v!.isFinite, "实际 \(String(describing: v))")
        }
        // BUG-2: maxSpeedKmh=+∞ → 曾返回 inf
        do {
            var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: .infinity, maxSpeedKmh: .infinity)
            e.recordValid(speed: 0, at: at(0))
            e.recordValid(speed: 1e308, at: at(1))
            let v = e.estimatedSpeed(at: at(10))
            check("BUG-2 无穷上界 不再 inf 且有限", v != nil && v!.isFinite, "实际 \(String(describing: v))")
        }
        // BUG-3: 查询时刻不按窗口裁剪 → 曾把 1s 窗口趋势跨 49s 外推到 300
        do {
            var e = SpeedExtrapolator(sampleWindowSec: 1.0, maxExtrapolationSec: 100.0, maxSpeedKmh: 300)
            e.recordValid(speed: 0, at: at(0))
            e.recordValid(speed: 10, at: at(0.5))
            e.recordValid(speed: 20, at: at(1.0))
            let v = e.estimatedSpeed(at: at(50)) ?? -1
            check("BUG-3 查询时按窗口裁剪(不再跨窗外推)", approx(v, 20, 0.5), "实际 \(v)")
        }
        // BUG-4: 时间乱序 record → 曾斜率符号翻转 + 超窗跳变
        do {
            var e = SpeedExtrapolator(sampleWindowSec: 10, maxExtrapolationSec: 2, maxSpeedKmh: 300)
            e.recordValid(speed: 0, at: at(10))
            e.recordValid(speed: 300, at: at(0))
            var allFiniteInRange = true
            for q in stride(from: 0.0, through: 3.0, by: 0.25) {
                if let v = e.estimatedSpeed(at: at(q)) {
                    if !v.isFinite || v < -1e-6 || v > 300+1e-6 { allFiniteInRange = false }
                }
            }
            check("BUG-4 乱序仍保证有限且在[0,300]", allFiniteInRange)
        }
        // 附加：非法配置合法化
        do {
            let e = SpeedExtrapolator(sampleWindowSec: -1, maxExtrapolationSec: -5, maxSpeedKmh: -10, minSamplesForSlope: 0)
            check("附加 非法配置被合法化(sampleWindow=2)", abs(e.sampleWindowSec - 2) < 1e-9, "实际 \(e.sampleWindowSec)")
            check("附加 非法配置被合法化(maxExtrap=2)", abs(e.maxExtrapolationSec - 2) < 1e-9)
            check("附加 非法配置被合法化(maxSpeed=400)", abs(e.maxSpeedKmh - 400) < 1e-9)
            check("附加 minSamples 归一为1", e.minSamplesForSlope == 1)
        }
        // 附加：NaN 时刻样本被拒
        do {
            var e = SpeedExtrapolator()
            e.recordValid(speed: 50, at: Date(timeIntervalSince1970: .nan))
            check("附加 NaN时刻样本被拒", !e.hasValidReading)
        }
        print("\n── 修复验证：\(pass) 通过 / \(fail) 失败 ──")
        exit(fail == 0 ? 0 : 1)
    }
}
