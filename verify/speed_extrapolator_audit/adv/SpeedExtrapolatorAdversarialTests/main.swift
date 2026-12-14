// SPDX-License-Identifier: GPL-3.0-or-later
//
// SpeedExtrapolator 独立对抗测试（独立 swiftc 编译；不碰生产源码）
// 构建：见 verify/speed_extrapolator_audit/adv/run.sh
// 关注：数值对抗 / 时间边界 / 乱序 / 不变量（NaN·inf·越界·崩溃）
//
// 分层：
//   [I-A] 生产可达域不变量（配置有限；now 有限） → 必须全部通过，硬要求
//   [I-B] 对抗扩展域（NaN/inf 配置；Date(±inf)/Date(nan)；乱序） → 记录契约漏洞
// 每个断言独立计分，失败不中断。

import Foundation

// ── 计分 ─────────────────────────────────────────────────────
var pass = 0, fail = 0
var hardFail = 0          // I-A 硬失败数（独立统计）
var section = "?"
func check(_ name: String, _ cond: Bool, _ detail: String = "", hard: Bool = false) {
    if cond { pass += 1; print("  ✓ \(name)") }
    else {
        fail += 1
        if hard { hardFail += 1 }
        let tag = hard ? "HARD-FAIL" : "soft-fail"
        print("  ✗ [\(tag)] \(name)  \(detail)")
    }
}
func ok(_ name: String, _ cond: Bool, _ detail: String = "") { check(name, cond, detail) }
func show(_ label: String, _ v: Double?) -> String {
    guard let v = v else { return "nil" }
    return "\(v)[finite=\(v.isFinite) nan=\(v.isNaN)]"
}
func approx(_ a: Double, _ b: Double, _ eps: Double = 1e-6) -> Bool {
    if a.isNaN || b.isNaN { return false }
    return abs(a - b) <= eps
}
let base = Date(timeIntervalSince1970: 1_700_000_000)
func at(_ s: Double) -> Date { base.addingTimeInterval(s) }
func D(_ s: Double) -> Date { Date(timeIntervalSince1970: s) }

// 有限配置下「生产可达域」的不变量：有限 + 在 [0,max]（带浮点余量）
func invariantFiniteInRange(_ e: SpeedExtrapolator, now: Date, maxV: Double,
                            _ name: String, line: Int = #line) {
    let v = e.estimatedSpeed(at: now)
    guard let v = v else { ok("\(name)@\(line): 非nil", false, "返回 nil"); return }
    ok("\(name)@\(line): 有限", v.isFinite, "v=\(v)")
    ok("\(name)@\(line): 范围[0,\(maxV)]", v >= -1e-6 * max(1, abs(maxV)) && v <= maxV + 1e-6 * max(1, abs(maxV)), "v=\(v)")
}

print("==================================================================")
print("SpeedExtrapolator 独立对抗测试")
print("==================================================================")

// ══════════════════════════════════════════════════════════════
// 组 N：数值对抗
// ══════════════════════════════════════════════════════════════
print("\n== 组 N1：极大/极小/特殊浮点速度 ==")
section = "N1"

do { // N1.1 1e308 单样本 → clamp 到 maxSpeed
    var e = SpeedExtrapolator(maxSpeedKmh: 300)
    e.recordValid(speed: 1e308, at: at(0))
    let v = e.estimatedSpeed(at: at(0)) ?? .nan
    ok("N1.1 1e308 被 clamp 到 300", approx(v, 300), "v=\(v)")
}
do { // N1.2 1e-300 单样本保留
    var e = SpeedExtrapolator(maxSpeedKmh: 300)
    e.recordValid(speed: 1e-300, at: at(0))
    let v = e.estimatedSpeed(at: at(0)) ?? .nan
    ok("N1.2 1e-300 精确保留(>0)", v > 0 && v < 1e-299, "v=\(v)")
}
do { // N1.3 subnormal 正数
    var e = SpeedExtrapolator(maxSpeedKmh: 300)
    let sub = Double.leastNonzeroMagnitude   // 5e-324, subnormal
    e.recordValid(speed: sub, at: at(0))
    let v = e.estimatedSpeed(at: at(0)) ?? .nan
    ok("N1.3 subnormal 精确保留", v == sub, "v=\(v) sub=\(sub)")
}
do { // N1.4 -0.0 被接受且不产生 -0 越界（-0 >= 0 为真）
    var e = SpeedExtrapolator(maxSpeedKmh: 300)
    e.recordValid(speed: -0.0, at: at(0))
    let v = e.estimatedSpeed(at: at(0)) ?? .nan
    ok("N1.4 -0.0 被接受(hasValidReading)", e.hasValidReading)
    ok("N1.4b -0.0 结果为 0（数值）", v == 0, "v=\(v)")
    ok("N1.4c -0.0 后续不回退", approx(e.estimatedSpeed(at: at(1)) ?? .nan, 0), "got \(show("", e.estimatedSpeed(at: at(1))))")
}
do { // N1.5 nan 速度被拒
    var e = SpeedExtrapolator()
    e.recordValid(speed: .nan, at: at(0))
    ok("N1.5 NaN 速度被拒(无读数)", !e.hasValidReading)
    ok("N1.5b NaN 后 est=nil", e.estimatedSpeed(at: at(0)) == nil)
}
do { // N1.6 +inf 速度被拒
    var e = SpeedExtrapolator()
    e.recordValid(speed: .infinity, at: at(0))
    ok("N1.6 +inf 速度被拒", !e.hasValidReading)
}
do { // N1.7 -inf 速度被拒
    var e = SpeedExtrapolator()
    e.recordValid(speed: -.infinity, at: at(0))
    ok("N1.7 -inf 速度被拒", !e.hasValidReading)
}
do { // N1.8 负速度被拒（-1e-300 也算负）
    var e = SpeedExtrapolator()
    e.recordValid(speed: -1e-300, at: at(0))
    ok("N1.8 负小量被拒", !e.hasValidReading)
}

print("\n== 组 N2：maxSpeedKmh 极端配置 ==")
section = "N2"
do { // N2.1 maxSpeed=1e-300（极小正）
    var e = SpeedExtrapolator(maxSpeedKmh: 1e-300)
    e.recordValid(speed: 100, at: at(0))
    e.recordValid(speed: 200, at: at(0.5))
    let v = e.estimatedSpeed(at: at(1)) ?? .nan
    ok("N2.1 maxSpeed=1e-300: 值有限", v.isFinite, "v=\(v)")
    ok("N2.1b maxSpeed=1e-300: <=max", v <= 1e-300 * (1 + 1e-9), "v=\(v)")
}
do { // N2.2 maxSpeed=1e308（极大）
    var e = SpeedExtrapolator(maxSpeedKmh: 1e308)
    e.recordValid(speed: 1e308, at: at(0))
    e.recordValid(speed: 1e308, at: at(0.5))
    let v = e.estimatedSpeed(at: at(1)) ?? .nan
    ok("N2.2 maxSpeed=1e308 恒定: 有限", v.isFinite, "v=\(v)")
    ok("N2.2b maxSpeed=1e308 恒定: ==1e308", v == 1e308, "v=\(v)")
}
do { // N2.3 maxSpeed=+inf（对抗配置）→ 契约漏洞：可返回 inf
    var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: .infinity, maxSpeedKmh: .infinity)
    e.recordValid(speed: 0, at: at(0))
    e.recordValid(speed: 1e308, at: at(1))
    let v = e.estimatedSpeed(at: at(10))
    ok("N2.3 maxSpeed=inf 时估计值为有限（不变量）", (v?.isFinite ?? false), "v=\(show("", v))")
}
do { // N2.4 maxSpeed=nan（对抗配置）
    var e = SpeedExtrapolator(maxSpeedKmh: .nan)
    e.recordValid(speed: 100, at: at(0))
    let v = e.estimatedSpeed(at: at(0))
    ok("N2.4 maxSpeed=nan 时不返回 NaN", !(v?.isNaN ?? false), "v=\(show("", v))")
    let v2 = e.estimatedSpeed(at: at(30))   // 超窗分支：返回 last=nan
    print("     [记录] N2.4b maxSpeed=nan 超窗分支 v=\(show("", v2))")
}
do { // N2.5 maxSpeed=-10（负配置）
    var e = SpeedExtrapolator(maxSpeedKmh: -10)
    e.recordValid(speed: 100, at: at(0))
    let v = e.estimatedSpeed(at: at(0))
    print("     [记录] N2.5 maxSpeed=-10 → v=\(show("", v))")
    ok("N2.5 maxSpeed 为负时结果仍在 [0,max] 或无意义但有限", (v?.isFinite ?? false), "v=\(show("", v))")
}

print("\n== 组 N3：sampleWindow / maxExtrapolation 极端 ==")
section = "N3"
do { // N3.1 sampleWindow=0，不同时刻
    var e = SpeedExtrapolator(sampleWindowSec: 0, maxExtrapolationSec: 2)
    e.recordValid(speed: 10, at: at(0))
    e.recordValid(speed: 20, at: at(1))
    let v = e.estimatedSpeed(at: at(1)) ?? .nan
    ok("N3.1 window=0 不崩溃且保持最后值=20", approx(v, 20), "v=\(v)")
}
do { // N3.2 sampleWindow=0，同刻多条 → 去重后应为保持
    var e = SpeedExtrapolator(sampleWindowSec: 0)
    e.recordValid(speed: 10, at: at(1))
    e.recordValid(speed: 20, at: at(1))
    let v = e.estimatedSpeed(at: at(1)) ?? .nan
    ok("N3.2 window=0 同刻: 最后值=20", approx(v, 20), "v=\(v)")
}
do { // N3.3 sampleWindow<0
    var e = SpeedExtrapolator(sampleWindowSec: -5)
    e.recordValid(speed: 10, at: at(0))
    e.recordValid(speed: 20, at: at(1))
    let v = e.estimatedSpeed(at: at(1)) ?? .nan
    ok("N3.3 window<0 不崩溃且有限", v.isFinite, "v=\(v)")
}
do { // N3.4 maxExtrapolationSec=0
    var e = SpeedExtrapolator(maxExtrapolationSec: 0)
    e.recordValid(speed: 0, at: at(0))
    e.recordValid(speed: 100, at: at(1))
    let v = e.estimatedSpeed(at: at(1)) ?? .nan
    ok("N3.4 maxExtrap=0 恰在 lastT: 返回 last=100", approx(v, 100), "v=\(v)")
    let v2 = e.estimatedSpeed(at: at(1.0.nextUp)) ?? .nan
    ok("N3.4b maxExtrap=0 略晚: 冻结=100", approx(v2, 100), "v=\(v2)")
}
do { // N3.5 maxExtrapolationSec<0
    var e = SpeedExtrapolator(maxExtrapolationSec: -5)
    e.recordValid(speed: 0, at: at(0))
    e.recordValid(speed: 100, at: at(1))
    let v = e.estimatedSpeed(at: at(1)) ?? .nan
    ok("N3.5 maxExtrap<0 不崩溃且有限", v.isFinite, "v=\(v)")
}
do { // N3.6 maxExtrapolationSec=+inf + 查询 Date(+inf) → NaN 路径
    var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: .infinity, maxSpeedKmh: 300)
    e.recordValid(speed: 60, at: at(0))
    e.recordValid(speed: 60, at: at(1))
    let v = e.estimatedSpeed(at: D(.infinity))
    ok("N3.6 maxExtrap=inf & now=Date(+inf) → 有限（不变量）", (v?.isFinite ?? false), "v=\(show("", v))")
    // 同路径的有限 now 对照：应正常
    let v0 = e.estimatedSpeed(at: at(5))
    ok("N3.6b maxExtrap=inf & now=at(5) 正常=60", approx(v0 ?? .nan, 60), "v=\(show("", v0))")
}
do { // N3.7 maxExtrap=+inf + 查询 Date(-inf) / Date(nan)
    var e = SpeedExtrapolator(maxExtrapolationSec: .infinity)
    e.recordValid(speed: 60, at: at(0))
    e.recordValid(speed: 60, at: at(1))
    let vn = e.estimatedSpeed(at: D(-.infinity))
    let vnan = e.estimatedSpeed(at: D(.nan))
    print("     [记录] maxExtrap=inf & now=Date(-inf) → \(show("", vn))")
    print("     [记录] maxExtrap=inf & now=Date(nan) → \(show("", vnan))")
    ok("N3.7 now=Date(-inf) 有限", (vn?.isFinite ?? false), "v=\(show("", vn))")
    ok("N3.7b now=Date(nan) 有限", (vnan?.isFinite ?? false), "v=\(show("", vnan))")
}

// ══════════════════════════════════════════════════════════════
// 组 T：时间对抗
// ══════════════════════════════════════════════════════════════
print("\n== 组 T1：查询时刻边界（lastT / lastT+maxExtrap） ==")
section = "T1"
do { // 斜率 +20：0@0, 0.5@10, 1.0@20；lastT=1.0 last=20 maxExtrap=2
    var e = SpeedExtrapolator(sampleWindowSec: 10, maxExtrapolationSec: 2, maxSpeedKmh: 300)
    e.recordValid(speed: 0, at: at(0))
    e.recordValid(speed: 10, at: at(0.5))
    e.recordValid(speed: 20, at: at(1.0))
    // Date 在 1.7e9 量级的真实 1 ulp ≈ 2.38e-7s；用 Date 自身的 nextUp 偏移，
    // 避免 base.addingTimeInterval 把 3.0.nextUp 舍入回 3.0（断言构造错误）。
    let lastDate = at(1.0)
    let dateUlp = lastDate.timeIntervalSince1970.nextUp - lastDate.timeIntervalSince1970
    let edgeDate = at(3.0)
    let edgeUlp = edgeDate.timeIntervalSince1970.nextUp - edgeDate.timeIntervalSince1970
    // 查询 lastT 之前 1ulp：elapsed=max(0,负)=0 → == last=20
    let before = e.estimatedSpeed(at: lastDate.addingTimeInterval(-dateUlp)) ?? .nan
    ok("T1.1 略早于 lastT(1 Date-ulp=\(dateUlp)) → 20", approx(before, 20), "v=\(before)")
    let exact = e.estimatedSpeed(at: at(1.0)) ?? .nan
    ok("T1.2 恰在 lastT → 20", approx(exact, 20), "v=\(exact)")
    // 恰在 lastT+maxExtrap = 3.0：elapsed==2.0，不 >2 → 仍外推：20+20*2=60
    let edge = e.estimatedSpeed(at: at(3.0)) ?? .nan
    ok("T1.3 恰在 lastT+maxExtrap → 60（含边界仍外推）", approx(edge, 60), "v=\(edge)")
    // 略晚 1 Date-ulp(≈\(edgeUlp))：elapsed>2 → 冻结 20（未冻结则为 60+）
    let justOver = e.estimatedSpeed(at: edgeDate.addingTimeInterval(edgeUlp)) ?? .nan
    ok("T1.4 略晚 lastT+maxExtrap 1ulp → 冻结 20", approx(justOver, 20), "v=\(justOver)")
    // 时间倒退到 lastT 之后很远再正向：无状态，纯函数，应一致
    _ = e.estimatedSpeed(at: at(2.0))
    let backFwd = e.estimatedSpeed(at: at(3.0)) ?? .nan
    ok("T1.5 先查中间再查边界 结果一致=60", approx(backFwd, 60), "v=\(backFwd)")
    // 很久以后仍冻结
    ok("T1.6 很久以后冻结=20", approx(e.estimatedSpeed(at: at(1e6)) ?? .nan, 20), "got \(show("", e.estimatedSpeed(at: at(1e6))))")
}
do { // maxExtrap=2, 在 lastT+sampleWindow 边界附近（lastT 也在窗口外，样本已被裁）
    var e = SpeedExtrapolator(sampleWindowSec: 1.0, maxExtrapolationSec: 5.0, maxSpeedKmh: 300)
    e.recordValid(speed: 40, at: at(0))
    e.recordValid(speed: 60, at: at(1.0))
    // lastT=1.0, sampleWindow=1.0。查 lastT+sampleWindow=2.0：
    //  - 外推窗口 5s 未超
    //  - 但样本仍在 samples（记录时不会随时间流逝自动裁剪，只有新 record 触发 prune）
    //  → 斜率仍可用（这不是时间相关裁剪，是 record 驱动），检查不崩、有限
    invariantFiniteInRange(e, now: at(2.0), maxV: 300, "T2.1 lastT+window 边界")
    invariantFiniteInRange(e, now: at(6.0), maxV: 300, "T2.2 lastT+maxExtrap 边界")
}

print("\n== 组 T2：时间倒退后再正向（record 乱序） ==")
section = "T2"
do {
    var e = SpeedExtrapolator(sampleWindowSec: 10, maxExtrapolationSec: 2, maxSpeedKmh: 300)
    e.recordValid(speed: 10, at: at(5))   // 记晚
    e.recordValid(speed: 20, at: at(1))   // 记早 → lastT=1, last=20
    let v = e.estimatedSpeed(at: at(1)) ?? .nan
    ok("T2.1 倒退记录后 est@lastT=20", approx(v, 20), "v=\(v)")
    let v2 = e.estimatedSpeed(at: at(1.5)) ?? .nan
    // 斜率由 samples[0]=t5@10 与 samples[1]=t1@20 拟合 = (20-10)/(1-5) = -2.5
    // elapsed=0.5 → 20 + (-2.5)*0.5 = 18.75
    ok("T2.2 倒退记录后 外推有限", v2.isFinite, "v=\(v2)")
    print("     [记录] T2.2 倒退(5@10,1@20) est@1.5=\(v2)")
    invariantFiniteInRange(e, now: at(1.5), maxV: 300, "T2.3 倒退 record 后不变量")
}

print("\n== 组 T3：Date 为 ±inf / nan ==")
section = "T3"
do { // 记录 Date(nan)
    var e = SpeedExtrapolator(maxSpeedKmh: 300)
    e.recordValid(speed: 10, at: at(0))
    e.recordValid(speed: 20, at: D(.nan))
    let v = e.estimatedSpeed(at: at(1))
    print("     [记录] 样本含 Date(nan) → est@1=\(show("", v))")
    ok("T3.1 样本含 Date(nan) 不崩溃且有限", (v?.isFinite ?? false), "v=\(show("", v))")
}
do { // 记录 Date(±inf)
    var e = SpeedExtrapolator(maxSpeedKmh: 300)
    e.recordValid(speed: 10, at: D(-.infinity))
    e.recordValid(speed: 20, at: at(0))
    let v = e.estimatedSpeed(at: at(1))
    print("     [记录] 样本含 Date(-inf) → est@1=\(show("", v))")
    ok("T3.2 样本含 Date(-inf) 不崩溃且有限", (v?.isFinite ?? false), "v=\(show("", v))")
}
do { // lastT=-inf + maxExtrap=inf → elapsed=inf
    var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: .infinity)
    e.recordValid(speed: 50, at: D(-.infinity))
    e.recordValid(speed: 50, at: D(-.infinity))
    let v = e.estimatedSpeed(at: at(5))
    print("     [记录] lastT=-inf 斜率0 now=at(5) → \(show("", v))")
    ok("T3.3 lastT=-inf & maxExtrap=inf: 有限", (v?.isFinite ?? false), "v=\(show("", v))")
}

// ══════════════════════════════════════════════════════════════
// 组 S：样本序列对抗
// ══════════════════════════════════════════════════════════════
print("\n== 组 S1：100 个样本同刻 ==")
section = "S1"
do {
    var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: 2, maxSpeedKmh: 300)
    for i in 0..<100 { e.recordValid(speed: Double(i) * 3.0, at: at(1.0)) }
    let v = e.estimatedSpeed(at: at(1.0)) ?? .nan
    ok("S1.1 100 同刻: 保持最后值=297（去重后无法拟斜率）", approx(v, 297), "v=\(v)")
    ok("S1.2 100 同刻: 有限", v.isFinite, "v=\(v)")
    ok("S1.3 100 同刻: 范围", v >= 0 && v <= 300, "v=\(v)")
    // 未来时刻
    let v2 = e.estimatedSpeed(at: at(2.0)) ?? .nan
    ok("S1.4 100 同刻 未来: 保持=297", approx(v2, 297), "v=\(v2)")
}
do { // 100 同刻 + 1 个不同刻（混合）
    var e = SpeedExtrapolator(sampleWindowSec: 5, maxExtrapolationSec: 2, maxSpeedKmh: 300)
    for i in 0..<100 { e.recordValid(speed: 50 + Double(i % 3), at: at(1.0)) }
    e.recordValid(speed: 100, at: at(2.0))
    let v = e.estimatedSpeed(at: at(2.0)) ?? .nan
    ok("S1.5 100同刻+1不同刻: 保持=100", approx(v, 100), "v=\(v)")
    invariantFiniteInRange(e, now: at(2.5), maxV: 300, "S1.6 混合样本")
}

print("\n== 组 S2：样本时间乱序 ==")
section = "S2"
do {
    var e = SpeedExtrapolator(sampleWindowSec: 10, maxExtrapolationSec: 2, maxSpeedKmh: 300)
    e.recordValid(speed: 100, at: at(10))   // 先晚
    e.recordValid(speed: 0, at: at(0))      // 后早
    let v = e.estimatedSpeed(at: at(0)) ?? .nan
    ok("S2.1 乱序(10@100,0@0): est@lastT=0", approx(v, 0), "v=\(v)")
    // 斜率 = (0-100)/(0-10) = +10 km/h/s（时间轴倒了，符号翻转）
    let v1 = e.estimatedSpeed(at: at(1)) ?? .nan
    print("     [记录] S2.2 乱序 slope≈? est@1=\(v1)")
    ok("S2.2 乱序: 结果有限且在范围", v1.isFinite && v1 >= -1e-6 && v1 <= 300 + 1e-6, "v=\(v1)")
    // 关键：乱序导致的「未来成过去」，q=5 时应为 0+10*5=50 还是别的？
    invariantFiniteInRange(e, now: at(5), maxV: 300, "S2.3 乱序 q=5")
}
do { // 乱序 + 断崖，检查不越界
    var e = SpeedExtrapolator(sampleWindowSec: 10, maxExtrapolationSec: 2, maxSpeedKmh: 300)
    e.recordValid(speed: 0, at: at(10))
    e.recordValid(speed: 300, at: at(0))
    // 斜率 = (300-0)/(0-10) = -30
    invariantFiniteInRange(e, now: at(0.0), maxV: 300, "S2.4 乱序断崖 q=0")
    invariantFiniteInRange(e, now: at(1.0), maxV: 300, "S2.5 乱序断崖 q=1")
    invariantFiniteInRange(e, now: at(2.0), maxV: 300, "S2.6 乱序断崖 q=2")
}
do { // 乱序 + 窗口：先 t=10，再 t=0（window=2），验证裁剪与 lastT
    var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: 2, maxSpeedKmh: 300)
    e.recordValid(speed: 100, at: at(10))
    e.recordValid(speed: 0, at: at(0))
    invariantFiniteInRange(e, now: at(0), maxV: 300, "S2.7 window=2 乱序 q=0")
    invariantFiniteInRange(e, now: at(10), maxV: 300, "S2.8 window=2 乱序 q=10")
}

print("\n== 组 S3：同刻度连续不同速度 ==")
section = "S3"
do {
    var e = SpeedExtrapolator(maxSpeedKmh: 300)
    e.recordValid(speed: 10, at: at(0))
    e.recordValid(speed: 300, at: at(0))
    e.recordValid(speed: 0, at: at(0))
    let v = e.estimatedSpeed(at: at(1)) ?? .nan
    ok("S3.1 同刻 10,300,0: 保持最后=0", approx(v, 0), "v=\(v)")
}
do { // 同刻 + 之后不同刻形成 2 点 → 可能使用同刻中的第一条
    var e = SpeedExtrapolator(maxSpeedKmh: 300)
    e.recordValid(speed: 10, at: at(0))
    e.recordValid(speed: 300, at: at(0))
    e.recordValid(speed: 100, at: at(1))
    let v = e.estimatedSpeed(at: at(1)) ?? .nan
    ok("S3.2 同刻两条+1s后: est@lastT=100", approx(v, 100), "v=\(v)")
    // 斜率用 samples[0]=0@10 与 t1=100 → 90，外推 0.5s → 145
    let v2 = e.estimatedSpeed(at: at(1.5)) ?? .nan
    print("     [记录] S3.2b 同刻10/300+1s@100: est@1.5=\(v2)")
    ok("S3.2b 结果有限且范围", v2.isFinite && v2 >= 0 && v2 <= 300, "v=\(v2)")
}

// ══════════════════════════════════════════════════════════════
// 组 S4：sampleWindowSec 是否在查询时刻生效（陈旧趋势外推）
// ══════════════════════════════════════════════════════════════
print("\n== 组 S4：样本窗口在查询时刻的裁剪语义 ==")
section = "S4"
do {
    // window=1s, maxExtrap=100s。记录 0/0.5/1 三个样本后，OCR 失效 49 秒。
    // 语义：sampleWindowSec 的本意是"只用最近 1s 的样本，避免用陈旧趋势外推"。
    // 若查询时刻也按 now 裁剪窗口，t=50 时窗口=[49,50] 内无样本 → 应保持 20。
    var e = SpeedExtrapolator(sampleWindowSec: 1.0, maxExtrapolationSec: 100.0, maxSpeedKmh: 300)
    e.recordValid(speed: 0, at: at(0))
    e.recordValid(speed: 10, at: at(0.5))
    e.recordValid(speed: 20, at: at(1.0))
    let v = e.estimatedSpeed(at: at(50.0)) ?? .nan
    print("     [记录] S4.1 window=1s 查询 t=50（间隔49s）→ \(show("", v))")
    // 外推期内（49s < maxExtrap 100s）用了 49 秒前的样本；若窗口生效应≈20（保持）
    check("S4.1 查询时 sampleWindow 生效（陈旧样本不用于外推，≈20）", approx(v, 20, 0.5),
       "实际 \(v)（超出最后真实值 20 达 \(v - 20) km/h；因 maxSpeed=300 被 clamp）",
       hard: false)
    // 对照：若不裁剪，纯线性外推值应为 20+20*49=1000
    let expectedIfStale = 20.0 + 20.0 * 49.0
    print("     [记录] S4.1b 若用陈旧样本线性外推应为 \(expectedIfStale)，clamp 后 300；实际 \(v)")
}
do {
    // 同一窗口语义下的正常量级对照（间隔 < window，应该外推）
    var e = SpeedExtrapolator(sampleWindowSec: 2.0, maxExtrapolationSec: 5.0, maxSpeedKmh: 300)
    e.recordValid(speed: 0, at: at(0))
    e.recordValid(speed: 10, at: at(0.5))
    let v = e.estimatedSpeed(at: at(1.5)) ?? .nan   // elapsed=1.0, 窗口内
    ok("S4.2 window 内正常外推（斜率20，1s→30）", approx(v, 30, 0.5), "v=\(v)")
}

// ══════════════════════════════════════════════════════════════
// 组 S5：乱序导致的外推非单调跳变
// ══════════════════════════════════════════════════════════════
print("\n== 组 S5：乱序 → 外推期内下降、超窗后跳回（非单调） ==")
section = "S5"
do {
    var e = SpeedExtrapolator(sampleWindowSec: 10, maxExtrapolationSec: 2, maxSpeedKmh: 300)
    e.recordValid(speed: 0, at: at(10))    // 先记晚的（慢）
    e.recordValid(speed: 300, at: at(0))   // 后记早的（快）→ last=300, lastT=0
    // 斜率 = (300-0)/(0-10) = -30 km/h/s（时间轴颠倒导致符号翻转）
    let v0 = e.estimatedSpeed(at: at(0)) ?? .nan
    let v1 = e.estimatedSpeed(at: at(1)) ?? .nan
    let v1b9 = e.estimatedSpeed(at: at(1.999999)) ?? .nan
    let v2 = e.estimatedSpeed(at: at(2.0)) ?? .nan       // 含边界仍外推
    let v2p = e.estimatedSpeed(at: at(2.001)) ?? .nan    // 超窗 → 冻结 300
    print("     [记录] 乱序(10@0,0@300): q=0→\(v0), q=1→\(v1), q=1.999999→\(v1b9), q=2.0→\(v2), q=2.001→\(v2p)")
    check("S5.1 乱序斜率符号翻转（应非下降，避免虚假减速）",
       !(v1 < v0 - 1e-6), "v0=\(v0) v1=\(v1)（外推期内下降 → 虚假减速）", hard: false)
    check("S5.2 乱序外推应单调（超窗跳回不应高于窗前）",
       approx(v2, v2p, 1e-6) || v2p <= v2 + 1e-6, "q=2.0→\(v2) q=2.001→\(v2p)（跳变）", hard: false)
}

// ══════════════════════════════════════════════════════════════
// 组 F：有限随机 fuzz（含均值 NaN 触发路径）
// ══════════════════════════════════════════════════════════════
print("\n== 组 F1：有限随机 fuzz 不变量 ==")
section = "F1"

// 参数：argv[1]=seed（默认 0xC0FFEE），argv[2]=F1 迭代数（默认 300）
let cliSeed = CommandLine.arguments.count > 1 ? (UInt64(CommandLine.arguments[1]) ?? 0xC0FFEE) : 0xC0FFEE
let cliIters = CommandLine.arguments.count > 2 ? (Int(CommandLine.arguments[2]) ?? 300) : 300
print("     [参数] seed=\(cliSeed) F1Iters=\(cliIters)")

var rngState: UInt64 = cliSeed
func nextRand() -> UInt64 {
    rngState &+= 0x9E3779B97F4A7C15
    var z = rngState
    z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
    z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
    return z ^ (z >> 31)
}
func randDouble(_ lo: Double, _ hi: Double) -> Double {
    let u = Double(nextRand() >> 11) / Double(1 << 53)
    return lo + u * (hi - lo)
}

var fuzzAsserts = 0
do {
    let iters = cliIters
    for it in 0..<iters {
        let maxV = [1.0, 100.0, 300.0][Int(nextRand() % 3)]
        let win = randDouble(0.0, 3.0)
        let maxE = randDouble(0.0, 3.0)
        var e = SpeedExtrapolator(sampleWindowSec: win, maxExtrapolationSec: maxE,
                                  maxSpeedKmh: maxV, minSamplesForSlope: Int(nextRand() % 4) + 1)
        // 递增时间 0..n
        var cursor = 0.0
        var lastSpeed: Double? = nil
        var lastT = 0.0
        let n = Int(nextRand() % 8)
        for _ in 0..<n {
            cursor += randDouble(0.0, 1.5)
            // 偶发极端值
            let roll = nextRand() % 20
            var sp: Double
            if roll == 0 { sp = 1e308 }
            else if roll == 1 { sp = 1e-300 }
            else if roll == 2 { sp = -0.0 }
            else if roll == 3 { sp = Double.leastNonzeroMagnitude }
            else { sp = randDouble(0, maxV + 50) }
            e.recordValid(speed: sp, at: at(cursor))
            lastSpeed = min(sp, maxV)   // sp>=0 均合法
            lastT = cursor
        }
        // 查询若干时刻（含边界、极端时间）
        let queries: [Double] = [
            cursor + randDouble(-2.0, 4.0),
            lastT,
            lastT + maxE,
            lastT + maxE + 1.0,
            lastT + win,
            randDouble(-1e6, 1e6),
        ]
        for q in queries {
            fuzzAsserts += 1
            let v = e.estimatedSpeed(at: at(q))
            if lastSpeed == nil {
                ok("F1 it\(it): 无样本应 nil", v == nil, "got \(show("", v))")
                continue
            }
            guard let vv = v else { ok("F1 it\(it): 有样本不应 nil", false); continue }
            ok("F1 it\(it) q=\(q): 有限", vv.isFinite, "v=\(vv)")
            ok("F1 it\(it) q=\(q): 范围[0,\(maxV)]", vv >= -1e-6 && vv <= maxV + 1e-6, "v=\(vv)")
        }
        // 冻结：超窗后 >= lastT+maxE+1 应相等
        if let ls = lastSpeed {
            let a = e.estimatedSpeed(at: at(lastT + maxE + 1.0)) ?? .nan
            let b = e.estimatedSpeed(at: at(lastT + maxE + 50.0)) ?? .nan
            fuzzAsserts += 2
            ok("F1 it\(it): 超窗冻结两值相等", approx(a, b, 1e-9), "a=\(a) b=\(b)")
            ok("F1 it\(it): 超窗冻结==最后值", approx(a, ls, 1e-6), "a=\(a) ls=\(ls)")
        }
        // reset
        e.reset()
        fuzzAsserts += 1
        ok("F1 it\(it): reset 清空", e.estimatedSpeed(at: at(0)) == nil && !e.hasValidReading)
    }
}

print("\n== 组 F2：对抗配置定向族（已知非有限路径计数） ==")
section = "F2"
do {
    // 族 A：maxExtrap=+inf + 恒定车速(slope=0) + 查询 Date(+inf) → elapsed=inf，0*inf=NaN
    var famA_total = 0, famA_nan = 0
    for it in 0..<40 {
        var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: .infinity, maxSpeedKmh: 300)
        let constSpeed = Double(it % 7) * 10.0     // 恒定
        e.recordValid(speed: constSpeed, at: at(0))
        e.recordValid(speed: constSpeed, at: at(1))
        famA_total += 1
        let v = e.estimatedSpeed(at: D(.infinity))
        if v?.isNaN ?? false { famA_nan += 1 }
        if it == 0 { print("     [记录] 族A it0 恒定\(constSpeed) now=Date(+inf) → \(show("", v))") }
    }
    check("F2.A maxExtrap=inf·slope0·now=+inf 不返回 NaN", famA_nan == 0,
          "\(famA_nan)/\(famA_total) 次返回 NaN（0×∞）", hard: false)

    // 族 B：maxSpeed=+inf + 陡增速度 + 远未来 → 投影溢出 inf
    var famB_total = 0, famB_inf = 0
    for it in 0..<40 {
        var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: .infinity, maxSpeedKmh: .infinity)
        let s0 = 1e307 * Double(1 + it % 5)
        e.recordValid(speed: 0, at: at(0))
        e.recordValid(speed: s0, at: at(0.5))
        famB_total += 1
        let v = e.estimatedSpeed(at: at(100))
        if let v = v, !v.isFinite { famB_inf += 1; if famB_inf <= 3 { print("     [记录] 族B it\(it) s0=\(s0) → \(show("", v))") } }
    }
    check("F2.B maxSpeed=inf·陡斜率·远未来 不返回 inf", famB_inf == 0,
          "\(famB_inf)/\(famB_total) 次返回非有限", hard: false)

    // 族 C：lastT=Date(-inf) + maxExtrap=+inf + 斜率0 + 有限 now → elapsed=inf，0*inf=NaN
    var famC_total = 0, famC_nan = 0
    for it in 0..<20 {
        var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: .infinity, maxSpeedKmh: 300)
        e.recordValid(speed: 50, at: D(-.infinity))
        e.recordValid(speed: 50, at: D(-.infinity))
        famC_total += 1
        let v = e.estimatedSpeed(at: at(Double(it)))
        if v?.isNaN ?? false { famC_nan += 1 }
        if it == 0 { print("     [记录] 族C lastT=-inf now=at(0) → \(show("", v))") }
    }
    check("F2.C lastT=-inf·slope0·有限now 不返回 NaN", famC_nan == 0,
          "\(famC_nan)/\(famC_total) 次返回 NaN", hard: false)
}

// ══════════════════════════════════════════════════════════════
// 汇总
// ══════════════════════════════════════════════════════════════
print("\n==================================================================")
print("结果：\(pass) 通过 / \(fail) 失败（fuzz 断言 \(fuzzAsserts) 条）")
print("其中 HARD-FAIL（有限配置·生产可达域不变量被破）：\(hardFail)")
print("==================================================================")
exit(hardFail > 0 ? 2 : (fail > 0 ? 1 : 0))
