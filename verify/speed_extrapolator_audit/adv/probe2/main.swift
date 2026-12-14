// 探针 2：直接对生产结构体做可疑路径探测（不做断言，只打印真实输出）
import Foundation

func show(_ label: String, _ v: Double?) {
    if let v = v {
        print("\(label): \(v)  finite=\(v.isFinite) nan=\(v.isNaN) sign=\(v.sign)")
    } else {
        print("\(label): nil")
    }
}
print("max(nan, 0) =", max(Double.nan, 0.0), " nan=", max(Double.nan, 0.0).isNaN)
print("min(nan, 300) =", min(Double.nan, 300.0), " nan=", min(Double.nan, 300.0).isNaN)
print("min(max(nan,0),300) =", min(max(Double.nan, 0.0), 300.0), " nan=", min(max(Double.nan, 0.0), 300.0).isNaN)

let base = Date(timeIntervalSince1970: 1_700_000_000)
func at(_ s: Double) -> Date { base.addingTimeInterval(s) }

// 1) maxExtrap=inf, 恒定车速 → slope=0；查询 Date(+inf) → 0*inf
do {
    var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: .infinity, maxSpeedKmh: 300)
    e.recordValid(speed: 60, at: at(0))
    e.recordValid(speed: 60, at: at(1))
    show("A: maxExtrap=inf, query Date(+inf)", e.estimatedSpeed(at: Date(timeIntervalSince1970: .infinity)))
    show("A2: maxExtrap=inf, query Date(-inf)", e.estimatedSpeed(at: Date(timeIntervalSince1970: -.infinity)))
    show("A3: maxExtrap=inf, query Date(nan)", e.estimatedSpeed(at: Date(timeIntervalSince1970: .nan)))
}

// 2) maxExtrap=inf, 正斜率, maxSpeed=inf, 查询远未来
do {
    var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: .infinity, maxSpeedKmh: .infinity)
    e.recordValid(speed: 0, at: at(0))
    e.recordValid(speed: 1e308, at: at(1))
    show("B: maxSpeed=inf slope=1e308, now=+10", e.estimatedSpeed(at: at(10)))
    show("B2: maxSpeed=inf slope=1e308, now=Date(inf)", e.estimatedSpeed(at: Date(timeIntervalSince1970: .infinity)))
}

// 3) maxSpeed=inf, 有限外推窗口内的有限 now（投影是否正常 clamp）
do {
    var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: 2, maxSpeedKmh: .infinity)
    e.recordValid(speed: 0, at: at(0))
    e.recordValid(speed: 1e308, at: at(0.1))
    show("C: maxSpeed=inf, 陡斜率 now=+1", e.estimatedSpeed(at: at(1)))
}

// 4) maxSpeed=nan
do {
    var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: 2, maxSpeedKmh: .nan)
    e.recordValid(speed: 100, at: at(0))
    show("D: maxSpeed=nan 单样本 est", e.estimatedSpeed(at: at(0)))
    show("D2: maxSpeed=nan 单样本 +1s", e.estimatedSpeed(at: at(1)))
}

// 5) maxSpeed 负数
do {
    var e = SpeedExtrapolator(maxSpeedKmh: -10)
    e.recordValid(speed: 100, at: at(0))
    show("E: maxSpeed=-10 est@0", e.estimatedSpeed(at: at(0)))
    show("E2: maxSpeed=-10 est@1", e.estimatedSpeed(at: at(1)))
}

// 6) -0.0
do {
    var e = SpeedExtrapolator()
    e.recordValid(speed: -0.0, at: at(0))
    let v = e.estimatedSpeed(at: at(0))
    show("F: speed=-0.0 est", v)
    print("F2: hasValidReading=", e.hasValidReading, " v==0:", (v ?? .nan) == 0)
}

// 7) Date(-inf) 记录点 + 无限窗口 + 恒定速度 → elapsed=inf, slope=0
do {
    var e = SpeedExtrapolator(maxExtrapolationSec: .infinity)
    e.recordValid(speed: 50, at: Date(timeIntervalSince1970: -.infinity))
    e.recordValid(speed: 50, at: at(0))
    show("G: 样本含 Date(-inf), 恒定, now=at(5)", e.estimatedSpeed(at: at(5)))
}

// 8) Date(nan) 作为样本
do {
    var e = SpeedExtrapolator()
    e.recordValid(speed: 10, at: at(0))
    e.recordValid(speed: 20, at: Date(timeIntervalSince1970: .nan))
    show("H: 样本含 Date(nan), now=at(1)", e.estimatedSpeed(at: at(1)))
}

// 9) 时间乱序 + 断崖：t=2@0 先记，再 t=0@300
do {
    var e = SpeedExtrapolator(sampleWindowSec: 10, maxExtrapolationSec: 2, maxSpeedKmh: 300)
    e.recordValid(speed: 0, at: at(2))
    e.recordValid(speed: 300, at: at(0))
    let a = e.estimatedSpeed(at: at(2.0))
    let b = e.estimatedSpeed(at: at(2.0.nextUp))
    show("I: 乱序 cliff at elapsed=2.0", a)
    show("I2: 乱序 cliff at elapsed=2.0+ulp", b)
}

// 10) sampleWindow=0 / 负
do {
    var e = SpeedExtrapolator(sampleWindowSec: 0)
    e.recordValid(speed: 10, at: at(0))
    e.recordValid(speed: 20, at: at(1))
    show("J: window=0 est@1", e.estimatedSpeed(at: at(1)))
}
do {
    var e = SpeedExtrapolator(sampleWindowSec: -1)
    e.recordValid(speed: 10, at: at(0))
    e.recordValid(speed: 20, at: at(1))
    show("J2: window=-1 est@1", e.estimatedSpeed(at: at(1)))
}

// 11) 极端时间差：Date(-1e308) 与 Date(1e308)（差值溢出为 inf）
do {
    var e = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: 2)
    e.recordValid(speed: 10, at: Date(timeIntervalSince1970: -1e308))
    e.recordValid(speed: 20, at: Date(timeIntervalSince1970: 1e308))
    show("K: 样本时间差溢出, now=at(2)", e.estimatedSpeed(at: at(2)))
}
