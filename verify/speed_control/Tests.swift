import Foundation

@main
struct SpeedControlTests {
    static var count = 0
    static func check(_ value: Bool, _ label: String) {
        precondition(value, label)
        count += 1
        print("PASS: \(label)")
    }
    static func main() {
        var state = SpeedTrackingState()
        state.update(speed: 80, confidence: 0.9, observedAt: 10, invalidationID: 0, now: 10)
        state.update(speed: 100, confidence: 0.9, observedAt: 10.1, invalidationID: 0, now: 10.1)
        state.update(speed: 100, confidence: 0, observedAt: nil, invalidationID: 1, now: 10.4)
        check(!state.speedValid && abs(state.estimatedSpeedKmh - 160) < 0.001, "失效时只估计速度外推到160")
        state.update(speed: 100, confidence: 0.9, observedAt: 10.45, invalidationID: 1, now: 10.45)
        let guardState = SpeedLimitGuard()
        check(state.speedValid && state.trustedSpeedKmh == 100, "恢复时可信EMA重置为100而非118")
        check(!guardState.update(speedKmh: state.trustedSpeedKmh, speedValid: state.speedValid,
                                 limitKmh: 110, dt: 1.0 / 30), "真实限速guard不误触发")
        state.update(speed: 100, confidence: 0, observedAt: nil, invalidationID: 2, now: 10.46)
        check(!state.speedValid, "成功后低置信帧在下一次update立即失效")
        state.update(speed: 100, confidence: 0.9, observedAt: 10.45, invalidationID: 2, now: 11)
        check(!state.speedValid, "新鲜度仅依赖单调年龄：墙钟不在接口内")
        state.update(speed: 100, confidence: 0.9, observedAt: 20, invalidationID: 2, now: 19)
        check(!state.speedValid, "未来观测拒绝负年龄")
        state.reset()
        check(!state.speedValid && state.trustedSpeedKmh == 0 && state.estimatedSpeedKmh == 0, "停止清空双速度")
        state.update(speed: 0, confidence: 0, observedAt: nil, invalidationID: 0, now: 30)
        check(state.estimatedSpeedKmh == 0, "重开无OCR不继承冻结值")

        var once = SpeedTrackingState()
        once.update(speed: 50, confidence: 0.9, observedAt: 1, invalidationID: 0, now: 1)
        once.update(speed: 60, confidence: 0.9, observedAt: 1.1, invalidationID: 0, now: 1.1)
        var repeated = once
        for i in 1...10 {
            repeated.update(speed: 60, confidence: 0.9, observedAt: 1.1, invalidationID: 0, now: 1.1 + Double(i) * 0.02)
        }
        check(repeated.trustedSpeedKmh == once.trustedSpeedKmh, "同一结果不重复EMA")
        once.update(speed: 60, confidence: 0, observedAt: nil, invalidationID: 1, now: 1.4)
        repeated.update(speed: 60, confidence: 0, observedAt: nil, invalidationID: 1, now: 1.4)
        check(abs(repeated.estimatedSpeedKmh - 90) < 0.001 && repeated.estimatedSpeedKmh == once.estimatedSpeedKmh,
              "重复tick不压平斜率、不延后外推起点")
        repeated.update(speed: 60, confidence: 0, observedAt: nil, invalidationID: 1, now: 10)
        check(!repeated.speedValid && repeated.estimatedSpeedKmh == 60, "长期冻结仅留在估计侧")
        let revoke = repeated.update(speed: 20, confidence: 0.9, observedAt: 10, invalidationID: 2, now: 10)
        check(revoke && repeated.trustedSpeedKmh == 20, "恢复撤销旧副驾结果")
        let betweenTicks = repeated.update(speed: 40, confidence: 0.9, observedAt: 10.1, invalidationID: 3, now: 10.1)
        check(betweenTicks && repeated.trustedSpeedKmh == 40, "tick之间失败又恢复也重置EMA及副驾")

        // 生产 finish 原文：无需构造会加载模型的 SpeedOCRReader。
        let cases: [(String, OCRHarness.RecognitionResult)] = [
            ("error", .init(error: "test")),
            ("unknown", .init(unknownSlots: [0])),
            ("low confidence", .init(speed: 100, confidence: 0.3)),
            ("range", .init(speed: 401, confidence: 0.9)),
            ("jump", .init(speed: 200, confidence: 0.9)),
            ("unconfirmed", .init(speed: 110, confidence: 0.9))
        ]
        for (label, rejected) in cases {
            let reader = OCRHarness()
            let now = ProcessInfo.processInfo.systemUptime
            reader.finish(0, .init(speed: 100, confidence: 0.9), observedAt: now - 0.02)
            reader.finish(0, .init(speed: 100, confidence: 0.9), observedAt: now - 0.01)
            check(reader.confidence == 0.9 && reader.lastObservationUptime != nil, "\(label): 成功快照准备")
            if label == "unconfirmed" { reader.candidates.removeAll() }
            let oldInvalidation = reader.invalidationID
            reader.finish(0, rejected, observedAt: now)
            check(reader.confidence == 0 && reader.lastObservationUptime == nil
                  && reader.invalidationID != oldInvalidation, "\(label): 生产finish立即撤销有效性")
        }
        let reader = OCRHarness()
        reader.confidence = 0.9
        reader.lastObservationUptime = ProcessInfo.processInfo.systemUptime
        reader.finish(-1, .init(error: "old generation"), observedAt: ProcessInfo.processInfo.systemUptime)
        check(reader.confidence == 0.9, "旧会话结果不破坏新会话")
        reader.finish(0, .init(speed: 100, confidence: 0.9), observedAt: ProcessInfo.processInfo.systemUptime - 1)
        check(reader.confidence == 0 && reader.lastObservationUptime == nil, "排队过期帧不能按完成时刻续命")
        print("\(count) tests passed")
    }
}
