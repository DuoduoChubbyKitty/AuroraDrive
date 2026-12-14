// SpeedTrackingState 隔离测试（纯逻辑，时间用外部传入的单调秒数）
// 重点验证审查 blocker B1/B2/B3/B4 的语义：
//  - 可信速度 vs 估计速度分离
//  - OCR 恢复硬重置（不混入外推历史）——B1 的 160/100→118 场景
//  - 低置信立即失效——B2
//  - 单调 observedAt 去重 + 陈旧/负年龄拒绝——B3
//  - invalidationID 变更触发 revokeAssist——B4
import Foundation

var pass = 0, fail = 0
func check(_ n: String, _ ok: Bool, _ d: String = "") {
    if ok { pass += 1; print("  ✓ \(n)") }
    else { fail += 1; print("  ✗ \(n)  \(d)") }
}
func approx(_ a: Double, _ b: Double, _ e: Double = 1e-6) -> Bool { abs(a - b) <= e }

@main
struct TrackingMain {
    static func main() {
        // ── B1：外推历史绝不进入 OCR 恢复后的可信速度 ──
        do {
            var s = SpeedTrackingState()
            // 正常读数为 160/170/180，trusted 逐步 EMA 上升
            _ = s.update(speed: 160, confidence: 0.8, observedAt: 0.0, invalidationID: 1, now: 0.0)
            _ = s.update(speed: 170, confidence: 0.8, observedAt: 0.1, invalidationID: 1, now: 0.1)
            _ = s.update(speed: 180, confidence: 0.8, observedAt: 0.2, invalidationID: 1, now: 0.2)
            check("B1.1 正常读数 trusted≈180", s.trustedSpeedKmh > 170, "实际 \(s.trustedSpeedKmh)")
            // OCR 丢失（confidence 0，观察陈旧），外推继续增长
            let revoke1 = s.update(speed: 180, confidence: 0.0, observedAt: 0.2, invalidationID: 2, now: 0.3)
            check("B1.2 失效后 speedValid=false", !s.speedValid)
            check("B1.3 失效帧要求 revokeAssist", revoke1 == true)
            let est = s.estimatedSpeedKmh
            check("B1.4 估计值继续外推(>=180)", est >= 180, "实际 \(est)")
            // 恢复：真实只有 100。trusted 必须硬重置为 100，绝不能是 180+(100-180)*0.7
            let revoke2 = s.update(speed: 100, confidence: 0.85, observedAt: 0.5, invalidationID: 3, now: 0.5)
            check("B1.5 恢复后 trusted 硬重置为 100（不混外推）", approx(s.trustedSpeedKmh, 100, 0.001), "实际 \(s.trustedSpeedKmh)")
            check("B1.6 恢复后 speedValid=true", s.speedValid)
            check("B1.7 恢复帧要求 revokeAssist", revoke2 == true)
        }

        // ── B1 对照：若把旧的 30% EMA 混入，会得 118，验证我们没有 ──
        do {
            var s = SpeedTrackingState()
            _ = s.update(speed: 160, confidence: 0.8, observedAt: 0.0, invalidationID: 1, now: 0.0)
            _ = s.update(speed: 160, confidence: 0.8, observedAt: 0.1, invalidationID: 1, now: 0.1)
            // 失效一轮
            _ = s.update(speed: 160, confidence: 0.0, observedAt: 0.1, invalidationID: 2, now: 0.3)
            // 恢复为 100 —— 若错误混入：160+(100-160)*0.7=118
            _ = s.update(speed: 100, confidence: 0.85, observedAt: 0.4, invalidationID: 3, now: 0.4)
            check("B1.8 恢复值 == 100 而非 118", approx(s.trustedSpeedKmh, 100, 0.001), "实际 \(s.trustedSpeedKmh)")
        }

        // ── B2：低置信立即失效（同一 observedAt 下 confidence 掉到 0.6 以下）──
        do {
            var s = SpeedTrackingState()
            _ = s.update(speed: 120, confidence: 0.9, observedAt: 0.0, invalidationID: 1, now: 0.0)
            check("B2.1 高置信有效", s.speedValid)
            _ = s.update(speed: 120, confidence: 0.55, observedAt: 0.1, invalidationID: 2, now: 0.1)
            check("B2.2 置信 0.55<0.6 立即失效", !s.speedValid)
            _ = s.update(speed: 120, confidence: 0.6, observedAt: 0.2, invalidationID: 3, now: 0.2)
            check("B2.3 恰好 0.6 不算新鲜(需 >0.6)", !s.speedValid)
            _ = s.update(speed: 120, confidence: 0.61, observedAt: 0.3, invalidationID: 4, now: 0.3)
            check("B2.4 0.61>0.6 恢复有效", s.speedValid)
        }

        // ── B3：陈旧年龄 / 负年龄 / 越界速度 都判不新鲜 ──
        do {
            var s = SpeedTrackingState()
            _ = s.update(speed: 100, confidence: 0.8, observedAt: 1.0, invalidationID: 1, now: 1.6) // age 0.6>=0.5
            check("B3.1 年龄 0.6s>=0.5 不新鲜", !s.speedValid)
            _ = s.update(speed: 100, confidence: 0.8, observedAt: 2.0, invalidationID: 1, now: 1.0) // age -1
            check("B3.2 负年龄(时钟异常) 不新鲜", !s.speedValid)
        }

        // ── B3 去重：同一 observedAt 重复 tick 不重复记录（trusted 不因重复而漂）──
        do {
            var s = SpeedTrackingState()
            _ = s.update(speed: 100, confidence: 0.8, observedAt: 1.0, invalidationID: 1, now: 1.0)
            let t1 = s.trustedSpeedKmh
            // 之后两个 tick 用同一个 observedAt（OCR 尚未更新），传的 speed 变了也不应采用
            _ = s.update(speed: 300, confidence: 0.8, observedAt: 1.0, invalidationID: 1, now: 1.1)
            _ = s.update(speed: 300, confidence: 0.8, observedAt: 1.0, invalidationID: 1, now: 1.2)
            check("B3.3 同 observedAt 重复 tick 不改 trusted", approx(s.trustedSpeedKmh, t1, 0.001), "实际 \(s.trustedSpeedKmh) 期望 \(t1)")
        }

        // ── B3 速度越界：>400 判不新鲜 ──
        do {
            var s = SpeedTrackingState()
            _ = s.update(speed: 401, confidence: 0.9, observedAt: 0.0, invalidationID: 1, now: 0.0)
            check("B3.4 速度>400 不新鲜", !s.speedValid)
        }

        // ── B4：reset 后回到干净初态 ──
        do {
            var s = SpeedTrackingState()
            _ = s.update(speed: 150, confidence: 0.8, observedAt: 0.0, invalidationID: 5, now: 0.0)
            s.reset()
            check("B4.1 reset 后 speedValid=false", !s.speedValid)
            check("B4.2 reset 后 trusted=0", approx(s.trustedSpeedKmh, 0))
            check("B4.3 reset 后 estimated=0", approx(s.estimatedSpeedKmh, 0))
        }

        // ── 边界：无任何观测时 update 不崩，estimated 为 0（外推器无读数）──
        do {
            var s = SpeedTrackingState()
            let revoke = s.update(speed: -1, confidence: 0, observedAt: nil, invalidationID: 0, now: 0.0)
            check("E1 无观测 update 不崩且失效", !s.speedValid && revoke == true)
            check("E2 无观测 estimated=0", approx(s.estimatedSpeedKmh, 0))
        }

        print("\n── SpeedTrackingState：\(pass) 通过 / \(fail) 失败 ──")
        exit(fail == 0 ? 0 : 1)
    }
}
