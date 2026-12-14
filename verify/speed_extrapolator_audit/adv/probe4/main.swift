import Foundation
let base = Date(timeIntervalSince1970: 1_700_000_000)
func at(_ s: Double) -> Date { base.addingTimeInterval(s) }
let x = at(3.0)
print("at(3.0).timeIntervalSince1970 =", x.timeIntervalSince1970)
print("at(3.0.nextUp).timeIntervalSince1970 =", at(3.0.nextUp).timeIntervalSince1970)
print("两者相等?", at(3.0).timeIntervalSince1970 == at(3.0.nextUp).timeIntervalSince1970)
print("3.0.nextUp - 3.0 =", 3.0.nextUp - 3.0)
// 用 Date 上的 1ulp
let y = x.addingTimeInterval(x.timeIntervalSince1970.nextUp - x.timeIntervalSince1970)
print("Date 层面 1ulp:", y.timeIntervalSince1970 - x.timeIntervalSince1970)
