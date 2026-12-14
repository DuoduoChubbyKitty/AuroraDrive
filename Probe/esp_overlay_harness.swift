// ============================================================================
//  esp_overlay_harness.swift — ESP 浮层验证宿主（不入产品构建）
//
//  【为什么需要它】
//  验证「AuroraDrive 的浮层真的能在屏幕上画出框」时，完整启动 AuroraDrive
//  会被 UI 单实例锁挡住（用户可能正开着界面，抢占引擎 socket 会互相扯断）。
//  而浮层这一层其实**不依赖**引擎/抓屏/推理 —— 它只需要：
//    · ESPOverlayWindow（产品真实实现）
//    · EspIpc（产品真实读端）
//    · AuroraFlags（产品真实开关）
//  本宿主把这三个**产品源文件原样编译进来**，只补一个最小的 NSApplication
//  入口，于是验证的是生产代码本身而不是仿制品。
//
//  【用法】
//    AURORA_ESP_OVERLAY=1 swiftc -parse-as-library \
//        Sources/AuroraDrive/Core/EspIpc.swift \
//        Sources/AuroraDrive/Core/AuroraFlags.swift \
//        Sources/AuroraDrive/App/ESPOverlayWindow.swift \
//        Probe/esp_overlay_harness.swift -o /tmp/esp_overlay_harness
//    AURORA_ESP_OVERLAY=1 /tmp/esp_overlay_harness --seconds 20
//
//  【它做什么】
//  1. 初始化 NSApplication（与产品同款 accessory 策略）
//  2. 调产品 ESPOverlayWindow.install()
//  3. 以 30Hz 调产品 refresh(now:)，持续 --seconds 秒
//  4. 每 2 秒打印一次 debugState（可见性/实体数/通道状态）
//  → 外部用 ScreenCaptureKit 截图即可证明「框在屏幕上」。
// ============================================================================

import AppKit
import Foundation

// shm_open 是可变更参数 C 函数，Swift 无法直接导入；产品里这层桥接在
// EngineMain.swift（引擎进程文件），验证宿主不需要整个引擎，故在此补一份。
// 签名必须与 EngineMain.swift:47 逐字一致，否则行为会不同。
@_silgen_name("shm_open")
func swift_shm_open(_ name: UnsafePointer<CChar>, _ oflag: Int32, _ mode: mode_t) -> Int32
@_silgen_name("shm_unlink")
func swift_shm_unlink(_ name: UnsafePointer<CChar>) -> Int32

@main
struct ESPOverlayHarness {

    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let args = CommandLine.arguments
        var seconds: Double = 20
        if let i = args.firstIndex(of: "--seconds"), i + 1 < args.count,
           let v = Double(args[i + 1]) { seconds = v }

        // 与产品同款：必须有 NSApplication 实例，否则 NSWindow 创建会触发
        // AppKit 断言（见 GameHUDWindow.install 的守卫注释）
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let overlay = ESPOverlayWindow()
        guard overlay.install() else {
            print("[harness] 浮层安装失败（开关未开？AURORA_ESP_OVERLAY=1）")
            exit(2)
        }
        print("[harness] 浮层已安装，开始 30Hz 刷新 \(Int(seconds)) 秒")

        // 30Hz 刷新循环。Timer 的回调本就跑在主 runloop 上（= MainActor），
        // 故用 MainActor.assumeIsolated 把「已知在主线程」这一事实显式告知编译器，
        // 而不是靠 await Task 绕一圈（那会让刷新抖动且丢帧）。
        // 用 RunLoop + Timer 而不是 sleep 轮询：
        // NSWindow 的合成需要 runloop 转动，纯 sleep 时窗口不会真正上屏。
        let interval = 1.0 / 30.0
        let deadline = Date().addingTimeInterval(seconds)
        var lastReport = Date()
        var ticks = 0

        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated {
                overlay.refresh(now: ProcessInfo.processInfo.systemUptime)
                ticks += 1
                if Date().timeIntervalSince(lastReport) >= 2.0 {
                    lastReport = Date()
                    print("[harness] t=\(ticks) \(overlay.debugState)")
                }
                if Date() >= deadline {
                    print("[harness] 结束：\(ticks) 次刷新，最终 \(overlay.debugState)")
                    overlay.uninstall()
                    CFRunLoopStop(CFRunLoopGetMain())
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        CFRunLoopRun()
        exit(0)
    }
}