// 语义探针：确认 Swift/Foundation 边界行为，避免对抗用例的断言写错
import Foundation

print("max(0, nan) =", max(0.0, Double.nan), " isNaN=", max(0.0, Double.nan).isNaN)
print("max(0, -nan) =", max(0.0, -Double.nan))
print("min(5, nan) =", min(5.0, Double.nan))
print("min(5, inf) =", min(5.0, Double.infinity))
print("(-0.0) >= 0 ?", (-0.0 as Double) >= 0)
print("min(-0.0, 300) =", min(-0.0 as Double, 300.0), " sign=", min(-0.0 as Double, 300.0).sign)

let dInf = Date(timeIntervalSince1970: .infinity)
let dNInf = Date(timeIntervalSince1970: -.infinity)
let dNan = Date(timeIntervalSince1970: .nan)
print("Date(+inf).timeIntervalSince1970 =", dInf.timeIntervalSince1970)
print("Date(-inf).timeIntervalSince1970 =", dNInf.timeIntervalSince1970)
print("Date(nan).timeIntervalSince1970.isNaN =", dNan.timeIntervalSince1970.isNaN)

let a = Date(timeIntervalSince1970: 1_700_000_000)
print("Date(+inf) - a =", dInf.timeIntervalSince(a))
print("Date(nan) - a =", dNan.timeIntervalSince(a))
print("a - Date(nan) =", a.timeIntervalSince(dNan))
print("max(0, Date(nan)-a) =", max(0, dNan.timeIntervalSince(a)), " isNaN=", max(0, dNan.timeIntervalSince(a)).isNaN)
print("max(0, Date(+inf)-a) =", max(0, dInf.timeIntervalSince(a)))

// 0 * inf
print("0.0 * inf =", 0.0 * Double.infinity, " isNaN=", (0.0 * Double.infinity).isNaN)
print("5 + (0*inf) =", 5.0 + 0.0 * Double.infinity)

// nextafter
let x = 1.0
print("nextUp(1.0)-1 =", x.nextUp - x, " nextDown(1.0)-1 =", x.nextDown - x)
