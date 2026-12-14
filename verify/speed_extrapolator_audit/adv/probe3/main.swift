// 探针 3：乱序、裁剪、同刻、-inf 基准、maxExtrap=0 等路径
import Foundation

func show(_ label: String, _ v: Double?) {
    if let v = v { print("\(label): \(v)  finite=\(v.isFinite) nan=\(v.isNaN)") }
    else { print("\(label): nil") }
}
let base = Date(timeIntervalSince1970: 1_700_000_000)
func at(_ s: Double) -> Date { base.addingTimeInterval(s) }
func D(_ s: Double) -> Date { Date(timeIntervalSince1970: s) }

// 1) lastT = -inf，斜率恰好 0，maxExtrap=inf，now 有限 → elapsed=inf
do {
    var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: .infinity)
    e.recordValid(speed: 50, at: D(-.infinity))
    e.recordValid(speed: 50, at: D(-.infinity))   // 同刻
    show("1: lastT=-inf 斜率0 now=at(5)", e.estimatedSpeed(at: at(5)))
}
do {
    var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: .infinity)
    e.recordValid(speed: 50, at: D(-.infinity))
    e.recordValid(speed: 50, at: at(0))
    e.recordValid(speed: 50, at: D(-.infinity))   // 最后一次把 lastT 拉回 -inf
    show("1b: 最后一条 lastT=-inf 斜率0 now=at(5)", e.estimatedSpeed(at: at(5)))
}

// 2) 乱序：先晚后早，查询各时刻
do {
    var e = SpeedExtrapolator(sampleWindowSec: 10, maxExtrapolationSec: 2, maxSpeedKmh: 300)
    e.recordValid(speed: 100, at: at(10))   // 先记晚的
    e.recordValid(speed: 0, at: at(0))      // 再记早的 → lastT 退回 0
    for q in [-1.0, 0.0, 1.0, 5.0, 10.0, 11.0] {
        show("2: 乱序(10@100,0@0) q=\(q)", e.estimatedSpeed(at: at(q)))
    }
}
// 3) 乱序加剧：t=10@0 先, 再 t=0@300 → 负斜率，lastT 早
do {
    var e = SpeedExtrapolator(sampleWindowSec: 10, maxExtrapolationSec: 2, maxSpeedKmh: 300)
    e.recordValid(speed: 0, at: at(10))
    e.recordValid(speed: 300, at: at(0))
    for q in [0.0, 0.5, 1.0, 1.5, 2.0, 3.0] {
        show("3: 乱序(10@0,0@300) q=\(q)", e.estimatedSpeed(at: at(q)))
    }
}
// 4) 时间倒退后再正向（三次记录 5→1→8）
do {
    var e = SpeedExtrapolator(sampleWindowSec: 10, maxExtrapolationSec: 2, maxSpeedKmh: 300)
    e.recordValid(speed: 10, at: at(5))
    e.recordValid(speed: 20, at: at(1))
    e.recordValid(speed: 30, at: at(8))
    for q in [8.0, 9.0, 10.0] { show("4: 5→1→8 q=\(q)", e.estimatedSpeed(at: at(q))) }
}
// 5) 乱序 + 窗口裁剪：window=2，先 t=10，再 t=0
do {
    var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: 2, maxSpeedKmh: 300)
    e.recordValid(speed: 100, at: at(10))  // cutoff=8
    e.recordValid(speed: 0, at: at(0))     // cutoff=-2，不清 10 的样本；lastT=0
    for q in [0.0, 5.0, 10.0, 10.5] { show("5: window=2 乱序 q=\(q)", e.estimatedSpeed(at: at(q))) }
}
// 6) 100 个样本全同刻
do {
    var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: 2, maxSpeedKmh: 300)
    for i in 0..<100 { e.recordValid(speed: Double(i) * 3.0, at: at(1.0)) }
    let v = e.estimatedSpeed(at: at(1.0))
    show("6: 100 同刻 est@1", v)
    show("6b: 100 同刻 est@2", e.estimatedSpeed(at: at(2.0)))
}
// 7) 单点反复 record 同一时刻不同速度（夹时间）
do {
    var e = SpeedExtrapolator()
    e.recordValid(speed: 10, at: at(0))
    e.recordValid(speed: 300, at: at(0))
    e.recordValid(speed: 0, at: at(0))
    show("7: 同刻 10,300,0 est@1", e.estimatedSpeed(at: at(1)))
}
// 8) maxExtrapolationSec = 0
do {
    var e = SpeedExtrapolator(maxExtrapolationSec: 0)
    e.recordValid(speed: 0, at: at(0))
    e.recordValid(speed: 100, at: at(1))
    show("8: maxExtrap=0 q=1", e.estimatedSpeed(at: at(1)))
    show("8b: maxExtrap=0 q=1+ulp", e.estimatedSpeed(at: at(1.0.nextUp)))
}
// 9) maxExtrap 负
do {
    var e = SpeedExtrapolator(maxExtrapolationSec: -5)
    e.recordValid(speed: 0, at: at(0))
    e.recordValid(speed: 100, at: at(1))
    show("9: maxExtrap=-5 q=1", e.estimatedSpeed(at: at(1)))
}
// 10) maxSpeed 极小正数
do {
    var e = SpeedExtrapolator(maxSpeedKmh: 1e-300)
    e.recordValid(speed: 100, at: at(0))
    e.recordValid(speed: 200, at: at(0.5))
    show("10: maxSpeed=1e-300 est@1", e.estimatedSpeed(at: at(1)))
}
// 11) 1e308 速度 + maxSpeed 1e308
do {
    var e = SpeedExtrapolator(maxSpeedKmh: 1e308)
    e.recordValid(speed: 1e308, at: at(0))
    e.recordValid(speed: 1e308, at: at(0.5))
    show("11: maxSpeed=1e308 恒定 est@1", e.estimatedSpeed(at: at(1)))
}
// 12) 1e308 + 增长斜率 → 溢出
do {
    var e = SpeedExtrapolator(maxSpeedKmh: 1e308)
    e.recordValid(speed: 5e307, at: at(0))
    e.recordValid(speed: 1e308, at: at(0.5))
    show("12: 斜率溢出 est@1", e.estimatedSpeed(at: at(1)))
}
// 13) sampleWindow=0 同刻多值
do {
    var e = SpeedExtrapolator(sampleWindowSec: 0)
    e.recordValid(speed: 10, at: at(1))
    e.recordValid(speed: 20, at: at(1))
    show("13: window=0 同刻 est@1", e.estimatedSpeed(at: at(1)))
}
