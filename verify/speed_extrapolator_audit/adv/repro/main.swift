// 最小复现（每个 bug 一段，独立可验；不做断言，只打印真实结果）
import Foundation

let base = Date(timeIntervalSince1970: 1_700_000_000)
func at(_ s: Double) -> Date { base.addingTimeInterval(s) }
func D(_ s: Double) -> Date { Date(timeIntervalSince1970: s) }
func dump(_ tag: String, _ v: Double?) {
    if let v = v { print("\(tag) -> \(v)  isNaN=\(v.isNaN) isFinite=\(v.isFinite)") }
    else { print("\(tag) -> nil") }
}

print("── BUG-1：maxExtrapolationSec=+inf + 恒定车速(斜率0) + 查询 Date(+inf) → NaN（0×∞）")
var b1 = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: .infinity, maxSpeedKmh: 300)
b1.recordValid(speed: 60, at: at(0))
b1.recordValid(speed: 60, at: at(1))
dump("  estimatedSpeed(at: Date(+inf))", b1.estimatedSpeed(at: D(.infinity)))

print("\n── BUG-2：maxSpeedKmh=+inf + 陡增样本 + 远未来 → +inf（clamp 上界为 inf，失效）")
var b2 = SpeedExtrapolator(sampleWindowSec: 2, maxExtrapolationSec: .infinity, maxSpeedKmh: .infinity)
b2.recordValid(speed: 0, at: at(0))
b2.recordValid(speed: 1e308, at: at(1))
dump("  estimatedSpeed(at: at(10))", b2.estimatedSpeed(at: at(10)))

print("\n── BUG-3：查询时刻不按 sampleWindowSec 裁剪 → 陈旧趋势被跨 49s 外推")
var b3 = SpeedExtrapolator(sampleWindowSec: 1.0, maxExtrapolationSec: 100.0, maxSpeedKmh: 300)
b3.recordValid(speed: 0, at: at(0))
b3.recordValid(speed: 10, at: at(0.5))
b3.recordValid(speed: 20, at: at(1.0))
dump("  estimatedSpeed(at: at(50))  [窗口1s，间隔49s]", b3.estimatedSpeed(at: at(50)))

print("\n── BUG-4：record 时间乱序 → 斜率符号翻转，外推期内下降、超窗跳回（非单调）")
var b4 = SpeedExtrapolator(sampleWindowSec: 10, maxExtrapolationSec: 2, maxSpeedKmh: 300)
b4.recordValid(speed: 0, at: at(10))    // 先记晚的
b4.recordValid(speed: 300, at: at(0))   // 再记早的
dump("  q=0.0  (last=300)", b4.estimatedSpeed(at: at(0)))
dump("  q=1.0  外推期内", b4.estimatedSpeed(at: at(1)))
dump("  q=2.0  (==lastT+maxExtrap)", b4.estimatedSpeed(at: at(2)))
dump("  q=2.001 超窗冻结", b4.estimatedSpeed(at: at(2.001)))
