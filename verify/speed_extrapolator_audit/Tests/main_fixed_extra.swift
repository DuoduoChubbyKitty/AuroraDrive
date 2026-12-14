// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
// SpeedExtrapolator 补充固定用例（独立编译，不与 main.swift 共用入口）
//
// 构建（单独二进制，避免与 main.swift 的顶层代码/main 符号冲突）：
//   swiftc -O -parse-as-library -sdk <macOS SDK> \
//     verify/speed_extrapolator_audit/build/SpeedExtrapolator.swift \
//     verify/speed_extrapolator_audit/Tests/main_fixed_extra.swift \
//     -o verify/speed_extrapolator_audit/build/harness_extra
//
// 运行：
//   ./verify/speed_extrapolator_audit/build/harness_extra            # 全部组
//   ./verify/speed_extrapolator_audit/build/harness_extra A,B,C      # 只跑指定组
//
// 说明：部分用例标注「记录当前行为」——它们断言的是当前实现的可观察行为
// （规格未定义该输入），用于特性固化，不代表这些行为已被认可为合理。
//
// 时间基准用 timeIntervalSinceReferenceDate（绝对量级 ~1000s），
// 避免 1.7e9 量级 epoch 的 Double ULP(~5e-7s) 干扰「恰好边界」用例。

import Foundation

var pass = 0
var fail = 0

func check(_ name: String, _ cond: Bool, _ detail: String = "") {
    if cond { pass += 1; print("  ✓ \(name)") }
    else { fail += 1; print("  ✗ \(name)  \(detail)") }
}

func approx(_ a: Double, _ b: Double, _ eps: Double = 1e-6) -> Bool {
    abs(a - b) <= eps
}

let base = Date(timeIntervalSinceReferenceDate: 1000.0)
func t(_ s: Double) -> Date { base.addingTimeInterval(s) }

func fmt(_ v: Double) -> String { String(format: "%.9f", v) }

// ─────────────────────────────────────────────────────────────
// A 组：时间倒退（查询时刻早于最后样本）
// ─────────────────────────────────────────────────────────────
func groupA() {
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 40, at: t(0))
        e.recordValid(speed: 50, at: t(0.5))
        e.recordValid(speed: 60, at: t(1.0))   // 斜率 20
        let farPast = e.estimatedSpeed(at: t(-100)) ?? .nan
        check("A1 查询 -100s（远早于最后样本）→ 最后值60", approx(farPast, 60), "实际 \(fmt(farPast))")
        let slightPast = e.estimatedSpeed(at: t(0.999999999)) ?? .nan
        check("A2 查询略早于最后样本(0.999999999) → 60", approx(slightPast, 60), "实际 \(fmt(slightPast))")
    }
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 100, at: t(0))
        e.recordValid(speed: 90, at: t(0.5))
        e.recordValid(speed: 80, at: t(1.0))   // 斜率 -20
        let past = e.estimatedSpeed(at: t(-5)) ?? .nan
        check("A3 负斜率+查询过去 → 不反向外推(=80)", approx(past, 80), "实际 \(fmt(past))")
        let atLast = e.estimatedSpeed(at: t(1.0)) ?? .nan
        check("A4 查询恰在最后样本时刻 → 80", approx(atLast, 80), "实际 \(fmt(atLast))")
    }
}

// ─────────────────────────────────────────────────────────────
// B 组：样本恰好落在窗口边界（prune 用 `<`，等于边界应保留）
// ─────────────────────────────────────────────────────────────
func groupB() {
    do {
        var e = SpeedExtrapolator(sampleWindowSec: 2.0)
        e.recordValid(speed: 0, at: t(0))
        e.recordValid(speed: 40, at: t(2.0))   // cutoff=0，@0 恰等于边界 → 保留
        let v = e.estimatedSpeed(at: t(2.5)) ?? .nan
        check("B1 恰隔 sampleWindowSec(2.0) → 旧样本保留，斜率生效≈50", approx(v, 50), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator(sampleWindowSec: 2.0)
        e.recordValid(speed: 0, at: t(0))
        e.recordValid(speed: 40, at: t(2.0 + 1e-9))   // 旧样本超界 1e-9 → 裁掉
        let v = e.estimatedSpeed(at: t(2.6)) ?? .nan
        check("B2 旧样本超界1e-9被裁 → 无斜率，保持40", approx(v, 40), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator(sampleWindowSec: 2.0)
        e.recordValid(speed: 0, at: t(0))
        e.recordValid(speed: 40, at: t(2.0 - 1e-7))   // 边界内 → 保留
        let v = e.estimatedSpeed(at: t(3.0 - 1e-7)) ?? .nan
        check("B3 边界内1e-7保留 → 外推≈60", approx(v, 60, 1e-4), "实际 \(fmt(v))")
    }
}

// ─────────────────────────────────────────────────────────────
// C 组：maxExtrapolationSec = 0 的极端配置
// ─────────────────────────────────────────────────────────────
func groupC() {
    do {
        var e = SpeedExtrapolator(maxExtrapolationSec: 0)
        e.recordValid(speed: 40, at: t(0))
        e.recordValid(speed: 60, at: t(1.0))   // 斜率 20
        let at0 = e.estimatedSpeed(at: t(1.0)) ?? .nan
        check("C1 maxExtrap=0，查询=最后时刻(elapsed=0) → 60", approx(at0, 60), "实际 \(fmt(at0))")
        let half = e.estimatedSpeed(at: t(1.5)) ?? .nan
        check("C2 maxExtrap=0，elapsed=0.5 → 冻结60（不外推70）", approx(half, 60), "实际 \(fmt(half))")
        let tiny = e.estimatedSpeed(at: t(1.0 + 1e-9)) ?? .nan
        check("C3 maxExtrap=0，elapsed=1e-9 → 冻结60", approx(tiny, 60), "实际 \(fmt(tiny))")
        let far = e.estimatedSpeed(at: t(100)) ?? .nan
        check("C4 maxExtrap=0，查询100s → 冻结60", approx(far, 60), "实际 \(fmt(far))")
    }
    do {
        var e = SpeedExtrapolator(maxExtrapolationSec: 0)
        e.recordValid(speed: 80, at: t(0))
        e.recordValid(speed: 100, at: t(0.5))  // 斜率 40
        let v = e.estimatedSpeed(at: t(0.6)) ?? .nan
        check("C5 maxExtrap=0，>最后时刻一律冻结=100", approx(v, 100), "实际 \(fmt(v))")
    }
}

// ─────────────────────────────────────────────────────────────
// D 组：minSamplesForSlope = 1（单样本是否能算斜率）
// ─────────────────────────────────────────────────────────────
func groupD() {
    do {
        var e = SpeedExtrapolator(minSamplesForSlope: 1)
        check("D1 min=1 且无样本 → nil", e.estimatedSpeed(at: t(0)) == nil)
        e.recordValid(speed: 50, at: t(0))
        let v = e.estimatedSpeed(at: t(0.5)) ?? .nan
        check("D2 min=1 单样本 → 退化保持50", approx(v, 50), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator(minSamplesForSlope: 1)
        e.recordValid(speed: 40, at: t(0))
        e.recordValid(speed: 60, at: t(1.0))
        let v = e.estimatedSpeed(at: t(2.0)) ?? .nan
        check("D3 min=1 两样本 → 斜率20，2.0s=80", approx(v, 80), "实际 \(fmt(v))")
    }
    do {
        func make(_ n: Int, _ minS: Int) -> SpeedExtrapolator {
            var e = SpeedExtrapolator(sampleWindowSec: 100,
                                      maxExtrapolationSec: 2,
                                      minSamplesForSlope: minS)
            for i in 0..<n {
                e.recordValid(speed: 0.1 * Double(i), at: t(0.01 * Double(i)))
            }
            return e
        }
        let e999 = make(999, 1000)
        let v999 = e999.estimatedSpeed(at: t(9.98 + 0.5)) ?? .nan
        check("D4 999样本但min=1000 → 保持99.8", approx(v999, 99.8), "实际 \(fmt(v999))")
        let e1000 = make(1000, 1000)
        let v1000 = e1000.estimatedSpeed(at: t(9.99 + 0.5)) ?? .nan
        check("D5 1000样本且min=1000 → 斜率10，外推≈104.9", approx(v1000, 104.9, 1e-4), "实际 \(fmt(v1000))")
    }
}

// ─────────────────────────────────────────────────────────────
// E 组：速度恰好等于 / 超过 maxSpeedKmh；maxSpeedKmh=0
// ─────────────────────────────────────────────────────────────
func groupE() {
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 280, at: t(0))
        e.recordValid(speed: 300, at: t(1.0))   // 恰好上界
        let at = e.estimatedSpeed(at: t(1.0)) ?? .nan
        check("E1 速度恰=300 记录后可读出300", approx(at, 300), "实际 \(fmt(at))")
        let up = e.estimatedSpeed(at: t(1.5)) ?? .nan
        check("E2 从300正斜率外推一律 clamp=300", approx(up, 300, 1e-9), "实际 \(fmt(up))")
    }
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 350, at: t(1.0))   // 超上界 → clamp
        let v = e.estimatedSpeed(at: t(1.0)) ?? .nan
        check("E3 输入350被clamp为300", approx(v, 300), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 300, at: t(0))
        e.recordValid(speed: 280, at: t(0.5))   // 斜率 -40
        let v = e.estimatedSpeed(at: t(1.5)) ?? .nan
        check("E4 在300处负斜率可正常向下外推=240", approx(v, 240), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator(maxSpeedKmh: 0)
        e.recordValid(speed: 50, at: t(0))
        e.recordValid(speed: 80, at: t(0.5))
        let v = e.estimatedSpeed(at: t(0.2)) ?? .nan
        check("E5 maxSpeed=0 → 恒为0", approx(v, 0), "实际 \(fmt(v))")
        check("E6 maxSpeed=0 → hasValidReading=true", e.hasValidReading)
    }
    do {
        // 超上界输入若未在记录时 clamp，会影响斜率（此处检测 record 时的 clamp）
        var e = SpeedExtrapolator()
        e.recordValid(speed: 400, at: t(0))   // 记录时 clamp 为 300
        e.recordValid(speed: 200, at: t(1.0)) // 斜率 = (200-300)/1 = -100
        let v = e.estimatedSpeed(at: t(1.5)) ?? .nan   // 200 - 100*0.5 = 150
        check("E7 超上界输入的记录时 clamp 影响斜率 → 1.5s=150", approx(v, 150), "实际 \(fmt(v))")
    }
}

// ─────────────────────────────────────────────────────────────
// F 组：连续多次 recordValid 后立即查询（elapsed = 0）
// ─────────────────────────────────────────────────────────────
func groupF() {
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 10, at: t(0))
        e.recordValid(speed: 20, at: t(0.1))
        e.recordValid(speed: 30, at: t(0.2))
        let v = e.estimatedSpeed(at: t(0.2)) ?? .nan
        check("F1 连记三次后立即查询(elapsed=0) → 30", approx(v, 30), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 50, at: t(0))
        e.recordValid(speed: 70, at: t(0.1))
        e.recordValid(speed: 45, at: t(0.2))
        e.recordValid(speed: 65, at: t(0.3))
        let v = e.estimatedSpeed(at: t(0.3)) ?? .nan
        check("F2 抖动序列 elapsed=0 → 最后值65", approx(v, 65), "实际 \(fmt(v))")
    }
}

// ─────────────────────────────────────────────────────────────
// G 组：超长 elapsed + 恰好等于外推窗口（含边界）
// ─────────────────────────────────────────────────────────────
func groupG() {
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 40, at: t(0))
        e.recordValid(speed: 60, at: t(1.0))   // 斜率 20
        let v1e6 = e.estimatedSpeed(at: t(1.0 + 1e6)) ?? .nan
        check("G1 elapsed=1e6 → 冻结60", approx(v1e6, 60), "实际 \(fmt(v1e6))")
        let v1e15 = e.estimatedSpeed(at: t(1.0 + 1e15)) ?? .nan
        check("G2 elapsed=1e15 → 冻结60", approx(v1e15, 60), "实际 \(fmt(v1e15))")
    }
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 100, at: t(0))
        e.recordValid(speed: 80, at: t(1.0))
        let v = e.estimatedSpeed(at: t(1.0 + 1e9)) ?? .nan
        check("G3 负斜率+elapsed=1e9 → 冻结80（不回退为负）", approx(v, 80), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator(maxExtrapolationSec: 2.0)
        e.recordValid(speed: 40, at: t(0))
        e.recordValid(speed: 60, at: t(1.0))   // 斜率 20
        let atBoundary = e.estimatedSpeed(at: t(3.0)) ?? .nan   // elapsed 恰=2.0
        check("G4 elapsed恰=2.0 → 仍外推（边界含）≈100", approx(atBoundary, 100, 1e-5), "实际 \(fmt(atBoundary))")
        let justAfter = e.estimatedSpeed(at: t(3.000001)) ?? .nan
        check("G5 elapsed=2.0+1e-6 → 冻结60", approx(justAfter, 60), "实际 \(fmt(justAfter))")
    }
}

// ─────────────────────────────────────────────────────────────
// H 组：大量样本（1000 / 5000）的正确性与耗时
// ─────────────────────────────────────────────────────────────
func groupH() {
    do {
        let start = DispatchTime.now().uptimeNanoseconds
        var e = SpeedExtrapolator(sampleWindowSec: 100, maxExtrapolationSec: 2, maxSpeedKmh: 300)
        for i in 0..<1000 {
            e.recordValid(speed: 0.02 * Double(i), at: t(0.01 * Double(i)))
        }
        let recMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        let v = e.estimatedSpeed(at: t(9.99 + 1.0)) ?? .nan
        let totalMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        print("     ⏱ 1000 样本：record \(String(format: "%.2f", recMs)) ms，record+query \(String(format: "%.2f", totalMs)) ms")
        check("H1 1000样本线性斜坡 → 外推≈21.98", approx(v, 21.98, 1e-5), "实际 \(fmt(v))")
        check("H2 1000样本总耗时可接受(<500ms)", totalMs < 500, "实际 \(String(format: "%.2f", totalMs)) ms")
    }
    do {
        var e = SpeedExtrapolator(sampleWindowSec: 100, minSamplesForSlope: 1001)
        for i in 0..<1000 {
            e.recordValid(speed: 0.02 * Double(i), at: t(0.01 * Double(i)))
        }
        let v = e.estimatedSpeed(at: t(9.99 + 0.5)) ?? .nan
        check("H3 1000样本 min=1001 → 保持19.98", approx(v, 19.98), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator()
        for i in 0..<1000 {
            e.recordValid(speed: 0.1 * Double(i), at: t(0))   // 全部同刻
        }
        let v = e.estimatedSpeed(at: t(0.5)) ?? .nan
        check("H4 1000个同刻样本 → 去重后退化为保持99.9", approx(v, 99.9), "实际 \(fmt(v))")
    }
    do {
        let start = DispatchTime.now().uptimeNanoseconds
        var e = SpeedExtrapolator(sampleWindowSec: 1000)
        for i in 0..<5000 {
            e.recordValid(speed: 0.01 * Double(i), at: t(0.001 * Double(i)))
        }
        let v = e.estimatedSpeed(at: t(4.999 + 1.0)) ?? .nan
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        print("     ⏱ 5000 样本：record+query \(String(format: "%.2f", ms)) ms")
        check("H5 5000样本线性斜坡 → 外推≈59.99", approx(v, 59.99, 1e-5), "实际 \(fmt(v))")
        check("H6 5000样本耗时可接受(<2000ms)", ms < 2000, "实际 \(String(format: "%.2f", ms)) ms")
    }
}

// ─────────────────────────────────────────────────────────────
// I 组：交替加速/减速抖动序列
// ─────────────────────────────────────────────────────────────
func groupI() {
    do {
        var e = SpeedExtrapolator(sampleWindowSec: 10)
        let ys = [50.0, 60, 50, 60, 50]
        for (i, y) in ys.enumerated() { e.recordValid(speed: y, at: t(0.5 * Double(i))) }
        let v = e.estimatedSpeed(at: t(2.5)) ?? .nan
        check("I1 ±10 交替抖动 → 斜率0，2.5s=50", approx(v, 50), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator(sampleWindowSec: 10)
        let ys = [20.0, 100, 20, 100, 20]
        for (i, y) in ys.enumerated() { e.recordValid(speed: y, at: t(0.5 * Double(i))) }
        let v = e.estimatedSpeed(at: t(2.5)) ?? .nan
        check("I2 大幅交替20/100 → 斜率0，2.5s=20", approx(v, 20), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator(sampleWindowSec: 10)
        let ys = [100.0, 80, 90, 70, 80]
        for (i, y) in ys.enumerated() { e.recordValid(speed: y, at: t(0.5 * Double(i))) }
        let v = e.estimatedSpeed(at: t(2.5)) ?? .nan
        check("I3 交替+下行趋势 → 斜率-10，2.5s≈75", approx(v, 75), "实际 \(fmt(v))")
    }
}

// ─────────────────────────────────────────────────────────────
// J 组：sampleWindowSec = 0 极端配置
// ─────────────────────────────────────────────────────────────
func groupJ() {
    do {
        var e = SpeedExtrapolator(sampleWindowSec: 0)
        e.recordValid(speed: 10, at: t(0))
        e.recordValid(speed: 20, at: t(0.5))
        let v = e.estimatedSpeed(at: t(1.0)) ?? .nan
        check("J1 window=0 不同时刻 → 旧样本立即被裁，保持20", approx(v, 20), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator(sampleWindowSec: 0)
        e.recordValid(speed: 10, at: t(0))
        e.recordValid(speed: 20, at: t(0))
        let v = e.estimatedSpeed(at: t(0.5)) ?? .nan
        check("J2 window=0 同刻 → 同刻去重退化，保持20", approx(v, 20), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator(sampleWindowSec: 0)
        e.recordValid(speed: 10, at: t(0))
        e.recordValid(speed: 20, at: t(0))
        e.recordValid(speed: 30, at: t(0.1))
        let v = e.estimatedSpeed(at: t(0.5)) ?? .nan
        check("J3 window=0 三样本(last不同刻) → 只剩30，保持30", approx(v, 30), "实际 \(fmt(v))")
    }
}

// ─────────────────────────────────────────────────────────────
// K 组：非法配置（构造器无前置校验，记录当前行为）
// ─────────────────────────────────────────────────────────────
func groupK() {
    do {
        var e = SpeedExtrapolator(maxSpeedKmh: -10)
        e.recordValid(speed: 50, at: t(0))
        let v = e.estimatedSpeed(at: t(0)) ?? .nan
        check("K1 负上界(-10)：无校验，返回-10（记录当前行为）", approx(v, -10), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator(sampleWindowSec: -1)
        e.recordValid(speed: 50, at: t(0))
        let v = e.estimatedSpeed(at: t(0.5)) ?? .nan
        check("K2 负窗口(-1)：样本被立即裁掉，退化为保持50", approx(v, 50), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator(maxExtrapolationSec: -1)
        e.recordValid(speed: 40, at: t(0))
        e.recordValid(speed: 60, at: t(1.0))
        let at = e.estimatedSpeed(at: t(1.0)) ?? .nan
        let later = e.estimatedSpeed(at: t(1.5)) ?? .nan
        check("K3 负外推窗口(-1)：任何时刻都冻结=60", approx(at, 60), "实际 \(fmt(at))")
        check("K4 负外推窗口(-1)：稍后仍=60", approx(later, 60), "实际 \(fmt(later))")
    }
}

// ─────────────────────────────────────────────────────────────
// L 组：recordValid 时间倒退（乱序样本，记录当前行为）
// ─────────────────────────────────────────────────────────────
func groupL() {
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 100, at: t(10.0))
        e.recordValid(speed: 60, at: t(5.0))   // 迟到旧样本：时间倒退
        let v = e.estimatedSpeed(at: t(10.5)) ?? .nan
        check("L1 迟到旧样本回退基准：查询10.5 → 60（记录当前行为）", approx(v, 60), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 40, at: t(0))
        e.recordValid(speed: 60, at: t(2.0))
        e.recordValid(speed: 10, at: t(0.5))   // 迟到低样本
        let v = e.estimatedSpeed(at: t(2.5)) ?? .nan
        check("L2 乱序样本致斜率/基准异常：2.5s≈40.769（记录当前行为）", approx(v, 40.769231, 1e-3), "实际 \(fmt(v))")
    }
}

// ─────────────────────────────────────────────────────────────
// N 组：同一时刻重复读数（去重保留首个 x，记录当前行为）
// ─────────────────────────────────────────────────────────────
func groupN() {
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 30, at: t(0))
        e.recordValid(speed: 40, at: t(0))   // 同刻重复
        e.recordValid(speed: 50, at: t(1.0))
        // 去重保留首个30 → 斜率(50-30)/1=20；若用最新40则应为10
        let v = e.estimatedSpeed(at: t(2.0)) ?? .nan
        check("N1 同刻重复保留首个 → 斜率20，2.0s=70（记录当前行为）", approx(v, 70), "实际 \(fmt(v))")
    }
}

// ─────────────────────────────────────────────────────────────
// O 组：查询时不再按窗口裁剪（maxExtrapolationSec > sampleWindowSec）
// ─────────────────────────────────────────────────────────────
func groupO() {
    do {
        var e = SpeedExtrapolator(sampleWindowSec: 0.5, maxExtrapolationSec: 5, maxSpeedKmh: 1000)
        e.recordValid(speed: 0, at: t(0))
        e.recordValid(speed: 100, at: t(0.4))   // 斜率 250
        let v = e.estimatedSpeed(at: t(3.0)) ?? .nan
        check("O1 maxExtrap>window：查询时不再裁剪，3.0s=750（记录当前行为）", approx(v, 750), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator(sampleWindowSec: 0.5, maxExtrapolationSec: 5, maxSpeedKmh: 1000)
        e.recordValid(speed: 0, at: t(0))
        e.recordValid(speed: 100, at: t(0.4))
        e.recordValid(speed: 100, at: t(3.0))   // 新样本触发裁剪：cutoff=2.5，旧样本全清
        let v = e.estimatedSpeed(at: t(3.4)) ?? .nan
        check("O2 新样本触发裁剪后无斜率 → 保持100", approx(v, 100), "实际 \(fmt(v))")
    }
}

// ─────────────────────────────────────────────────────────────
// P 组：其他边界/回归
// ─────────────────────────────────────────────────────────────
func groupP() {
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 300, at: t(0))
        e.recordValid(speed: 300, at: t(1.0))
        let v = e.estimatedSpeed(at: t(1.5)) ?? .nan
        check("P1 两样本均为上界 → 斜率0，1.5s=300", approx(v, 300, 1e-9), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 300, at: t(0))
        let v = e.estimatedSpeed(at: t(1.9)) ?? .nan
        check("P2 单样本300，窗口内查询 → 300", approx(v, 300), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 120, at: t(0))
        e.recordValid(speed: 120, at: t(0.5))
        e.reset()
        e.recordValid(speed: 80, at: t(2.0))
        let v = e.estimatedSpeed(at: t(2.5)) ?? .nan
        check("P3 reset 后旧样本不参与：保持80", approx(v, 80), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator(sampleWindowSec: 1.0)
        e.recordValid(speed: 10, at: t(0))
        e.recordValid(speed: 20, at: t(0.5))
        e.recordValid(speed: 50, at: t(1.0))   // cutoff=0，@0 恰在边界保留 → 三样本斜率40
        let v = e.estimatedSpeed(at: t(1.5)) ?? .nan
        check("P4 window=1 边界样本保留 → 斜率40，1.5s=70", approx(v, 70), "实际 \(fmt(v))")
    }
}

// ─────────────────────────────────────────────────────────────
// Q 组：高斜率/长窗口下 clamp 的取值与单调性
// ─────────────────────────────────────────────────────────────
func groupQ() {
    do {
        var e = SpeedExtrapolator(maxExtrapolationSec: 90, maxSpeedKmh: 300)
        e.recordValid(speed: 0, at: t(0))
        e.recordValid(speed: 100, at: t(0.1))   // 斜率 1000
        let v = e.estimatedSpeed(at: t(1.0)) ?? .nan   // 100 + 1000*0.9 = 1000 → clamp 300
        check("Q1 斜率高到1000，0.9s后外推1000被clamp=300", approx(v, 300, 1e-9), "实际 \(fmt(v))")
        let v2 = e.estimatedSpeed(at: t(5.0)) ?? .nan
        check("Q2 同配置5s后仍clamp=300（未超窗外推窗口90s）", approx(v2, 300, 1e-9), "实际 \(fmt(v2))")
    }
    do {
        var e = SpeedExtrapolator(maxExtrapolationSec: 90, maxSpeedKmh: 300)
        e.recordValid(speed: 100, at: t(0))
        e.recordValid(speed: 0, at: t(0.1))     // 斜率 -1000
        let v = e.estimatedSpeed(at: t(1.0)) ?? .nan
        check("Q3 斜率-1000，外推为负被clamp=0", approx(v, 0, 1e-9), "实际 \(fmt(v))")
        let v2 = e.estimatedSpeed(at: t(5.0)) ?? .nan
        check("Q4 同配置5s后仍clamp=0", approx(v2, 0, 1e-9), "实际 \(fmt(v2))")
    }
    do {
        // 外推恰在上界：300 起点 + 斜率0，任何时刻=300，且与非边界一致
        var e = SpeedExtrapolator(maxExtrapolationSec: 10, maxSpeedKmh: 300)
        e.recordValid(speed: 300, at: t(0))
        e.recordValid(speed: 300, at: t(1.0))
        let a = e.estimatedSpeed(at: t(1.5)) ?? .nan
        let b = e.estimatedSpeed(at: t(9.0)) ?? .nan
        check("Q5 上界匀速，1.5s与9.0s均=300", approx(a, 300, 1e-9) && approx(b, 300, 1e-9),
              "实际 \(fmt(a)) / \(fmt(b))")
    }
}

// ─────────────────────────────────────────────────────────────
// R 组：重复查询稳定性 / 同值样本
// ─────────────────────────────────────────────────────────────
func groupR() {
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 40, at: t(0))
        e.recordValid(speed: 60, at: t(1.0))
        let a = e.estimatedSpeed(at: t(1.5)) ?? .nan
        let b = e.estimatedSpeed(at: t(1.5)) ?? .nan
        let c = e.estimatedSpeed(at: t(1.5)) ?? .nan
        check("R1 同一时刻重复查询结果稳定", approx(a, b, 0) && approx(b, c, 0) && approx(a, 70),
              "实际 \(fmt(a)) / \(fmt(b)) / \(fmt(c))")
        // 查询不修改状态：先查很久之后的冻结值，再查窗口内仍应外推
        _ = e.estimatedSpeed(at: t(100))
        let inWin = e.estimatedSpeed(at: t(1.5)) ?? .nan
        check("R2 查询不污染状态（先查超窗再查窗内仍≈70）", approx(inWin, 70), "实际 \(fmt(inWin))")
    }
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 0, at: t(0))
        e.recordValid(speed: 0, at: t(0.5))
        e.recordValid(speed: 0, at: t(1.0))
        let v = e.estimatedSpeed(at: t(1.5)) ?? .nan
        check("R3 全0样本 → 0（不产生负值）", approx(v, 0, 1e-12), "实际 \(fmt(v))")
    }
    do {
        // 起始正值 + 负斜率恰把外推打到 0
        var e = SpeedExtrapolator(maxExtrapolationSec: 2, maxSpeedKmh: 300)
        e.recordValid(speed: 100, at: t(0))
        e.recordValid(speed: 80, at: t(1.0))    // 斜率 -20
        let at1s = e.estimatedSpeed(at: t(2.0)) ?? .nan    // 80 - 20 = 60
        let at2s = e.estimatedSpeed(at: t(3.0)) ?? .nan    // 80 - 40 = 40
        check("R4 负斜率逐步递减 60/40", approx(at1s, 60) && approx(at2s, 40), "实际 \(fmt(at1s)) / \(fmt(at2s))")
    }
}

// ─────────────────────────────────────────────────────────────
// S 组：minSamplesForSlope 构造参数边界（0 / 负数被 max(1,·) 归一）
// ─────────────────────────────────────────────────────────────
func groupS() {
    do {
        var e = SpeedExtrapolator(minSamplesForSlope: 0)
        e.recordValid(speed: 50, at: t(0))
        let v = e.estimatedSpeed(at: t(0.5)) ?? .nan
        check("S1 min=0 被归一为1，单样本 → 保持50", approx(v, 50), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator(minSamplesForSlope: -5)
        e.recordValid(speed: 40, at: t(0))
        e.recordValid(speed: 60, at: t(1.0))
        let v = e.estimatedSpeed(at: t(2.0)) ?? .nan
        check("S2 min=-5 被归一为1，两样本可求斜率 → 80", approx(v, 80), "实际 \(fmt(v))")
    }
}

// ─────────────────────────────────────────────────────────────
// T 组：未定义/极端输入（朴素探测后固化的当前行为）
//    生产调用点（AuroraDriveApp.swift:8639）只传单调递增 tickNow 与有限速度，
//    以下多数为防御性探测；断言当前行为以保证重构时不静默改变。
// ─────────────────────────────────────────────────────────────
func groupT() {
    do {
        // minSamples 先用「原始样本数」做第一道检查，再用「去重后不同时刻数」做第二道检查
        var e = SpeedExtrapolator(minSamplesForSlope: 3)
        e.recordValid(speed: 10, at: t(0))
        e.recordValid(speed: 20, at: t(0))   // 同刻重复
        e.recordValid(speed: 40, at: t(1.0))
        // 原始 3 个样本通过第一道 count 检查；去重后仅 2 个时刻，第二道 count 失败 → 退化为保持 40
        let v = e.estimatedSpeed(at: t(2.0)) ?? .nan
        check("T1 min=3+同刻重复：去重后仅2点<3 → 保持40（记录当前行为）", approx(v, 40), "实际 \(fmt(v))")
    }
    do {
        // 对照：min=2 时同刻重复 + 一个不同刻，去重后恰 2 点 → 可拟合
        var e = SpeedExtrapolator(minSamplesForSlope: 2)
        e.recordValid(speed: 10, at: t(0))
        e.recordValid(speed: 20, at: t(0))
        e.recordValid(speed: 40, at: t(1.0))
        let v = e.estimatedSpeed(at: t(2.0)) ?? .nan
        check("T1b min=2 同样输入：去重后2点可拟合 → 斜率30，2.0s=70", approx(v, 70), "实际 \(fmt(v))")
    }
    do {
        // 默认 min=2 下同刻重复 + 一个不同刻：去重后 2 点可拟合
        var e = SpeedExtrapolator()
        e.recordValid(speed: 10, at: t(0))
        e.recordValid(speed: 20, at: t(0))
        e.recordValid(speed: 40, at: t(1.0))
        let v = e.estimatedSpeed(at: t(2.0)) ?? .nan
        check("T2 默认min=2 同刻重复后仍可拟合（保留首个）→ 70", approx(v, 70), "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 40, at: t(0))
        e.recordValid(speed: 60, at: t(1.0))
        let nanQ = e.estimatedSpeed(at: Date(timeIntervalSinceReferenceDate: .nan))
        check("T3 NaN 查询时刻 → 最后值60（不产生 NaN）", nanQ.map { $0.isFinite && approx($0, 60) } ?? false,
              "实际 \(nanQ.map(fmt) ?? "nil")")
        let infQ = e.estimatedSpeed(at: Date(timeIntervalSinceReferenceDate: .infinity))
        check("T4 +inf 查询时刻 → 冻结60", infQ.map { approx($0, 60) } ?? false,
              "实际 \(infQ.map(fmt) ?? "nil")")
        let ninfQ = e.estimatedSpeed(at: Date(timeIntervalSinceReferenceDate: -.infinity))
        check("T5 -inf 查询时刻 → 最后值60（不反向外推）", ninfQ.map { approx($0, 60) } ?? false,
              "实际 \(ninfQ.map(fmt) ?? "nil")")
    }
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: 1e308, at: t(0))
        let v = e.estimatedSpeed(at: t(0)) ?? .nan
        check("T6 1e308 有限速度 → clamp 到300", approx(v, 300, 1e-9), "实际 \(fmt(v))")
        check("T7 1e308 后估计值仍有限", v.isFinite)
    }
    do {
        var e = SpeedExtrapolator()
        e.recordValid(speed: -0.0, at: t(0))
        let v = e.estimatedSpeed(at: t(0)) ?? .nan
        check("T8 -0.0 被接受且值等于0", v == 0, "实际 \(fmt(v))")
    }
    do {
        var e = SpeedExtrapolator(maxExtrapolationSec: .infinity, maxSpeedKmh: 300)
        e.recordValid(speed: 100, at: t(0))
        e.recordValid(speed: 110, at: t(1.0))   // 斜率 10
        let v = e.estimatedSpeed(at: t(1.0 + 1e6)) ?? .nan
        check("T9 maxExtrap=inf：1e6 秒后仍外推（clamp到300）", approx(v, 300, 1e-9), "实际 \(fmt(v))")
    }
    do {
        // 用 NaN 时刻喂样本：cutoff 为 NaN，裁剪比较恒 false → 样本永久保留
        var e = SpeedExtrapolator()
        e.recordValid(speed: 50, at: Date(timeIntervalSinceReferenceDate: .nan))
        let v = e.estimatedSpeed(at: t(0)) ?? .nan
        check("T10 以NaN时刻喂样本：查询返回该样本值50（记录当前行为）", approx(v, 50), "实际 \(fmt(v))")
        e.recordValid(speed: 60, at: t(1.0))   // 正常时刻样本
        let v2 = e.estimatedSpeed(at: t(1.5)) ?? .nan
        check("T11 NaN 样本会污染后续斜率（不做时间校验，记录当前行为）", v2.isFinite,
              "实际 \(fmt(v2))（只断言有限，具体值依赖NaN样本参与回归）")
    }
}

// ─────────────────────────────────────────────────────────────
// 入口（独立二进制，@main 避免与 main.swift 的 main 冲突）
// ─────────────────────────────────────────────────────────────
@main
struct ExtraMain {
    static func main() {
        let groups: [(String, () -> Void)] = [
            ("A", groupA), ("B", groupB), ("C", groupC), ("D", groupD),
            ("E", groupE), ("F", groupF), ("G", groupG), ("H", groupH),
            ("I", groupI), ("J", groupJ), ("K", groupK), ("L", groupL),
            ("N", groupN), ("O", groupO), ("P", groupP), ("Q", groupQ),
            ("R", groupR), ("S", groupS), ("T", groupT),
        ]
        let arg = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "all"
        let wanted: Set<String> = arg.lowercased() == "all"
            ? Set(groups.map { $0.0 })
            : Set(arg.split(separator: ",").map { String($0).uppercased() })
        let start = DispatchTime.now().uptimeNanoseconds
        for (name, fn) in groups where wanted.contains(name) {
            print("== 组 \(name) ==")
            fn()
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        print("\n──────── 结果：\(pass) 通过 / \(fail) 失败（组=\(arg)，耗时 \(String(format: "%.2f", ms)) ms）────────")
        exit(fail == 0 ? 0 : 1)
    }
}
