// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
// SpeedExtrapolator 隔离回归测试（纯逻辑，无 I/O）
//
// 构建：见 build_harness.py —— 把生产源 SpeedExtrapolator.swift 逐字复制进 build/，
//       与 main.swift 一起用 swiftc 编译，绝不改业务逻辑。
// 运行：build/harness
//
// 覆盖：无读数 / 单样本保持 / 正负斜率 / 超窗外推冻结 / clamp 上下界 /
//       样本窗口裁剪 / 同刻去重 / reset / 非法输入 / 静止抖动。

import Foundation

var pass = 0
var fail = 0

func check(_ name: String, _ cond: Bool, _ detail: String = "") {
    if cond { pass += 1; print("  ✓ \(name)") }
    else { fail += 1; print("  ✗ \(name)  \(detail)") }
}

// ─────────────────────────────────────────────────────────────
// Fuzz 模式：argv = ["fuzz", "<iters>", "<seed>"]
// 随机造样本序列，验证 SpeedExtrapolator 的硬不变量（任何输入都不得违反）：
//   I1 估计值恒为有限数且在 [0, maxSpeedKmh]
//   I2 超过外推窗口后，不同更晚时刻的估计值相等（冻结，不再变化）
//   I3 空读数时 estimatedSpeed 为 nil（不抛异常）
//   I4 单样本时任何未来时刻估计值 == 该样本值（无斜率可造）
//   I5 reset 后回到无读数状态
// ─────────────────────────────────────────────────────────────
func runFuzz(iters: Int, seed: UInt64) -> (Int, Int) {
    var rng = seed &+ 0x9E3779B97F4A7C15
    func nextRand() -> UInt64 {   // xorshift64*
        rng ^= rng >> 12; rng ^= rng << 25; rng ^= rng >> 27
        return rng &* 2685821657736338717
    }
    func randDouble(_ lo: Double, _ hi: Double) -> Double {
        let u = Double(nextRand() % 1_000_000) / 1_000_000.0
        return lo + u * (hi - lo)
    }
    var fp = 0, ff = 0
    func ck(_ ok: Bool, _ msg: @autoclosure () -> String) {
        if ok { fp += 1 } else { ff += 1; if ff <= 10 { print("  ✗ fuzz: \(msg())") } }
    }
    let base = Date(timeIntervalSince1970: 1_600_000_000)
    for it in 0..<iters {
        let maxSpeed = [120.0, 200.0, 300.0, 999.0][Int(nextRand() % 4)]
        let window = randDouble(0.5, 3.0)
        let maxExtrap = randDouble(0.3, 3.0)
        var e = SpeedExtrapolator(sampleWindowSec: window, maxExtrapolationSec: maxExtrap, maxSpeedKmh: maxSpeed)
        // 随机记录 0..6 个样本，时间递增
        let n = Int(nextRand() % 7)
        var cursor = 0.0
        var lastSpeed: Double? = nil
        var lastT = 0.0
        for _ in 0..<n {
            cursor += randDouble(0.0, 1.5)
            let sp = randDouble(0, maxSpeed + 50)   // 故意可能超上界，测试 clamp
            e.recordValid(speed: sp, at: base.addingTimeInterval(cursor))
            if sp.isFinite && sp >= 0 { lastSpeed = min(sp, maxSpeed); lastT = cursor }
        }
        // 若干随机查询时刻
        for _ in 0..<4 {
            let qt = cursor + randDouble(-1.0, 4.0)
            guard let est = e.estimatedSpeed(at: base.addingTimeInterval(qt)) else {
                // 无读数时允许 nil；若有有效样本却不给值 = 违反
                ck(lastSpeed == nil, "iter \(it): 有样本却返回 nil")
                continue
            }
            ck(est.isFinite, "iter \(it): 估计值非有限 \(est)")
            ck(est >= -1e-6 && est <= maxSpeed + 1e-6, "iter \(it): 越界 est=\(est) max=\(maxSpeed)")
        }
        // I2 冻结：若最后有效时刻存在，查询 lastT+maxExtrap+1 与 +5 应相等且==lastSpeed
        if let ls = lastSpeed {
            let t1 = base.addingTimeInterval(lastT + maxExtrap + 0.5)
            let t2 = base.addingTimeInterval(lastT + maxExtrap + 5.0)
            let v1 = e.estimatedSpeed(at: t1) ?? .nan
            let v2 = e.estimatedSpeed(at: t2) ?? .nan
            ck(approx(v1, v2, 1e-9), "iter \(it): 超窗后未冻结 v1=\(v1) v2=\(v2)")
            ck(approx(v1, ls, 1e-6), "iter \(it): 超窗后应==最后值 \(ls)，实际 \(v1)")
        }
        // I5 reset
        e.reset()
        ck(e.estimatedSpeed(at: base) == nil && !e.hasValidReading, "iter \(it): reset 后未清空")
    }
    return (fp, ff)
}

// 若以 fuzz 模式启动，跑完即退出
if CommandLine.arguments.count >= 4 && CommandLine.arguments[1] == "fuzz" {
    let iters = Int(CommandLine.arguments[2]) ?? 1000
    let seed = UInt64(CommandLine.arguments[3]) ?? 1
    print("== Fuzz：\(iters) 迭代，seed=\(seed) ==")
    let (fp, ff) = runFuzz(iters: iters, seed: seed)
    print("Fuzz 结果：\(fp) 断言通过 / \(ff) 失败")
    exit(ff == 0 ? 0 : 1)
}

// sweep 模式：argv = ["sweep", "<seedStart>", "<seedEnd>", "<itersPerSeed>"]
// 连续跑一串 seed，汇总通过/失败断言数与失败 seed 列表。队友批量压测用。
if CommandLine.arguments.count >= 5 && CommandLine.arguments[1] == "sweep" {
    let s0 = UInt64(CommandLine.arguments[2]) ?? 1
    let s1 = UInt64(CommandLine.arguments[3]) ?? 10
    let iters = Int(CommandLine.arguments[4]) ?? 1000
    print("== Sweep：seed \(s0)…\(s1)，每 seed \(iters) 迭代 ==")
    var totalPass = 0, totalFail = 0
    var failedSeeds: [UInt64] = []
    var seed = s0
    while seed <= s1 {
        let (fp, ff) = runFuzz(iters: iters, seed: seed)
        totalPass += fp; totalFail += ff
        if ff > 0 { failedSeeds.append(seed) }
        seed += 1
    }
    let seedCount = Int(s1 - s0 + 1)
    print("Sweep 结果：\(seedCount) 个 seed，\(totalPass) 断言通过 / \(totalFail) 失败；失败 seed=\(failedSeeds)")
    exit(totalFail == 0 ? 0 : 1)
}

func approx(_ a: Double, _ b: Double, _ eps: Double = 1e-6) -> Bool {
    abs(a - b) <= eps
}

// 固定基准时刻，用秒偏移造样本
let t0 = Date(timeIntervalSince1970: 1_700_000_000)
func t(_ s: Double) -> Date { t0.addingTimeInterval(s) }

// ─────────────────────────────────────────────────────────────
print("== 组 1：无有效读数 ==")
do {
    var e = SpeedExtrapolator()
    check("1.1 无读数 hasValidReading=false", !e.hasValidReading)
    check("1.2 无读数 estimatedSpeed=nil", e.estimatedSpeed(at: t(1.0)) == nil)
}

// ─────────────────────────────────────────────────────────────
print("== 组 2：单样本只能保持，不能造斜率 ==")
do {
    var e = SpeedExtrapolator()
    e.recordValid(speed: 50, at: t(0))
    check("2.1 有读数 hasValidReading=true", e.hasValidReading)
    check("2.2 刚记录即读出=50", approx(e.estimatedSpeed(at: t(0)) ?? -1, 50))
    check("2.3 单样本 0.5s 后仍=50（无斜率）", approx(e.estimatedSpeed(at: t(0.5)) ?? -1, 50))
    check("2.4 单样本 1.9s 后仍=50", approx(e.estimatedSpeed(at: t(1.9)) ?? -1, 50))
}

// ─────────────────────────────────────────────────────────────
print("== 组 3：正斜率外推（加速） ==")
do {
    var e = SpeedExtrapolator()
    // 0s=40, 0.5s=50, 1.0s=60 → 斜率 20 km/h/s
    e.recordValid(speed: 40, at: t(0))
    e.recordValid(speed: 50, at: t(0.5))
    e.recordValid(speed: 60, at: t(1.0))
    // 最后有效 1.0s@60，斜率 20 → 1.5s 应 ≈70
    let v15 = e.estimatedSpeed(at: t(1.5)) ?? -1
    check("3.1 1.5s 外推≈70", approx(v15, 70, 0.5), "实际 \(v15)")
    let v20 = e.estimatedSpeed(at: t(2.0)) ?? -1  // 距最后有效 1.0s
    check("3.2 2.0s 外推≈80", approx(v20, 80, 0.5), "实际 \(v20)")
}

// ─────────────────────────────────────────────────────────────
print("== 组 4：负斜率外推（减速） ==")
do {
    var e = SpeedExtrapolator()
    // 0s=100, 0.5s=90, 1.0s=80 → 斜率 -20 km/h/s
    e.recordValid(speed: 100, at: t(0))
    e.recordValid(speed: 90, at: t(0.5))
    e.recordValid(speed: 80, at: t(1.0))
    let v15 = e.estimatedSpeed(at: t(1.5)) ?? -1
    check("4.1 1.5s 外推≈70", approx(v15, 70, 0.5), "实际 \(v15)")
}

// ─────────────────────────────────────────────────────────────
print("== 组 5：超过外推窗口 → 冻结在最后有效值 ==")
do {
    var e = SpeedExtrapolator(maxExtrapolationSec: 2.0)
    e.recordValid(speed: 40, at: t(0))
    e.recordValid(speed: 50, at: t(0.5))
    // 最后有效 0.5s@50，斜率 20。2.0s 时距 1.5s <= 2.0 仍外推
    let inWindow = e.estimatedSpeed(at: t(2.0)) ?? -1
    check("5.1 窗口内(距1.5s)仍外推≈80", approx(inWindow, 80, 0.6), "实际 \(inWindow)")
    // 2.6s 时距最后有效 2.1s > 2.0 → 冻结在 50
    let frozen = e.estimatedSpeed(at: t(2.6)) ?? -1
    check("5.2 超窗(距2.1s)冻结在最后有效值50", approx(frozen, 50), "实际 \(frozen)")
    // 更晚仍冻结 50
    let frozen2 = e.estimatedSpeed(at: t(10.0)) ?? -1
    check("5.3 很久以后仍冻结50", approx(frozen2, 50), "实际 \(frozen2)")
}

// ─────────────────────────────────────────────────────────────
print("== 组 6：clamp 上下界 ==")
do {
    var e = SpeedExtrapolator(maxSpeedKmh: 300)
    // 极陡正斜率：0s=200,0.1s=250 → 500 km/h/s，外推会超上界
    e.recordValid(speed: 200, at: t(0))
    e.recordValid(speed: 250, at: t(0.1))
    let hi = e.estimatedSpeed(at: t(0.5)) ?? -1
    check("6.1 陡增外推被 clamp 到 <=300", hi <= 300.0001, "实际 \(hi)")
}
do {
    var e = SpeedExtrapolator()
    // 极陡负斜率：0s=50,0.1s=10 → -400 km/h/s，外推会到负
    e.recordValid(speed: 50, at: t(0))
    e.recordValid(speed: 10, at: t(0.1))
    let lo = e.estimatedSpeed(at: t(0.5)) ?? -1
    check("6.2 陡降外推被 clamp 到 >=0", lo >= -0.0001, "实际 \(lo)")
}

// ─────────────────────────────────────────────────────────────
print("== 组 7：样本窗口裁剪（旧样本不参与斜率） ==")
do {
    var e = SpeedExtrapolator(sampleWindowSec: 1.0)
    // 早期慢速样本（t=0 与 t=0.2，窗口 1.0s，记录 60@1.5 时 cutoff=0.5 会把两者都清掉）
    e.recordValid(speed: 10, at: t(0))
    e.recordValid(speed: 10, at: t(0.2))
    // 1.5s 后新样本，会把 0/0.2 的旧样本挤出窗口（cutoff=0.5，t<0.5 全清）
    e.recordValid(speed: 60, at: t(1.5))
    // 此时样本应只剩 1.5s@60，不足 2 个 → 无法拟合斜率 → 保持 60
    let v = e.estimatedSpeed(at: t(2.0)) ?? -1
    check("7.1 旧样本被裁后按保持处理=60", approx(v, 60, 3.0), "实际 \(v)（若未裁剪会被旧慢速样本拉低/斜率失真）")
}
do {
    // 对照：不做裁剪（窗口=10s）时，早期慢样本会把斜率拉低，验证裁剪确实起作用
    var eKeep = SpeedExtrapolator(sampleWindowSec: 10.0)
    eKeep.recordValid(speed: 10, at: t(0))
    eKeep.recordValid(speed: 10, at: t(0.2))
    eKeep.recordValid(speed: 60, at: t(1.5))
    let vKeep = eKeep.estimatedSpeed(at: t(2.0)) ?? -1
    check("7.2 未裁剪时斜率被旧样本拉低(外推<85)", vKeep < 85, "实际 \(vKeep)")
}

// ─────────────────────────────────────────────────────────────
print("== 组 8：同刻去重不除零 ==")
do {
    var e = SpeedExtrapolator()
    e.recordValid(speed: 30, at: t(1.0))
    e.recordValid(speed: 35, at: t(1.0))  // 同一时刻
    e.recordValid(speed: 40, at: t(1.0))
    // 全部同刻 → 无法拟合斜率 → 保持（最后一个 40）
    let v = e.estimatedSpeed(at: t(1.5)) ?? -1
    check("8.1 同刻样本不除零且保持=40", approx(v, 40), "实际 \(v)")
}

// ─────────────────────────────────────────────────────────────
print("== 组 9：reset 清空 ==")
do {
    var e = SpeedExtrapolator()
    e.recordValid(speed: 80, at: t(0))
    e.recordValid(speed: 90, at: t(0.5))
    e.reset()
    check("9.1 reset 后 hasValidReading=false", !e.hasValidReading)
    check("9.2 reset 后 estimatedSpeed=nil", e.estimatedSpeed(at: t(1.0)) == nil)
}

// ─────────────────────────────────────────────────────────────
print("== 组 10：非法输入被拒（不污染状态） ==")
do {
    var e = SpeedExtrapolator()
    e.recordValid(speed: -5, at: t(0))          // 负速度
    check("10.1 负速度被拒 hasValidReading=false", !e.hasValidReading)
    e.recordValid(speed: .nan, at: t(0.1))      // NaN
    check("10.2 NaN 被拒 hasValidReading=false", !e.hasValidReading)
    e.recordValid(speed: .infinity, at: t(0.2)) // Inf
    check("10.3 Inf 被拒 hasValidReading=false", !e.hasValidReading)
    e.recordValid(speed: 42, at: t(0.3))        // 合法
    check("10.4 合法值正常记录=42", approx(e.estimatedSpeed(at: t(0.3)) ?? -1, 42))
}

// ─────────────────────────────────────────────────────────────
print("== 组 11：静止抖动不应放大（斜率≈0） ==")
do {
    var e = SpeedExtrapolator()
    // 真实静止在 60 附近 ±1 抖动
    e.recordValid(speed: 60, at: t(0))
    e.recordValid(speed: 61, at: t(0.5))
    e.recordValid(speed: 59, at: t(1.0))
    e.recordValid(speed: 60, at: t(1.5))
    let v = e.estimatedSpeed(at: t(2.0)) ?? -1
    check("11.1 静止抖动外推仍≈60（±2）", abs(v - 60) <= 2.0, "实际 \(v)")
}

// ─────────────────────────────────────────────────────────────
print("== 组 12：匀速不漂移 ==")
do {
    var e = SpeedExtrapolator()
    e.recordValid(speed: 100, at: t(0))
    e.recordValid(speed: 100, at: t(0.5))
    e.recordValid(speed: 100, at: t(1.0))
    let v = e.estimatedSpeed(at: t(1.8)) ?? -1
    check("12.1 匀速100 外推仍=100", approx(v, 100, 0.01), "实际 \(v)")
}

// ─────────────────────────────────────────────────────────────
print("== 组 13：过去时刻不产生负外推 ==")
do {
    var e = SpeedExtrapolator()
    e.recordValid(speed: 50, at: t(1.0))
    e.recordValid(speed: 60, at: t(2.0))
    // 查询早于最后有效时刻：elapsed 会被 max(0,..) 夹住 → 返回最后值 60
    let v = e.estimatedSpeed(at: t(0.0)) ?? -1
    check("13.1 查询过去时刻返回最后有效值60", approx(v, 60), "实际 \(v)")
}

print("\n──────── 结果：\(pass) 通过 / \(fail) 失败 ────────")
if fail > 0 { exit(1) }
