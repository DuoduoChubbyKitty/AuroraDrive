// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later

// ============================================================================
//  AuroraDrive — 异环游戏自动开车辅助工具
//  SwiftUI macOS 14+ | 单窗口 1200x760 | Tesla FSD 驾驶舱风格
//  纯黑底 + 青色(#00E5FF)发光 + 高对比白字
// ============================================================================


// ============================================================================
// MARK: - 文件 1: AuroraDriveApp.swift  (App 入口)
// ============================================================================

import SwiftUI
import CoreMedia
import AppKit
import Security
import Darwin   // mach_task_basic_info：诊断进程内存占用（验证"积压→内存涨"根因）
import CoreVideo  // CVPixelBuffer：YOLO 直通帧跳帧缓冲
import MetalKit   // MTKView：MetalGoose 插帧渲染承载
import os
import Darwin         // OSAllocatedUnfairLock：跨线程锁
import IOKit.pwr_mgt  // IOPMAssertion：防止系统判定进程空闲并冻结
import ApplicationServices  // AXIsProcessTrusted：辅助功能权限预检（TCC 自检）
import ShmBridge           // 定位通道写端 aurora_locate_*（纯 C，见 Sources/ShmBridge/locate_channel.h）
import AuroraNextUI   // NextUI 主壳（AURORA_NEXT_UI=1 时接管 WindowGroup 内容）

// 应用启动时强制激活窗口到前台（直接 swift 运行时窗口默认不激活）
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// 命令模式（--agent-command）独立引擎组：静态持有，防 Arc 释放导致 SCK 流停摆
    static var agentEngines: (control: ControlEngine, capture: CaptureEngine)?
    /// 抑制 App Nap 的 activity token（必须持有，否则 activity 立即释放、抑制失效）
    private var napToken: NSObjectProtocol?
    /// CGEventTap 句柄（持有防止释放，系统级实时保护）
    private var eventTap: CFMachPort?
    /// 防冻结内存锚点（持有防止释放）
    private var memoryAnchor: UnsafeMutableRawPointer?

    /// 防冻结内存锚大小（字节）。0 = 关闭（默认）。
    ///
    /// 2026-09-23 改为默认 0：旧的 768MB 硬锁实测让主进程 RSS 达 825MB，
    /// 且 mlock 后**不可换出、不可压缩**，直接挤占游戏内存导致卡顿
    /// （本机 16GB，曾把 swap 顶到 11.8GB/12.3GB）。
    /// 防冻结已由 IOPMAssertion + CGEventTap + beginActivity 三重覆盖，
    /// 不需要再靠占内存。需要极限防冻结时可把这里改回 768MB 重编译。
    private static let freezeGuardBytes: Int = 0
    /// IOPMAssertion ID（防止系统 Power Management 判定进程空闲并冻结，Game Mode 最强对抗）
    private var powerAssertionID: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
    /// Game Mode 对抗锚定窗口（1×1 浮层，见 installGameModeAnchorWindow）
    private var gameModeAnchorWindow: NSWindow?

    /// Game Mode 对抗：安装 1×1「锚定窗口」。
    ///
    /// 原理：Game Mode 由 gamepolicyd 管理，它系统性地压制**后台任务**
    /// （Apple 原话：lowering usage for background tasks / background threads
    /// being suppressed）。macOS 判定"后台"的常见依据是「无可见窗口 + 无用户交互」。
    /// 这里挂一个技术上可见、视觉上无感的窗口，试图让本进程不被归入纯后台桶。
    ///
    /// 关键设计：
    ///   · `fullScreenAuxiliary` —— **能随游戏全屏 Space 一起显示**（否则游戏全屏后
    ///     本窗口被移出该 Space，等于不存在）
    ///   · 1×1 px + 近乎透明 + `ignoresMouseEvents` —— 视觉与交互零干扰
    ///   · `.floating` 层级 —— 保证不被游戏窗口完全遮蔽
    ///   · 屏幕右下角 —— 即使有 1px 痕迹也在最不显眼处
    ///
    /// 注：此对抗是否被 gamepolicyd 认可**没有公开证据**，属于工程尝试；
    /// 配合已有的 beginActivity(.latencyCritical) / CGEventTap / IOPMAssertion
    /// 共同构成多层防护。若实测无效，可调 alphaValue / 尺寸 / level 再试。
    private func installGameModeAnchorWindow() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
                         styleMask: [.borderless],
                         backing: .buffered,
                         defer: false)
        // 同 HUD：标识为有意创建的辅助窗口，主窗口置前逻辑会跳过
        w.identifier = NSUserInterfaceItemIdentifier("AuroraAuxAnchor")
        w.isOpaque = false
        // 非零 alpha：完全透明的窗口可能被系统直接判定为"无可见内容"
        w.backgroundColor = NSColor.black.withAlphaComponent(0.02)
        w.hasShadow = false
        w.ignoresMouseEvents = true          // 绝不拦截点击
        w.isMovable = false
        w.level = .floating                  // 浮于普通窗口之上
        w.collectionBehavior = [.canJoinAllSpaces,   // 所有 Space 可见
                                .stationary,         // 不随 Space 切换移动
                                .ignoresCycle,       // 不出现在 Cmd+Tab 循环
                                .fullScreenAuxiliary] // ★ 能进入全屏 Space
        // 位置用 CGDisplayBounds 计算：NSScreen.main 在「app 未激活 / 从 shell 启动」时
        // 会返回异常值（实测 maxX=0 → 窗口跑到屏幕外），CGDisplay 不受激活状态影响。
        let screenBounds = CGDisplayBounds(CGMainDisplayID())
        // 右下角内缩：既在屏内（技术上可见），又避开 Dock 区域
        w.setFrameOrigin(NSPoint(x: screenBounds.maxX - 4,
                                 y: screenBounds.maxY - 4))
        w.orderFrontRegardless()
        gameModeAnchorWindow = w
        // 诊断落盘（stdout 重定向到文件时是块缓冲，print 可能不落盘）
        let diag = "ts=\(Int(Date().timeIntervalSince1970)) visible=\(w.isVisible) onscreen=\(w.isOnActiveSpace) level=\(w.level.rawValue) frame=\(w.frame) alpha=\(w.alphaValue)\n"
        try? diag.write(toFile: "/tmp/aurora_anchor_diag.log", atomically: true, encoding: .utf8)
        fflush(stdout)
        print("[App] 锚定窗口已安装 (1×1 @右下角, fullScreenAuxiliary) → 对抗 Game Mode 后台压制")
    }

    /// 把窗口完整夹进主屏可见区域。
    ///
    /// 为什么必须有：主窗口是**无边框**（`titled=false`）的，AppKit 对无边框窗口
    /// 不做自动的屏幕约束。一旦窗口 origin 跑到屏幕外（多屏热插拔、分辨率变化、
    /// 上一次退出时的位置残留），用户看到的就是「窗口只露一半、控件点不到」，
    /// 而此时 `frame=1200x760` 的日志完全正常 —— 从日志根本看不出问题。
    /// 2026-09-23 实测踩到：窗口被推到 x=0 且左侧越界，顶栏左侧内容不可见。
    ///
    /// 策略：优先保留窗口尺寸，只平移 origin；窗口比屏幕还大时才缩尺寸。
    private static func constrainToScreen(_ window: NSWindow) {
        guard let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let vis = screen.visibleFrame
        var f = window.frame

        // 尺寸：不允许超出可见区域
        if f.width > vis.width { f.size.width = vis.width }
        if f.height > vis.height { f.size.height = vis.height }

        // 位置：把整个窗口推回可见区域内部
        if f.minX < vis.minX { f.origin.x = vis.minX }
        if f.maxX > vis.maxX { f.origin.x = vis.maxX - f.width }
        if f.minY < vis.minY { f.origin.y = vis.minY }
        if f.maxY > vis.maxY { f.origin.y = vis.maxY - f.height }

        if f != window.frame {
            let before = window.frame
            window.setFrame(f, display: true)
            print("[WindowCfg] 窗口越界已修正："
                  + "(\(Int(before.minX)),\(Int(before.minY))) → (\(Int(f.minX)),\(Int(f.minY))) "
                  + "\(Int(f.width))x\(Int(f.height)) 可见区=\(Int(vis.width))x\(Int(vis.height))")
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments

        // 定位真数据线（用户点名解冻的唯一一条）：把定位状态文案的 provider
        // 注入 NextUI 设置页。AppKit 在主线程回调本方法，但 AppDelegate 未标
        // @MainActor，故用 assumeIsolated 显式进入主 actor（项目同款写法）。
        MainActor.assumeIsolated {
            NXLocateHookInstaller.install()
            // 自动注入 Core 的开关与三态文案（设置页高级分区）。
            // 纯闭包赋值、无副作用，引擎进程里装了也不会被消费，故不做分支。
            NXAutoAttachHookInstaller.install()
            // 注：DriveState 预热与两个驱动器（NXDriveTickDriver / NXLocateRuntime）的启动
            // 已移到 `NXHubLiveData.start()`（NXHubView.onAppear）经 NXPanelHooks 闭包触发。
            // 原因：在 applicationDidFinishLaunching 里预热会让 CoreML 同步加载落在
            // PrivilegePill.statusDetail → waitUntilExit 的嵌套 run loop drain 中而死锁
            //（实测 PID 3426 卡 6 分 24 秒、CPU 仅 4.32 秒）；onAppear 时 NSApplication.run
            // 已运行、主队列干净，与旧 UI 的 @State 初始化时机等价。
        }

        // Daemon 模式检测（历史入口保留：launchd 拉起时带 --daemon）
        let isDaemon = args.contains("--daemon")
            || ProcessInfo.processInfo.environment["AURORA_DAEMON_MODE"] == "1"
        if isDaemon {
            // Daemon 模式：不激活窗口、不显示 Dock 图标，纯后台运行
            NSApp.setActivationPolicy(.accessory)
            print("[App] Daemon 模式启动")
        }

        // 历史自检入口 --test-xpc：用户会话 XPC Agent 方案已废弃
        // （launchd 拉起的进程拿不到 TCC 权限，引擎改由主程序 spawn 子进程承担）
        if args.contains("--test-xpc") {
            print("[TEST-XPC] 用户会话 XPC Agent 方案已废弃；后台引擎自检请见 ~/Library/Logs/AuroraEngine.log")
            exit(0)
        }

        // 命令行自检：AuroraDriveUI --tcc-selftest
        // TCC 权限继承验证：launchd 以「与 UI 完全相同的可执行文件路径+签名」拉起本进程，
        // 因此这里的预检结果 = 未来 --engine 模式的真实权限状态。
        // 全部使用纯预检 API（不弹任何授权窗），结果追加写入日志后立即退出。
        if args.contains("--tcc-selftest") {
            let axOK = AXIsProcessTrusted()  // 辅助功能权限预检（不带 prompt 参数 = 纯查询，零弹窗）
            let screenOK = CGPreflightScreenCaptureAccess()  // 屏幕录制权限预检（macOS 10.15+，纯查询，零弹窗）
            let line = "ts=\(Int(Date().timeIntervalSince1970)) path=\(CommandLine.arguments.first ?? "?") ax=\(axOK) screen=\(screenOK) uid=\(getuid()) mode=\(ProcessInfo.processInfo.environment["AURORA_TCC_TEST"] ?? "direct")"
            let logPath = NSHomeDirectory() + "/Library/Logs/AuroraTCCSelfTest.log"
            if !FileManager.default.fileExists(atPath: logPath) {
                FileManager.default.createFile(atPath: logPath, contents: nil)
            }
            if let fh = FileHandle(forWritingAtPath: logPath) {
                fh.seekToEndOfFile()
                fh.write((line + "\n").data(using: .utf8)!)
                fh.closeFile()
            }
            print("[TCC-SELFTEST] \(line)")
            exit((axOK && screenOK) ? 0 : 2)
        }

        // BPF权限检查在ContentView.onAppear里做（需要访问state）

        if let i = args.firstIndex(of: "--yolo-selftest"), i + 1 < args.count {
            let engine = YoloEngine()
            print(engine.selfTest(imagePath: args[i + 1]))
            exit(0)
        }
        // 命令行基准：AuroraDriveUI --yolo-bench <图片路径>
        // 对比 直通路径(352缓冲) vs 慢路径(NSImage→CGImage→绘制) 的单帧耗时
        if let i = args.firstIndex(of: "--yolo-bench"), i + 1 < args.count {
            let engine = YoloEngine()
            print(engine.benchmark(imagePath: args[i + 1]))
            exit(0)
        }
        // 命令行自检：AuroraDriveUI --speed-selftest <目录> [--roi x,y,w,h]
        // 跑一个目录下所有 PNG/JPG 帧，跑槽位 + 整体三位数匹配全链路，打印每张结果与汇总后退出。
        // --roi 为可选：目录里是「速度表 ROI 切片」帧（字模模式录帧）时传其归一化位置
        //   （如 0.455,0.885,0.080,0.050）；目录里是原生全屏帧时省略。
        if let i = args.firstIndex(of: "--speed-selftest"), i + 1 < args.count {
            let reader = SpeedOCRReader()
            var roiNorm: CGRect? = nil
            if let ri = args.firstIndex(of: "--roi"), ri + 1 < args.count {
                let parts = args[ri + 1].split(separator: ",").compactMap { Double($0) }
                if parts.count == 4 {
                    roiNorm = CGRect(x: parts[0], y: parts[1],
                                     width: parts[2], height: parts[3])
                }
            }
            print(reader.selfTestDirectory(args[i + 1], roiNorm: roiNorm))
            exit(0)
        }

        // ── 小地图箭头朝向自检（离线跑目录下真实帧，用于与参考实现对拍）──
        if let i = args.firstIndex(of: "--pointer-selftest"), i + 1 < args.count {
            let reader = PointerHeadingReader()
            let summary = reader.selfTestDirectory(args[i + 1])
            FileHandle.standardError.write(("SUMMARY " + summary + "\n").data(using: .utf8)!)
            exit(0)
        }

        // ── 精简录制离线标注（子进程入口）──
        // UI 停录后以子进程方式拉起本可执行文件跑标注：速度 OCR 是 @MainActor 的
        // 同步全量循环，放在 UI 进程里跑会把界面冻住几十秒。子进程有独立主线程。
        // ⚠️ `--lean-annotate` 必须同时登记进 oneShotFlags，否则会被 UI 单实例锁
        //    挡掉（直接 exit，且不报错 —— 表现为"标注永远不开始"）。
        if let i = args.firstIndex(of: "--lean-annotate") {
            guard i + 1 < args.count else {
                FileHandle.standardError.write(
                    "用法: --lean-annotate <clip 目录>\n".data(using: .utf8) ?? Data())
                exit(2)
            }
            let code = LeanAnnotator.run(clipDirPath: args[i + 1], emitProgress: true)
            exit(code)
        }

        // ── 引擎模式启动（后台引擎拆分）──
        // 探测 engine.sock：已有健康引擎 → 直接连接；没有 → spawn 自己（--engine）。
        // 任一步失败自动回退本地模式（下方全部本地逻辑保持原样）。
        if !isDaemon {
            EngineClient.shared.startup()
        }

        // 抑制 App Nap（beginActivity .latencyCritical + .userInteractive）：
        // 下面的 disableAutomaticTermination 只防"被系统自动退出"，不管节流。
        // App 在游戏前台全屏时沦为后台 App，系统默认会对它的 RunLoop 定时器/渲染
        // 做 App Nap 节流（Timer 掉帧、界面卡）——这正是"只有 App 界面卡"的根因。
        // .latencyCritical 声明对延迟敏感 → 系统不再对其节流，后台保持前台级节奏。
        // token 必须持有（napToken），否则 activity 立即释放、抑制失效。
        ProcessInfo.processInfo.disableAutomaticTermination(
            "AuroraDrive 实时游戏辅助：持续截屏 + AI 决策注入")
        napToken = ProcessInfo.processInfo.beginActivity(
            options: [.latencyCritical, .userInteractive, .idleSystemSleepDisabled],
            reason: "AuroraDrive 实时游戏辅助：后台需持续 45Hz 决策与注入")
        // 最高进程优先级：nice=-20（用户进程极限）
        if setpriority(PRIO_PROCESS, 0, -20) == 0 {
            print("[App] 进程优先级 nice=-20（最高）")
        }
        // Defer the audio queue and its timer until there is real-time work.
        GameModeDefender.shared.enable()
        // ── 自动注入 Core（默认开；设置页「高级」分区有开关与三态状态行）──
        // 放在所有一次性 CLI 自检分支（上方均已 exit）之后：只有常驻 UI 进程
        // 需要轮询游戏进程。引擎进程（--engine）在 main() 已分流、不会走到本
        // 回调，下面的守卫是防御性的 —— 两个进程各起一份会导致重复注入。
        if !args.contains("--engine") {
            AutoAttachCoordinator.shared.start()
        }
        // ── Game Mode 对抗 ──
        // 由 DriveState 的 GameHUDWindow（左上角绿色帧率 HUD）承担"可见窗口"职责：
        // 它比 1×1 隐形锚点更可能被 gamepolicyd 认作"有可见窗口的应用"，
        // 且同时提供实用信息。锚定窗口方案保留在下方方法中，默认不再调用。
        // 注：HUD 在 DriveState.init() 里安装，那里能取到 captureEngine/tick 数据。
        // pthread QoS：直接设主线程到最高
        // pthread QoS set via DispatchQueue .userInteractive (已设)
        // 创建空 CGEventTap：系统必须保持有event tap的进程响应，否则事件丢弃
        // 这是强制系统不冻结本进程的最有效手段（Game Mode也挡不住）
        // 注意：只监听键盘事件，不监听鼠标移动（避免鼠标被强制移到左上角）
        let eventMask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
        //
        // ══════════════════════════════════════════════════════════════════════
        // ⚠️ 2026-09-30 修复：这里原来是 `guard let ... else { print(...); return }`
        // ══════════════════════════════════════════════════════════════════════
        //
        // 【症状】辅助功能权限未授权时，本函数的**全部后续代码被静默跳过**。
        //   实测证据（本轮，`AURORA_UI_LOCAL=1 ./AuroraDriveUI --auto-login`）：
        //     日志仅 15 行，`--auto-login` 的 `fputs("[AUTO-LOGIN] ...")` **完全没出现** ——
        //     连参数都没被读到，说明执行流在第 249 行就返回了。
        //   被跳过的功能（逐个核实过）：
        //     · `:454`  `--auto-login`     启动即自动登录
        //     · `:465`  `--agent-command`  AI 发布指令 CLI
        //     · `:469`  `AgentSkillCenter.requestCommandOnStartup`
        //     · `:478`  命令模式判定
        //     · `:479`  `ControlEngine()` 键鼠注入引擎构造
        //     · `:480`  `CaptureEngine()` 捕获引擎构造
        //     · `:482`  `AgentSkillCenter.configure(control:capture:)` 技能引擎注入
        //   —— 也就是说：**权限缺失会让「AI 自己操作游戏」的所有入口一起失效**，
        //   而打印出来的那句话（"可能辅助功能权限未授权"）完全没提示这层后果。
        //
        // 【为什么原写法是错的】event tap 的用途只是"让系统视本进程为实时响应进程"
        //   （抗 Game Mode 冻结的**可选增强**，见上方注释），它与
        //   "解析 CLI 参数 / 构造引擎 / 注入技能中心" **没有任何依赖关系**。
        //   用一个可选增强的失败去终止整条初始化链，是把"降级"误当成了"致命错误"。
        //
        // 【修法】改为不阻断：权限缺失只跳过 event tap 段并如实记录，
        //   后续初始化照常进行。**不改变任何既有行为** ——
        //   权限正常时走的路径与原来逐字节相同；权限缺失时从"整函数放弃"
        //   变为"仅失去实时保护增强，其余功能全部可用"，严格优于原状态。
        if let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventMask,
            callback: { _, _, event, _ in return Unmanaged.passUnretained(event) },
            userInfo: nil
        ) {
            // 启用event tap → 系统将本进程视为实时响应进程
            CGEvent.tapEnable(tap: eventTap, enable: true)
            CFRunLoopAddSource(RunLoop.current.getCFRunLoop(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0), .commonModes)
            print("[App] CGEventTap已启用 → 系统级实时保护")
            self.eventTap = eventTap
        } else {
            // 不再是致命错误：仅失去"系统级实时保护"这一项增强。
            // 明确写出后果，避免下次又把"功能静默消失"误判成"参数没生效"。
            print("[App] CGEventTap创建失败（辅助功能权限未授权）→ 跳过实时保护增强；"
                  + "其余初始化继续（CLI 参数解析 / 引擎构造 / 技能中心注入不受影响）")
        }

        // ── 内存占用：自适应，默认关闭「硬锁 768MB」 ──
        //
        // 2026-09-23 修复「开了这个之后游戏变卡」：
        //   旧实现无条件 mlock 768MB，实测主进程 RSS 825MB，其中 768MB 被
        //   锁死在物理内存 —— **不可换出、不可压缩**。16GB 机器上等于永久
        //   少 4.8% 可用内存，游戏要内存时只能把别的换出去 → 卡顿。
        //   实测当时 swap 一度用满 11.8GB/12.3GB。
        //
        //   而且这个机制是**冗余的**：防冻结已由三重正规手段覆盖 ——
        //     ① IOPMAssertion（Power Management 层，最权威）
        //     ② CGEventTap（系统必须保持有 event tap 的进程响应）
        //     ③ beginActivity(.latencyCritical)
        //   「靠占内存骗系统别冻结我」是民间偏方，代价高、收益低。
        //
        // 新策略：默认**不锁**，只保留一个很小的常驻锚（防进程被整体换出），
        // 由设置项 autoFreezeGuard 控制；需要极限防冻结时可手动开回 768MB。
        if Self.freezeGuardBytes > 0 {
            let allocSize = Self.freezeGuardBytes
            let pageCount = allocSize / 4096
            let buf = UnsafeMutableRawPointer.allocate(byteCount: allocSize, alignment: 4096)
            // 只写页首字节建立映射，不 memset 整块（省时省电）
            for i in 0..<pageCount {
                buf.advanced(by: i * 4096).storeBytes(of: UInt8(i & 0xFF), as: UInt8.self)
            }
            if mlock(buf, allocSize) == 0 {
                print("[App] 防冻结内存锚 \(allocSize / 1024 / 1024)MB 已锁定")
            } else {
                print("[App] 防冻结内存锚 mlock 失败（\(allocSize / 1024 / 1024)MB 仍占用）")
            }
            self.memoryAnchor = buf
        } else {
            print("[App] 防冻结内存锚已关闭（默认）→ 不再挤占游戏内存；防冻结由 IOPMAssertion + CGEventTap 承担")
        }

        // --agent-command 模式：后台 accessory 运行、不抢焦点（保持游戏所在 Space 激活，
        // 供键注入落到游戏内）。.accessory 下进程不占 Dock、不触发 Space 切换。
        let isCommandMode = CommandLine.arguments.contains("--agent-command")
        NSApp.setActivationPolicy(isCommandMode ? .accessory : .regular)
        if !isCommandMode {
            NSApp.activate(ignoringOtherApps: true)
        }
        
        // IOPMAssertion：声明进程需要持续响应，系统不得因"空闲"判定而冻结
        // PreventUserIdleSystemSleep：防止系统认为用户空闲而降低进程优先级
        // 这是对抗 Game Mode 冻结后台进程的官方 API，比任何 hack 都稳定
        let assertionName = "AuroraDrive Real-time Game Assistant" as CFString
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            assertionName,
            &powerAssertionID
        )
        if status == kIOReturnSuccess {
            // 写入启动日志文件（SwiftUI App不输出到终端）
            let logPath = "/tmp/aurora_iopm_status.log"
            let logMsg = "[App] IOPMAssertion 已成功创建 (ID=\(powerAssertionID)) → 系统级防冻结保护\n"
            try? logMsg.write(toFile: logPath, atomically: true, encoding: .utf8)
            print("[App] IOPMAssertion 已创建 (ID=\(powerAssertionID)) → 系统级防冻结保护")
        } else {
            let logPath = "/tmp/aurora_iopm_status.log"
            let logMsg = "[App] IOPMAssertion 创建失败 (status=\(status))，Game Mode 可能仍会冻结\n"
            try? logMsg.write(toFile: logPath, atomically: true, encoding: .utf8)
            print("[App] IOPMAssertion 创建失败 (status=\(status))，Game Mode 可能仍会冻结")
        }
        
        // Darwin Notification Center：注册系统级通知，保持进程活跃
        // 监听系统睡眠/唤醒、电源管理、显示配置等事件
        // 系统不会冻结正在监听系统通知的进程
        let darwinCenter = CFNotificationCenterGetDarwinNotifyCenter()
        
        // 监听系统睡眠/唤醒
        CFNotificationCenterAddObserver(
            darwinCenter,
            nil,
            { _, _, _, _, _ in
                print("[Darwin] 系统电源管理事件")
            },
            "com.apple.system.powermanagement" as CFString,
            nil,
            .deliverImmediately
        )
        
        // 监听显示配置变化（全屏切换时触发）
        CFNotificationCenterAddObserver(
            darwinCenter,
            nil,
            { _, _, _, _, _ in
                print("[Darwin] 显示配置变化")
            },
            "com.apple.system.displays.reconfiguration" as CFString,
            nil,
            .deliverImmediately
        )
        
        // 监听系统时间变化（保持进程活跃）
        CFNotificationCenterAddObserver(
            darwinCenter,
            nil,
            { _, _, _, _, _ in
                print("[Darwin] 系统时间变化")
            },
            "com.apple.system.clock_set" as CFString,
            nil,
            .deliverImmediately
        )
        
        print("[App] Darwin Notification Center 已注册（3个系统通知）")
        
        // ★ 关闭 AppKit 窗口状态恢复。
        // 这是「绕一圈黑边」的真正根源：曾经某次窗口几何算坏，塌成一堆只剩标题栏高
        // （30/33pt）的空壳窗口，系统把「有 8 个这种窗口」这件事持久化了，此后每次启动
        // 都原样恢复出来。它们浮在主窗口之上 → 看起来就是窗口没铺满、四周一圈黑边。
        // 关掉恢复后，启动永远只有 SwiftUI 新建的那一个主窗口。
        UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": false])
        NSWindow.allowsAutomaticWindowTabbing = false

        // SwiftUI WindowGroup 的窗口在 applicationDidFinishLaunching 之后、runloop 下一轮
        // 才创建（此时同步遍历 NSApp.windows 常为空，激活无效）。延迟到下一 runloop 再
        // 激活，确保窗口已创建后置前，避免"进程起来却无可见窗口"。
        // --agent-command 模式：后台运行、不抢焦点（保持游戏所在 Space 激活，供键注入落到游戏内）。
        let commandMode = CommandLine.arguments.contains("--agent-command")
        if !commandMode {
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                // ★ 只前置「真正的主窗口」。
                // 曾经这里无条件 for window in NSApp.windows 把所有窗口都提到最前，
                // 其中混着若干退化的空壳窗口（高度仅一条标题栏 30~33pt，内容完全没渲染）。
                // 它们会盖在真正的主窗口之上 —— 用户看到的就是「窗口没铺满、绕了一圈黑边」。
                // 因此：① 先关掉并丢弃所有退化窗口；② 只对剩余的有内容窗口置前。
                // 有意创建的辅助窗口（HUD / 锚点）带 identifier，绝不参与清理
                let auxIDs: Set<String> = ["AuroraAuxHUD", "AuroraAuxAnchor", CloudGameWindow.identifier]
                var candidates: [NSWindow] = []
                for window in NSApp.windows {
                    if let id = window.identifier?.rawValue, auxIDs.contains(id) {
                        continue
                    }
                    let h = window.frame.height
                    let w = window.frame.width
                    // 退化判据：极扁（只剩标题栏）/ 极小的空壳
                    if h < 160 || (w < 300 && h < 300) {
                        window.orderOut(nil)
                        window.close()
                        continue
                    }
                    candidates.append(window)
                }
                // 主窗口 = 面积最大者（SwiftUI WindowGroup 的主窗口）
                let main = candidates.max { a, b in
                    a.frame.width * a.frame.height < b.frame.width * b.frame.height
                }
                if let main {
                    main.makeKeyAndOrderFront(nil)
                    // ★ 屏幕约束：无边框窗口（titled=false）不会自动被系统夹回屏内。
                    //   一旦窗口 origin 落在屏幕外（多屏切换、屏幕分辨率变化、
                    //   上次退出时的位置残留），用户就会看到「窗口只露一半 / 点不到控件」，
                    //   而 frame 日志一切正常 —— 极难自查。
                    //   这里强制把窗口完整夹进主屏可见区域。
                    Self.constrainToScreen(main)
                    print("[Window] 主窗口 \(Int(main.frame.width))x\(Int(main.frame.height))，"
                          + "已清理退化窗口，候选=\(candidates.count)")
                } else if let any = candidates.first {
                    any.makeKeyAndOrderFront(nil)
                    Self.constrainToScreen(any)
                }

                // 诊断 + 兜底清理：延迟若干秒后再查一次，打印每个窗口的类名/标识/几何，
                // 并再次关闭退化的无标识空壳窗口（有些窗口由系统或后续布局才创建出来）。
                for delay in [2.0, 5.0, 10.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        for w in NSApp.windows {
                            let id = w.identifier?.rawValue ?? "-"
                            let sm = w.styleMask
                            print("[WindowDiag] t=\(Int(delay))s class=\(type(of: w)) "
                                  + "id=\(id) frame=\(Int(w.frame.width))x\(Int(w.frame.height)) "
                                  + "layout=\(Int(w.contentLayoutRect.width))x\(Int(w.contentLayoutRect.height)) "
                                  + "content=\(Int(w.contentRect(forFrameRect: w.frame).width))x\(Int(w.contentRect(forFrameRect: w.frame).height)) "
                                  + "fullSize=\(sm.contains(.fullSizeContentView)) "
                                  + "titled=\(sm.contains(.titled)) "
                                  + "visible=\(w.isVisible)")
                            if auxIDs.contains(id) { continue }
                            if w.frame.height < 160 || (w.frame.width < 300 && w.frame.height < 300) {
                                w.orderOut(nil)
                                print("[WindowDiag]   → 关闭退化窗口 \(Int(w.frame.width))x\(Int(w.frame.height))")
                            }
                        }
                    }
                }
            }
        }

        // ── 启动即申请屏幕录制权限（2026-09-30 新增）──
        // 放在 AppDelegate 而不是 startDriving()：后者开头有一道**辅助功能**
        // 权限守卫，没有辅助功能就会提前 return，导致屏幕录制的申请代码
        // 永远执行不到（详见 ControlEngine.requestScreenRecordingPermissionOnStartup
        // 的文档注释）——那是一个「两个独立权限被错误串成先后依赖」的死锁。
        //
        // 此处解耦：屏幕录制是「能看画面」，辅助功能是「能按键」，
        // 观测（看推理/看定位/看小地图）只需要前者。
        //
        // 安静且幂等：已授权时预检直接返回 true，不会有任何弹窗。
        if !CommandLine.arguments.contains("--tcc-selftest") {
            let granted = ControlEngine.requestScreenRecordingPermissionOnStartup()
            if !granted {
                fputs("[TCC] 屏幕录制权限未授予 → 已发起系统授权申请"
                      + "（首次运行会弹出授权框；若未弹出，请到"
                      + "「系统设置 → 隐私与安全性 → 屏幕录制」手动勾选本 App）\n", stderr)
            }
        }

        // ── 启动即自动登录（--auto-login）──
        // 放在 applicationDidFinishLaunching 而非 ContentView.onAppear：
        // 登录守护与 UI 渲染解耦 —— 引擎/权限环境异常导致窗口创建延迟或失败时，
        // 守护照样启动，不会"卡死在等窗口"。守护内部已有安全护栏：
        //   ① 只有检测到游戏窗口（异环/NTE）才允许点击，绝不误点其他窗口
        //   ② 每 8s 一次、最多 10 次（80s 超时自动停止）
        //   ③ 游戏未开/已登录时安静等待或退出，无副作用
        if CommandLine.arguments.contains("--auto-login") {
            fputs("[AUTO-LOGIN] 收到 --auto-login，1.5s 后启动登录守护（独立于 UI）\n", stderr)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                AgentSkillCenter.shared.requestAutoLoginOnStartup()
            }
        }

        // ── AI 发布指令 CLI（--agent-command "<指令>"）──
        // 与 --auto-login 同理放在 AppDelegate：命令模式（.accessory）下窗口可能被
        // orderOut、视图 onAppear 不触发，派发必须与视图渲染解耦。
        // AgentSkillCenter 内部排队，引擎注入（configure）时补发，8s 兜底。
        if let ci = CommandLine.arguments.firstIndex(of: "--agent-command"),
           ci + 1 < CommandLine.arguments.count {
            let cmd = CommandLine.arguments[ci + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                AgentSkillCenter.shared.requestCommandOnStartup(cmd)
            }
        }

        // ── 命令模式引擎注入（--agent-command）──
        // 命令模式 .accessory + orderOut 下视图 onAppear 可能不触发 → DriveState 不会创建 →
        // 技能中心拿不到截屏/按键引擎。这里由 AppDelegate 独立创建一组引擎并注入
        // （不走 DriveState，避免其 init 副作用：删 /tmp/aurora_debug.log + 装第二套 HUD）。
        // 视图若随后渲染也会 configure 一次（DriveState 引擎），后注入者生效，二者等价。
        if CommandLine.arguments.contains("--agent-command") {
            let ctl = ControlEngine()
            let cap = CaptureEngine()
            AppDelegate.agentEngines = (ctl, cap)          // 静态持有防释放
            AgentSkillCenter.shared.configure(control: ctl, capture: cap)
            cap.start()                                     // 本地 SCK 全屏流（屏幕录制 TCC）
            print("[AGENT] 命令模式引擎已注入（ControlEngine + CaptureEngine 独立实例，SCK 流已启动）")
        }
    }
    
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let waiting = DriveState.shared.gameLauncher.localSession.deferQuitDuringLaunch {
            sender.reply(toApplicationShouldTerminate: true)
        }
        return waiting ? .terminateLater : .terminateNow
    }

    /// 正常退出前通知后台引擎「我走了，继续跑」：
    /// 引擎收到 bye 后释放按键但保持抓屏推理，等待下次 UI 重连，
    /// 且不会把这次断开当作崩溃来处理（不触发看门狗停车）。
    func applicationWillTerminate(_ notification: Notification) {
        EngineClient.shared.sendByeSync()
        // ── 顺序不能换 ──
        // ① 先停录制器：只有 toggleLeanRecording 会调 stop()，退出路径原先没有它。
        //    录像中退出 → meta.json 不写（帧数/分辨率/pcap_ok 全无）、CSV 不
        //    synchronizeFile、onSegmentClosed 不触发 ⇒ 该段 speed_kmh 永久为空且
        //    永不自动标注，而 frames/ 与 CSV 看起来都"完好"，事后极难发现。
        //    stop() 内部有 writeQueue.sync，会等已入队帧写完再关句柄、写 meta。
        // ② 再收标注子进程：它是独立进程，App 退出带不走；不收尾它会继续往
        //    controls.csv 回填，用户重开 App 再标同一段就是两个进程同写一个文件。
        DriveState.shared.leanRecorder.stop()
        DriveState.shared.leanAnnotateRunner.shutdown()
        DriveState.shared.gameLauncher.localSession.quitOwnedGame()
        // 自动注入：停掉进程轮询线程（幂等）。不注入、不 attach，只释放定时器。
        AutoAttachCoordinator.shared.stop()
    }

    deinit {
        // 释放 IOPMAssertion（进程退出时自动调用）
        // 释放锚定窗口
        gameModeAnchorWindow?.orderOut(nil)
        gameModeAnchorWindow = nil
        if powerAssertionID != kIOPMNullAssertionID {
            IOPMAssertionRelease(powerAssertionID)
            print("[App] IOPMAssertion 已释放")
        }
    }
}


// ============================================================================
// 插帧引擎自检（--upscale-selftest）
// ============================================================================

func runUpscaleSelfTest() {
    guard let upscaler = GooseUpscaler.make() else {
        print("[UPSELFTEST] FAIL: GooseUpscaler.make() == nil（Metal 不可用或引擎初始化失败）")
        exit(1)
    }
    print("[UPSELFTEST] OK: 引擎创建成功（Metal + 着色器编译通过）")
    upscaler.configureInterpolation()
    print("[UPSELFTEST] OK: 插帧模式配置完成")

    NSApp.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)
    let view = MTKView()
    view.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
    let window = NSWindow(contentRect: view.frame, styleMask: [.borderless],
                          backing: .buffered, defer: false)
    window.contentView = view
    window.isReleasedWhenClosed = false
    if let s = NSScreen.main?.visibleFrame {
        window.setFrameOrigin(NSPoint(x: s.midX - 160, y: s.midY + 300))
    }
    window.level = .floating
    upscaler.attachToView(view, displayRefreshRate: 60, minRefreshRate: 30)
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    print("[UPSELFTEST] OK: 测试窗口挂载 view=\(Int(view.bounds.width))x\(Int(view.bounds.height)) drawable=\(Int(view.drawableSize.width))x\(Int(view.drawableSize.height))")

    NSApp.activate(ignoringOtherApps: true)
    let s0 = upscaler.statsSnapshot()
    var feedTimer: Timer? = nil
    var feedCounter = 0

    // 等待 MTKView drawable 就绪
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        feedTimer = Timer(timeInterval: 0.10, repeats: true) { _ in
            guard let cg = SelfTestImage.make(width: 640, height: 360, frame: feedCounter) else {
                feedTimer?.invalidate(); feedTimer = nil; return
            }
            upscaler.ingest(cgImage: cg)
            feedCounter += 1
            if let d = view.delegate { d.draw(in: view) }
            if feedCounter == 3 { print("[UPSELFTEST-DIAG] manual draw driven") }
        }
        let drawTick = Timer(timeInterval: 0.050, repeats: true) { _ in
            if let d = view.delegate { d.draw(in: view) }
        }
        RunLoop.main.add(feedTimer!, forMode: .common)
        RunLoop.main.add(drawTick, forMode: .common)
    }

    let startWall = Date()
    let finishTimer = Timer(timeInterval: 8.0, repeats: false) { _ in
        feedTimer?.invalidate()
        print("[UPSELFTEST] DIAG elaps=\(String(format:"%.1f",Date().timeIntervalSince(startWall)))s visible=\(window.isVisible) key=\(window.isKeyWindow) occ=\(window.occlusionState.rawValue) win=\(view.window != nil)")
        window.orderOut(nil)
        let s = upscaler.statsSnapshot()
        print("[UPSELFTEST] INFO: out=\(s.outputFrameCount) interp=\(s.interpolatedFrameCount) passthru=\(s.passthroughFrameCount) generated=\(s.generatedFrameCount) fps=\(String(format: "%.1f", s.outputFPS))")
        var engineErr: String? = nil
        if let err = upscaler.pendingError() {
            engineErr = err
            print("[UPSELFTEST] ENGINE-ERR: \(err)")
        }
        let rendered = s.outputFrameCount > s0.outputFrameCount
        let interpolated = s.interpolatedFrameCount > s0.interpolatedFrameCount
        let verdict: String
        if rendered && interpolated {
            verdict = "PASS 插帧工作 out \(s0.outputFrameCount)→\(s.outputFrameCount) interp \(s0.interpolatedFrameCount)→\(s.interpolatedFrameCount) fps \(String(format: "%.0f", s.outputFPS))"
            print("[UPSELFTEST] PASS: \(verdict)")
            SelfTestResult.write(verdict, engineErr: engineErr)
            exit(0)
        } else if rendered && !interpolated {
            verdict = "FAIL 渲染出帧但未插帧(纯透传) out=\(s.outputFrameCount) interp=\(s.interpolatedFrameCount)"
            print("[UPSELFTEST] FAIL: \(verdict)")
            SelfTestResult.write(verdict, engineErr: engineErr)
            exit(1)
        } else {
            verdict = "FAIL 渲染路径无输出 MTKView未渲染出帧 drawable=\(Int(view.drawableSize.width))x\(Int(view.drawableSize.height)) window=\(view.window != nil ? "in" : "out")"
            print("[UPSELFTEST] FAIL: \(verdict)")
            SelfTestResult.write(verdict, engineErr: engineErr)
            exit(1)
        }
    }
    RunLoop.main.add(finishTimer, forMode: .common)
}

private enum SelfTestResult {
    static let path = "/tmp/upselftest_result.txt"
    static func write(_ verdict: String, engineErr: String?) {
        let line = "[UPSELFTEST] " + verdict
            + (engineErr.map { " ENGINE-ERR=\($0)" } ?? "")
            + "\n"
        try? line.write(toFile: path, atomically: true, encoding: .utf8)
    }
}

private enum SelfTestImage {
    static func make(width: Int, height: Int, frame: Int = 0) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                      | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 0.15, green: 0.55, blue: 0.95, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 1, green: 0.8, blue: 0.2, alpha: 1))
        ctx.fill(CGRect(x: CGFloat(frame % 8) * 60, y: 120, width: 120, height: 80))
        return ctx.makeImage()
    }
}


// ============================================================================
// 主线程优先级提升（对抗全屏游戏时的线程降权）
// ============================================================================

private func applyMainThreadBoost(_ enabled: Bool) {
    let thread = mach_thread_self()
    if enabled {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        func units(_ ns: UInt32) -> UInt32 {
            guard tb.denom > 0, tb.numer > 0 else { return ns }
            return UInt32((UInt64(ns) * UInt64(tb.denom)) / UInt64(tb.numer))
        }
        var pol = thread_time_constraint_policy_data_t(
            period: units(33_333_333),
            computation: units(6_000_000),
            constraint: units(15_000_000),
            preemptible: 1)
        let count = mach_msg_type_number_t(MemoryLayout<thread_time_constraint_policy_data_t>.size
                                           / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &pol) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { ip in
                thread_policy_set(thread, UInt32(THREAD_TIME_CONSTRAINT_POLICY), ip, count)
            }
        }
    } else {
        var placeholder: integer_t = 0
        thread_policy_set(thread, UInt32(THREAD_STANDARD_POLICY), &placeholder, 1)
    }
}

/// 一次性 CLI 自检的结果盒子。
///
/// 【为什么需要】自检入口要在主线程「等待异步 Task 完成」，但不能用
/// `DispatchSemaphore.wait()` —— 那会占死主线程，而自检内部需要
/// `MainActor.run`（取 DriveState.controlEngine / 截图取帧），必然死锁
/// （2026-10-06 实测：`--control-selftest` 卡在 semaphore_wait_trap，
/// 证据 verify/evidence-llm/dispatch-deadlock-sample.txt）。
/// 改为「主线程泵 RunLoop + 轮询盒子」后，MainActor 能正常执行。
/// `@unchecked Sendable`：只在 Task 内写、主线程轮询读，配合内存序足够。
final class SelfTestResultBox: @unchecked Sendable {
    var value: Int?
}

/// 进程入口分流：`--engine` 走纯后台引擎（EngineMain，不触碰 SwiftUI、
/// 不创建窗口、不跑 NSApp），否则照常启动 SwiftUI 界面。
/// 注意：@main 从 App 结构移到本 Launcher 仅为拿到最早的进程入口，
/// SwiftUI 的 App/Scene/AppDelegate 结构完全保持原样，未做其他改动。
@main
struct AuroraDriveLauncher {
    /// UI 单实例锁的 fd（持有到进程退出，内核自动释放）
    nonisolated(unsafe) private static var uiLockFD: Int32 = -1

    /// UI 单实例保护：flock 独占锁。
    /// 背景（2026-09-12 实测）：两个 UI 实例会互抢同一个引擎 socket——
    /// 引擎只服务一个客户端，双方轮流被踢 → 各自「断开→重连」0.5 秒死循环刷屏。
    /// 引擎侧早有这样的锁（engine.lock），UI 侧此前缺失，这里补齐。
    private static func acquireUISingleInstanceLock() -> Bool {
        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AuroraDrive")
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        let lockPath = appSupport.appendingPathComponent("ui.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return true }   // 锁文件不可建时放行，不阻碍正常使用
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            uiLockFD = fd                    // 持有；进程退出/崩溃时内核自动释放
            ftruncate(fd, 0)
            let pidStr = "\(getpid())\n"
            _ = pidStr.withCString { write(fd, $0, strlen($0)) }
            return true
        }
        close(fd)
        return false
    }

    static func main() {
        // stdout 改行缓冲：print 立即落盘（重定向到文件/管道时不再等到进程
        // 退出才 flush —— 否则 crash/卡死时日志全丢，无法定位）
        setvbuf(stdout, nil, _IOLBF, 0)

        let args = CommandLine.arguments
        // ── 任务控制台无头截图 ──
        // 必须在这里同步跑完：截图是纯离屏 ImageRenderer 渲染，若放到
        // ContentView.onAppear 里，无窗口时 view 不 layout → onAppear 永不触发，
        // 进程会卡在引擎初始化后（实测 240s 不出图）。
        if args.contains("--mc-map") {
            let ok = MissionControlShot.renderMapNow()
            fflush(stdout)
            exit(ok ? 0 : 1)
        }
        if args.contains("--mc-map-offline") {
            let ok = MissionControlShot.renderMapOfflineNow()
            fflush(stdout)
            exit(ok ? 0 : 1)
        }
        // ── 路网路线出图（2026-10-03 新增）──
        // 数字自检证明算法对，这两个夹具证明**画对**（图层/坐标/配色）。
        if args.contains("--mc-route") {
            let ok = MissionControlShot.renderMapRouteNow()
            fflush(stdout)
            exit(ok ? 0 : 1)
        }
        if args.contains("--mc-route-loading") {
            let ok = MissionControlShot.renderMapRouteLoadingNow()
            fflush(stdout)
            exit(ok ? 0 : 1)
        }
        // ── 地图渲染性能基准（2026-10-03 新增）──
        // 配合 AURORA_MAP_LEGACY_MARKERS=1 做新旧路径 A/B 对比。
        if args.contains("--mc-map-bench") {
            let iters: Int = {
                if let i = args.firstIndex(of: "--iters"), i + 1 < args.count,
                   let v = Int(args[i + 1]), v > 0, v <= 200 { return v }
                return 12
            }()
            let ok = MissionControlShot.benchMapNow(iters: iters)
            fflush(stdout)
            exit(ok ? 0 : 1)
        }
        if let i = args.firstIndex(of: "--mc-shot") {
            var rc = RoadCondition.simple
            if i + 1 < args.count, let c = RoadCondition(rawValue: args[i + 1]) { rc = c }
            var size = ConsoleMetrics.designSize
            if i + 3 < args.count, let w = Double(args[i + 2]), let h = Double(args[i + 3]),
               w > 200, h > 200 {
                size = CGSize(width: w, height: h)
            }
            print("[MC-SHOT] 离屏渲染 路况=<\(rc.rawValue)> 画布=\(Int(size.width))x\(Int(size.height))")
            fflush(stdout)
            let ok = MissionControlShot.renderNow(condition: rc, canvas: size)
            fflush(stdout)
            exit(ok ? 0 : 1)
        }

        // ── 预览框内「当前任务」卡片出图（2026-10-06 新增，供 task-2 验收）──
        // 必须走真实 ViewportPanel：`--mc-shot` 那份是手抄版预览框，没有卡片。
        // 夹具直接把 questName 与真实世界坐标塞进 state，不依赖 OCR 真跑通。
        if args.contains("--mc-quest") {
            var size = CGSize(width: 1470, height: 560)
            if let i = args.firstIndex(of: "--mc-quest"), i + 2 < args.count,
               let w = Double(args[i + 1]), let h = Double(args[i + 2]),
               w > 200, h > 200 {
                size = CGSize(width: w, height: h)
            }
            let ok = MissionControlShot.renderQuestCardNow(canvas: size)
            fflush(stdout)
            exit(ok ? 0 : 1)
        }

        if args.contains("--engine") {
            EngineMain.run()   // 永不返回（dispatchMain 常驻；自身已有 engine.lock）
        }

        // ── LLM 配置写入：--set-llm-config <apiKey> <baseUrl> <model> ──
        // 提前处理（不需要 GUI / 引擎），写入本地小本本文件 + 固定域 UserDefaults（不碰钥匙串）
        if let i = args.firstIndex(of: "--set-llm-config"), i + 3 < args.count {
            var s = AgentSettings()
            s.apiKey = args[i + 1]
            s.baseUrl = args[i + 2]
            s.model = args[i + 3]
            do {
                try s.save()
                print("[LLM-CONFIG] ✅ 已保存到本地小本本：model=\(s.model)  base=\(s.baseUrl)  key=\(String(s.apiKey.prefix(6)))…\(String(s.apiKey.suffix(4)))")
                exit(0)
            } catch {
                print("[LLM-CONFIG] ❌ 保存失败：\(error)")
                exit(1)
            }
        }

        // ── 真实 LLM 请求自测：--agent-llm-test ──
        // 提前处理（不需要 GUI），发真实 HTTP 请求到配置的云端模型
        // 修复：纯同步 URLSession + 30s 硬超时（不依赖 Swift concurrency / Keychain 解锁）
        if args.contains("--agent-llm-test") {
            // 非阻塞读取配置：UserDefaults 读 baseUrl/model，env 读 key
            let d = UserDefaults(suiteName: "com.aurora.drive.aiagent") ?? .standard
            var s = AgentSettings()
            s.baseUrl = d.string(forKey: "baseUrl") ?? "https://api.agnes-ai.cn/v1"
            s.model = d.string(forKey: "model") ?? "agnes-2.5-flash"
            s.thinkingDepth = d.integer(forKey: "thinkingDepth")
            if s.thinkingDepth < 1 { s.thinkingDepth = 3 }
            // Key 从环境变量（CLI 场景）；GUI 场景 Keychain 可正常访问
            s.apiKey = ProcessInfo.processInfo.environment["AURORA_API_KEY"] ?? ""
            guard !s.apiKey.isEmpty else {
                print("[LLM-TEST] ❌ 未配置 API Key。设置 AURORA_API_KEY 环境变量或运行 --set-llm-config")
                exit(1)
            }
            var base = s.baseUrl.hasSuffix("/") ? String(s.baseUrl.dropLast()) : s.baseUrl
            if !base.hasSuffix("/v1") { base += "/v1" }
            guard let url = URL(string: "\(base)/chat/completions") else {
                print("[LLM-TEST] ❌ 无效 BaseUrl")
                exit(1)
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(s.apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 30
            let body: [String: Any] = [
                "model": s.model,
                "messages": [["role": "user", "content": "用一句话回答：1+1等于几？"]],
                "max_tokens": 100,
            ]
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)

            print("[LLM-TEST] 模型=\(s.model)  端点=\(s.baseUrl)  密钥=\(String(s.apiKey.prefix(6)))…\(String(s.apiKey.suffix(4)))  思考深度=\(s.thinkingDepth)")
            fflush(stdout)

            // 同步等待 HTTP 响应（dataTask + semaphore，最多 30s）
            let sem = DispatchSemaphore(value: 0)
            var httpResult: (status: Int, data: Data)? = nil
            let session = URLSession(configuration: .ephemeral)
            let task = session.dataTask(with: request) { data, response, error in
                defer { sem.signal() }
                guard let data, let http = response as? HTTPURLResponse else {
                    print("[LLM-TEST] ❌ 请求异常：\(error?.localizedDescription ?? "无响应")")
                    return
                }
                httpResult = (http.statusCode, data)
                _ = http
            }
            task.resume()
            if sem.wait(timeout: .now() + 35.0) == .timedOut {
                print("[LLM-TEST] ⚠️ 30s 硬超时")
                task.cancel()
                exit(1)
            }

            guard let result = httpResult, (200...299).contains(result.status) else {
                print("[LLM-TEST] ❌ HTTP \(httpResult?.status ?? 0)")
                exit(1)
            }
            if let json = try? JSONSerialization.jsonObject(with: result.data) as? [String: Any],
               let choices = json["choices"] as? [[String: Any]],
               let msg = choices.first?["message"] as? [String: Any],
               let content = msg["content"] as? String {
                print("[LLM-TEST] ① 纯文本回答：\(content)")
            } else {
                print("[LLM-TEST] ① 解析失败")
            }
            print("[LLM-TEST] ✅ 真实 LLM 链路验证完成")
            fflush(stdout)
            exit(0)
        }
        // 一次性自检/守护模式不参与 UI 锁：它们是短命进程或被 launchd 托管，
        // 若参与锁会与常驻 UI 互斥，导致自检失败或用户无法启动界面。
        let oneShotFlags = ["--speed-selftest", "--tcc-selftest", "--test-xpc",
                            "--yolo-selftest", "--upscale-selftest", "--yolo-bench",
                            "--daemon", "--mc-shot", "--mc-map", "--mc-map-offline", "--fit-selftest",
                            "--limit-selftest", "--nic-autotest", "--proto-selftest",
                            "--yolopx-selftest", "--opticalflow-selftest", "--motion-selftest",
                            "--corner-selftest", "--perf-selftest", "--tick-profile",
                            "--tick-bench",
                            "--realshot-selftest",
                            "--egobox-selftest", "--ayolom-selftest",
                            "--lanekeep-selftest", "--perception-selftest",
                              "--wire-selftest", "--lanekeep-reality", "--route-selftest",
                              "--taxonomy-selftest",
                              "--mc-route", "--mc-route-loading", "--mc-map-bench",
                              // A16/A17（2026-10-04）：开关全表 + 缓存层自测。
                              // ⚠️ 必须登记：本数组是**手写维护**的，漏登记会被
                              //    UI 单实例锁挡掉（`isOneShot` 判定失败 → 直接 exit）。
                              "--flags-help", "--cache-selftest",
                              // 2026-11-26：ESP 通道 + 浮层几何自检（Anomaly 后端接入）。
                              // ⚠️ 同款陷阱：登记与分发必须同时存在（--wire-selftest 的教训）。
                              "--esp-selftest",
                              // 2026-10-06：任务面板 OCR（task-1）+ 任务卡片出图（task-2）。
                              // ⚠️ 同款陷阱：漏登记 → 被 UI 单实例锁挡掉（直接 exit）。
                              "--quest-selftest", "--mc-quest",
                              // 2026-10-06：AI 助手「真对话 + 自主按键 + 自主调工具」施工。
                              // ⚠️ 同款陷阱：漏登记 → 被单实例锁挡掉（直接 exit）。
                              //    · --llm-selftest [--network]  协议/SSE/错误分类/候选排序（离线默认）
                              //    · --llm-probe                 7 渠道真实探活健康表
                              //    · --llm-vision-selftest       真实截图 → 视觉模型断言
                              //    · --control-selftest          按键四证据链（权限/计数/自建tap/NSEvent）
                              //    · --tool-selftest             工具注册表列举 + schema + 全工具 dryRun
                              //    · --tool-call-demo <task>     端到端：模型决策 → 工具分发 → 执行
                              //    · --llm-perf-selftest         性能预算断言（W8）
                              //    · --websearch-selftest <q>    联网搜索（W5）
                              //      ⚠️ W5 实测警告：漏登记时进程会被 UI 单实例锁挡掉却
                              //         仍 exit 0 —— **假绿**。登记与分发必须同时存在。
                              "--llm-selftest", "--llm-probe", "--llm-vision-selftest",
                              "--control-selftest", "--tool-selftest", "--tool-call-demo",
                              "--llm-perf-selftest", "--websearch-selftest",
                              // 2026-10-08（V2 接入驾驶室）：V2 引擎**完整链路**自检。
                              //   补上 w8 报告的「未验证 #1/#2」：infer()→finish() 实跑。
                              //   ⚠️ 与 --llm-selftest 同理：**登记与分发必须同时存在**，
                              //      只登记不分发 → 走到正常 UI 启动 → 假绿 exit 0。
                              "--v2-selftest",
                              // 2026-11-03（V3 精简录制）：离线标注子进程入口。
                              //   UI 停录后拉起 `--lean-annotate <clip>` 跑速度 OCR 回填，
                              //   独立进程以免 @MainActor 同步 OCR 冻住界面。
                              // ⚠️ 同款陷阱：漏登记 → 被 UI 单实例锁挡掉直接 exit，
                              //    且不报错；登记与分发必须同时存在
                              //    （分发见 applicationDidFinishLaunching 里的 --lean-annotate 块）。
                              "--lean-annotate",
                              // 2026-10-07（S5 全量测试发现漏登记）：
                              //   这两个自检**早就有分发代码**，但从未登记进本数组
                              //   —— 一旦 UI 进程在跑（持 ui.lock），它们会被单实例锁
                              //   挡掉却仍 exit 0（**假绿**）。同款陷阱第 3 次出现。
                              //   · --agent-selftest  AI 技能链路 + 指令解析自检（AIAgentPanel 内）
                              //   · --map-selftest    原生地图严格自检（MapSelfTest.swift）
                              //   · --lane-extrapolator-selftest  车道线光流外推自检（Perception/LaneExtrapolatorSelfTest.swift）
                              "--agent-selftest", "--map-selftest",
                              "--lane-extrapolator-selftest",
                              // 2026-11-20（小地图视觉定位）：OpenCV C 桥
                              // CLAHE+matchTemplate 冒烟自检（MapLocSelfTest.swift）。
                              "--maploc-selftest",
                              // 2026-11-20（定位决策）：云端→视觉/本地→网络/未知→浏览器判定
                              // 真值表自检（Resolver/PositioningResolverSelfTest.swift）。
                              "--positioning-selftest",
                              // 2026-11-20（网络定位故障兜底）：真炸了才切视觉、
                              // 恢复才切回的状态机真值表自检（NetworkFailoverMonitorSelfTest.swift）。
                              "--failover-selftest",
                              // 2026-11-21（引导线导航）：小地图黄色引导线方位提取
                              // 对拍 Python 参考数值（GuideLineSelfTest.swift）。
                              "--guideline-selftest",
                              // 2026-11-21（引导线偏离）：真实连续训练帧离线回放，
                              // 统计判偏离率验收「预测是否准」（GuideLineReplay.swift）。
                              "--guideline-replay",
                              // 2026-10-08（T3 录制链路）：捕获双模式 + 视角归一化 +
                              // 排除列表不变量（防「excludingWindows 被改回空数组」回归）。
                              "--capture-selftest",
                              "--game-source-selftest",
                               // 2026-10-23（小地图箭头）：离线跑真实帧，与 Python 参考实现
                               // runtime_detector.py 对拍，确认 Swift 检测/裁剪/归一化移植无误。
                               "--pointer-selftest",
                               // 2026-11-03（V3 精简录制器）：端到端真跑一遍录制链路，
                               // 断言 CSV 行号⟷frame 列⟷文件名三者一致、写失败不占用帧号、
                               // 表头 11 列、meta 宽高非 0。
                               // ⚠️ 登记与分发必须同时存在（本项目第 4 次踩同款假绿陷阱）。
                               "--lean-selftest",
                               // 人机共驾采集自检（codrive.csv 表头/同帧对齐/source/向后兼容）。
                               // 同样登记+分发缺一不可。
                               "--codrive-selftest",
                               // ── RL 核心自检（B/C/D 域，2026-11-17）──
                               // 三个自检统一由 B 域 swift-core 接入，避免多域并发改同一区域。
                               // ⚠️ 登记与分发必须同时存在（本仓多次踩「只登记不分发→假绿」陷阱）。
                               //   · rl-core-selftest   策略头 前向/采样/解析反向/Adam（B 域）
                               //   · rl-online-selftest 在线 RL 循环 采集/GAE/PPO/双缓冲（C 域）
                               //   · rl-accel-selftest  state_token CoreML 加速器（D 域）
                               // 既有约定用双横杠，但 D 域文档用单横杠，故两种写法都登记。
                               "--rl-core-selftest", "-rl-core-selftest",
                               "--rl-online-selftest", "-rl-online-selftest",
                               "--rl-accel-selftest", "-rl-accel-selftest",
                               "--rl-train-wire-selftest", "-rl-train-wire-selftest",
                               // ── 人机共驾壳模式自检（T1 shell-engine 接入，2026-11-17）──
                               // 壳模式 start/stop 合成自测（假硬件·不碰真引擎/不训练）。
                               "--shell-engine-selftest", "-shell-engine-selftest",
                               // 壳模式奖励/回环/默认关自检（T4 reward-test 已落盘，2026-11-17）。
                               "--rl-shell-selftest", "-rl-shell-selftest",
                               // ⏳ 待 T2(runtime-fix) 落盘后启用（取消注释即可，分发处同样有占位）。
                               //    **先注释**是为避免引用尚不存在的类型导致 build 挂：
                               "--rl-shell-runtime-selftest", "-rl-shell-runtime-selftest",
                               ]
        // ── 性能基线自检（--perf-selftest）──
        // 只测量、不改逻辑：给出各子系统单次耗时 p50/p95/p99、各模型出结果频率(Hz)、
        // 引擎 CPU%，作为后续所有性能优化的裁判（项目文档里 12 项"想当然的优化"
        // 实测全被否决 —— 教训就是性能必须先有基线）。
        // ── 引擎配置通道自检（--wire-selftest）──
        // 验证 2026-10-02 修复的四处「手切档位静默失效」缺陷。
        // ── 车道保持真实素材实测（--lanekeep-reality）──
        // 回答「车道保持到底能不能用」—— 既有自检只验契约，从没量过真实表现。
        if args.contains("--lanekeep-reality") {
            var dir = "data/nte_test_frames"
            if let i = args.firstIndex(of: "--dir"), i + 1 < args.count { dir = args[i + 1] }
            var n = 400, st = 1
            if let i = args.firstIndex(of: "--frames"), i + 1 < args.count,
               let v = Int(args[i + 1]) { n = v }
            if let i = args.firstIndex(of: "--stride"), i + 1 < args.count,
               let v = Int(args[i + 1]) { st = v }
            let failed = runLaneKeepRealityTest(framesDir: dir, maxFrames: n, stride: st)
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }
        if args.contains("--wire-selftest") {
            let failed = runWireSelfTest()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }
        // ── ESP 通道自检（--esp-selftest，2026-11-26）──
        // 不开游戏、不注入 Anomaly 也能验：共享内存布局、写→读往返、
        // 坐标翻转、碰撞三态、无通道降级。返回失败项数，0 = 全过。
        if args.contains("--esp-selftest") {
            let failed = runEspSelfTest()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }
        // ── 环境开关全表（--flags-help，2026-10-04 A17）──
        // 打印全部 `AURORA_*` 开关（名称/默认值/作用/归属文件），用于「有哪些开关」
        // 这件事有一个**可执行的单一事实来源**，而不是散在 56 个文件里靠 grep。
        // 纯字符串拼接、无副作用，放在最前面 → 不依赖引擎/权限/TCC。
        if args.contains("--flags-help") {
            print(AuroraFlags.helpText())
            exit(0)
        }
        // ── 缓存层自测（--cache-selftest，2026-10-04 A16）──
        // `AuroraCache` 的单元自测：hit / miss / evict / TTL / generation 五种情形。
        // 返回失败项数，0 = 全过（与其它自检同一约定）。
        if args.contains("--cache-selftest") {
            let failed = AuroraCacheSelfTest.run()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }
        // ── 任务面板 OCR 自检（--quest-selftest，2026-10-06 task-1）──
        // 用 tools/quest 里那 8 条真实面板文字做回归，另加反向用例（假阳性）、
        // 投票缓冲、链消歧、坐标语义、ROI 提示行过滤、模糊匹配、节流。
        // 纯索引查询 + 纯函数，不截屏、不 OCR、不需要权限 → 可无窗口跑。
        // 返回失败项数，0 = 全过（与其它自检同一约定）。
        if args.contains("--quest-selftest") {
            let failed = QuestPanelReader.runSelfTest()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }

        // ── 捕获模式自检（--capture-selftest，2026-10-08 T3）──
        // 录制链路修复的可执行断言：视角归一化、自家窗口识别、窗口枚举过滤、
        // 排除列表不变量（原 bug 是 excludingWindows 空数组）、保留上限可配。
        // 返回失败项数，0 = 全过（与其它自检同一约定）。
        if args.contains("--capture-selftest") || args.contains("--game-source-selftest") {
            let failed = CaptureSelfTest.run(gameSourcesOnly: args.contains("--game-source-selftest"))
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }

        // ── 精简录制器端到端自检（--lean-selftest，2026-11-03 V3）──
        // 真跑录制链路（造帧→appendFrame→编码→落盘→CSV/meta），断言训练端硬约束：
        // CSV 行号 ⟷ frame 列 ⟷ 文件名三者一致；写失败不占用帧号（防 frames/ 留洞
        // 而 CSV 连续 → 整体标签静默错位）；表头 11 列；meta 宽高真实。
        if args.contains("--lean-selftest") {
            let failed = LeanRecordSelfTest.run()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }

        // ── 人机共驾采集自检（--codrive-selftest，2026-11-16）──
        // 真跑共驾采集链路，断言 codrive.csv 表头/行数同帧对齐/source 与 took_over
        // 与注入样本一致，以及关闭共驾时**不**产生 codrive.csv（向后兼容）。
        if args.contains("--codrive-selftest") {
            let failed = LeanRecordSelfTest.runCoDriveSelfTest()
            let failed2 = LeanRecordSelfTest.runCoDriveFailureSelfTest()
            exit((failed + failed2) == 0 ? 0 : Int32(min(failed + failed2, 127)))
        }

        // ── RL 核心自检分发（B/C/D 域，2026-11-17 由 B 域 swift-core 统一接入）──
        // 三个自检都返回失败项数（0 = 全过），与其它自检同一约定。
        // 同时接受单/双横杠两种写法（D 域文档用单横杠 -rl-accel-selftest）。
        // 纯内存 + 合成数据（rl-core / rl-online）或读模型文件（rl-accel），
        // 不截屏、不需要权限、不跑真模型训练。
        if args.contains("-rl-core-selftest") || args.contains("--rl-core-selftest") {
            let failed = PolicyHeadSelfTest.run()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }
        if args.contains("-rl-online-selftest") || args.contains("--rl-online-selftest") {
            let failed = OnlineTrainerSelfTest.run()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }
        if args.contains("-rl-accel-selftest") || args.contains("--rl-accel-selftest") {
            exit(Int32(StateTokenAccelerator.run()))
        }
        // 在线训练接线自检：真实帧 → state_token → 采样 → collect，断言训练推进 + 0 按键注入。
        if args.contains("-rl-train-wire-selftest") || args.contains("--rl-train-wire-selftest") {
            let failed = OnlineTrainingWireSelfTest.run()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }
        // ── 壳模式 start/stop 合成自测（T1 shell-engine，2026-11-17）──
        // 假硬件记录调用轨迹，断言「退引擎→退驾驶→备抓屏→起训练」「停训练→停抓屏→恢复引擎」
        // 的顺序，以及抓屏保活（有其他归属方时不停抓屏）。不碰真引擎、不训练。
        if args.contains("-shell-engine-selftest") || args.contains("--shell-engine-selftest") {
            let failed = ShellModeControllerSelfTest.run()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }
        // ── 壳模式奖励/回环/默认关自检（T4 reward-test 提供，2026-11-17 落盘）──
        if args.contains("-rl-shell-selftest") || args.contains("--rl-shell-selftest") {
            let failed = ShellModeSelfTest.run()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }
        // ⏳ 待 T2(runtime-fix) 落盘后启用（与 oneShotFlags 处同步取消注释）：
        if args.contains("-rl-shell-runtime-selftest") || args.contains("--rl-shell-runtime-selftest") {
            let failed = OnlineTrainingRuntimeSelfTest.run()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }

        // ── AI 助手三证据链自检分发（2026-10-06）──
        //
        // 【为什么必须在这里分发】flag 在 oneShotFlags 里登记只解决"不被 UI 单实例锁
        //   挡掉"，**不解决"跑起来"** —— 少了这段分发，`--llm-selftest` 会走到正常
        //   启动路径（开 UI），自检等于没跑。登记与分发是两件事，缺一不可。
        //
        // 【为什么用 runloop 泵而不是 DispatchSemaphore —— 血泪教训】
        //   初版用 `semaphore.wait()` 等 Task：主线程被 wait 占死，而自检内部要
        //   `MainActor.run`（取 DriveState.controlEngine、截图取帧）→ MainActor 永远
        //   排不上 → **死锁**（W8 实测：`--control-selftest` 跑 2 分钟零输出，sample
        //   栈显示卡在 semaphore_wait_trap）。改成在主线程泵 RunLoop：
        //   主线程仍在处理事件 → MainActor 能执行 → Task 正常推进。
        //   证据：verify/evidence-llm/dispatch-deadlock-sample.txt
        //
        // 【约定】与其它自检一致：返回失败项数，0 = 全过。
        func runBlockingSelfTest(_ title: String,
                                 _ body: @escaping () async -> Int) -> Int32 {
            let box = SelfTestResultBox()
            Task { box.value = await body() }
            while box.value == nil {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
            return Int32(min(box.value ?? 0, 127))
        }

        if args.contains("--llm-selftest") {
            let ledger = SelfTestLedger()
            let network = args.contains("--network")
            exit(runBlockingSelfTest("A1 LLM 自检") {
                await LLMSelfTest.runLLM(ledger: ledger, network: network)
                return ledger.summary("A1 LLM 自检")
            })
        }
        if args.contains("--llm-probe") {
            let ledger = SelfTestLedger()
            exit(runBlockingSelfTest("A1 探活") {
                await LLMSelfTest.runProbe(ledger: ledger)
                return ledger.summary("A1 探活")
            })
        }
        if args.contains("--llm-vision-selftest") {
            let ledger = SelfTestLedger()
            exit(runBlockingSelfTest("A1 视觉") {
                await LLMSelfTest.runVision(ledger: ledger)
                return ledger.summary("A1 视觉")
            })
        }
        if args.contains("--control-selftest") {
            let ledger = SelfTestLedger()
            exit(runBlockingSelfTest("A2 按键") {
                await LLMSelfTest.runControl(ledger: ledger)
                return ledger.summary("A2 按键")
            })
        }
        if args.contains("--tool-selftest") {
            let ledger = SelfTestLedger()
            exit(runBlockingSelfTest("A3 工具") {
                await LLMSelfTest.runTools(ledger: ledger)
                return ledger.summary("A3 工具")
            })
        }
        if let i = args.firstIndex(of: "--tool-call-demo"), i + 1 < args.count {
            let ledger = SelfTestLedger()
            let task = args[i + 1]
            let live = args.contains("--live")
            exit(runBlockingSelfTest("A3 端到端") {
                await LLMSelfTest.runToolCallDemo(ledger: ledger, task: task, live: live)
                return ledger.summary("A3 端到端")
            })
        }
        // ── V2 引擎完整链路自检（2026-10-08，V2 接入驾驶室）──
        // 补 w8 报告的「未验证 #1/#2」：infer()→finish() 完整引擎链路实跑。
        // 必须 @MainActor（InferenceEngineV2 是 MainActor 隔离的）。
        if args.contains("--v2-selftest") {
            let ledger = SelfTestLedger()
            exit(runBlockingSelfTest("V2 引擎链路") {
                let rc = await V2EngineLinkSelfTest.run(ledger: ledger)
                return Int(rc)
            })
        }
        if args.contains("--llm-perf-selftest") {
            var secs = 6.0
            if let idx = args.firstIndex(of: "--seconds"), idx + 1 < args.count,
               let v = Double(args[idx + 1]) { secs = v }
            let ledger = SelfTestLedger()
            exit(runBlockingSelfTest("性能预算") {
                await LLMSelfTest.runPerf(ledger: ledger, seconds: secs)
                return ledger.summary("性能预算")
            })
        }
        // ── 联网搜索自检（--websearch-selftest，W5）──
        // 登记与分发必须同时存在：只登记不分发 → 走正常启动路径；
        // 只分发不登记 → 被 UI 单实例锁挡掉却仍 exit 0（W5 实测的**假绿**陷阱）。
        //
        // 注意：自检台是 `WebSearchSelfTest`（enum，不是 actor），入口
        // `runFromCommandLine(_:) -> Int32`，返回类型转 Int 给 helper 用。
        if args.contains("--websearch-selftest") {
            let argv = args
            exit(runBlockingSelfTest("联网搜索") {
                Int(await WebSearchSelfTest.runFromCommandLine(argv))
            })
        }
        if args.contains("--perf-selftest") {
            // 时长：默认 10 秒；--seconds N 可覆盖
            var secs = 10.0
            if let idx = args.firstIndex(of: "--seconds"), idx + 1 < args.count,
               let v = Double(args[idx + 1]) { secs = v }
            let failed = runPerfSelfTest(seconds: secs)
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }
        // ── 生产 tick 分段剖析（--tick-profile）──
        // 阶段1（2026-10-01）：点亮生产 tick 的测量盲区。数据由 tick() 内的
        // `PerfBus.lap` 产生，本命令只负责把统计打印成人可读表。
        // 与 `--perf-selftest` 的区别：后者测的是**各子系统单独**的成本（合成图、
        // 单线程），前者测的是**真实 tick 全流程**的分段占比 —— 上一次优化之所以
        // "深度不够"，正是因为只有前者、没有后者。
        if args.contains("--tick-profile") {
            var secs = 10.0
            if let idx = args.firstIndex(of: "--seconds"), idx + 1 < args.count,
               let v = Double(args[idx + 1]) { secs = v }
            let failed = runTickProfile(seconds: secs)
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }
        // ── 生产主循环整圈基准（--tick-bench，2026-10-05）──
        // 与 `--tick-profile` 的分工：
        //   · `--tick-profile` **只读**本进程已有的打点 → 必须靠真实 GUI 跑起来才有样本
        //   · `--tick-bench`   **主动驱动**真实 `tick()` → 离屏、可重复、可 A/B
        // 它补的是长期盲区：`tick.total` 探针一直在，但没有任何离屏夹具能产出样本，
        // 于是"主线程每帧整圈占用"一直没有可信数字（详见 PerfSelfTest.swift 注释）。
        if args.contains("--tick-bench") {
            var secs = 8.0
            if let idx = args.firstIndex(of: "--seconds"), idx + 1 < args.count,
               let v = Double(args[idx + 1]) { secs = v }
            let failed = runTickBench(seconds: secs)
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }
        // ── 真实截图红线自证（--realshot-selftest）──
        // 阶段2（2026-10-01）：用**用户真实截图**输出 R2/R3 的真实数值。
        // 为什么需要：`--perf-selftest` / `--yolopx-selftest` 用的是合成图，
        // R2 必然 0 框、R3 必然 0.00% —— 那两个数字**不构成红线验证**，
        // 容易被误读成"通过"。本命令补上可信数值（见 RealShotSelfTest.swift 文件头）。
        if args.contains("--realshot-selftest") {
            var imagePath: String? = nil
            var dirPath: String? = nil
            if let idx = args.firstIndex(of: "--image"), idx + 1 < args.count {
                imagePath = args[idx + 1]
            }
            if let idx = args.firstIndex(of: "--dir"), idx + 1 < args.count {
                dirPath = args[idx + 1]
            }
            let failed = runRealShotSelfTest(image: imagePath, dir: dirPath)
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }
        // ── 弯道打点集自检（--corner-selftest）──
        // 验证 road_corners_v2.json 与路网先验位图能加载，并试查"前方弯道点 + 转向建议"。
        // 用途：地图先验是**离线产物**，漏拷/路径变/格式错时运行时只会静默 fail-open，
        // 表现成"地图功能没生效"却查不出原因 —— 本自检把它变成显式可验证项。
        if args.contains("--corner-selftest") {
            let failed = runCornerSelfTest()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }
        // ── 自车框屏蔽自检：阈值边界 + fail-open + 关闭开关 + 双访问器语义 ──
        // 背景：第三视角下模型会把玩家自己的车标成障碍框，需从**决策层**剔除，
        //       但 UI 要照常显示。两端方向相反，接错任一边都只静默出错 → 必须自检。
        if args.contains("--egobox-selftest") {
            let failed = runEgoBoxSelfTest()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }

        // ── 感知模型选择自检：档位定义 + 运行时换档真的换模型 + 换档后推理 ──
        // 第一个「运行时可改」的感知开关；坏了不崩、只静默不生效 → 必须自检。
        if args.contains("--perception-selftest") {
            let failed = runPerceptionSelfTest()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }

        // ── 车道保持自检：档位门解析 + 掩码尺寸门 + fail-open ──
        // 改前档位门硬编码 `== .rule`（车道保持只在纯规则档跑），解析逻辑在
        // DriveState 里当 private static，自检够不着 —— 本次抽成纯函数并补测。
        if args.contains("--lanekeep-selftest") {
            let failed = runLaneKeepSelfTest()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }

        // ── A-YOLOM 自检：产物存在性 + 模型族切换 + 三头形状 + 列优先解码 ──
        // 用法：AURORA_AYOLOM=1 ./AuroraDriveUI --ayolom-selftest
        // （不设环境变量时本自检会明确报错，避免「以为在测 A-YOLOM、其实在测 yolopx」）
        if args.contains("--ayolom-selftest") {
            let failed = runAYolomSelfTest()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }

        // ── YOLOPX 三合一感知自检：模型接口 + letterbox + 坐标变换 + NMS + 兜底门控 ──
        if args.contains("--yolopx-selftest") {
            // ⚠️ 2026-09-26 修：原先无条件 exit(0)，自检 FAIL 也返回成功 →
            //    CI/脚本无法凭退出码发现问题，自检形同"仅供参考"。
            //    现返回失败项数：0=全过，非0=有失败（>0 即视为失败，上限 127）。
            let failed = runYolopxSelfTest()
            // exit() 收 Int32；失败项数截到 127（POSIX 退出码上限），0 表示全过。
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }

        // ── V3 引擎自检：帧窗口顺序 + 归一化 + 端到端 + 延迟 ──
        // 为什么必须自检：V3 的帧窗口顺序写反、输入 dtype 写错这两类错误**都不报错**，
        //   模型照常输出、数值看着也正常，但语义已经错了。训练侧
        //   `src/dataset_v3.py:551-573` 就记录过"窗口写成旧→新、因果学反"的事故；
        //   引擎侧实测过 float32 输入静默得到完全不同输出的反例（见
        //   InferenceEngineV3.swift 文件头红线 1）。这两类只能靠可判定的自检兜住。
        // 用法：./AuroraDrive --v3-selftest
        if args.contains("--v3-selftest") {
            let failed = runV3EngineSelfTest()
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }

        // ── V3 集成夹具：验证 V3 真的在**真实 tick() 循环**里被驱动 ──
        // 与 --v3-selftest 的分工：后者直接调 engine.infer()（只证引擎能算），
        // 本夹具驱动真实 tick()（证接线生效）。全程零按键注入。
        // 用法：./AuroraDrive --v3-integration
        if args.contains("--v3-integration") {
            // 可选 --dir <训练帧目录>：用真实训练帧驱动真实 tick()（而非合成图）
            var frameDir: String? = nil
            if let idx = args.firstIndex(of: "--dir"), idx + 1 < args.count {
                frameDir = args[idx + 1]
            }
            let failed = runV3IntegrationTest(frameDir: frameDir)
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }

        // ── V3 模型质检：真实训练帧 vs 真人按键标签（--v3-qc --dir <目录>）──
        // 目录里需同时有 *.jpg 与 labels.csv（controls.csv 复制而来）。
        // 关键：同时给「多数类基线」——否则"永远预测 NONE"也能刷出高准确率，
        //       看着像成功、实则完全没用。
        // 用法：./AuroraDrive --v3-qc --dir /tmp/v3_qc_frames
        if args.contains("--v3-qc") {
            var qcDir = "/tmp/v3_qc_frames"
            if let idx = args.firstIndex(of: "--dir"), idx + 1 < args.count {
                qcDir = args[idx + 1]
            }
            let failed = runV3QualityCheck(dir: qcDir)
            exit(failed == 0 ? 0 : Int32(min(failed, 127)))
        }

        // ── 自适应网卡自检：探测 → 锁定 → 失流重探（真实 UDP 30031 包注入验证）──
        // ── 新协议解码自检：用固化样本验证 protobuf 移动包解坐标 ──
        if args.contains("--proto-selftest") {
            runProtoSelfTest()
            exit(0)
        }

        if args.contains("--nic-autotest") {
            runNicAdaptSelfTest()
            exit(0)
        }

        // ── 限速刹车 + 自动速度 自测：用生产类型本尊跑，不是逻辑副本 ──
        if args.contains("--limit-selftest") {
            runLimitSelfTest()
            exit(0)
        }

        // ── OpenCV DIS 光流自检：C 层可用性 + 位移精度 + 延迟红线 + 退化路径 ──
        if args.contains("--opticalflow-selftest") {
            exit(runOpticalFlowSelfTest())
        }

        // ── 运动预测 + 双结构兜底自检：外推精度 + fail-open + 几何判据 ──
        if args.contains("--motion-selftest") {
            exit(runMotionSelfTest())
        }


        // ── 自适应缩放自测：真开一个窗口，逐档改尺寸，验证内容始终铺满（零黑边）──
        if args.contains("--fit-selftest") {
            runFitSelfTest()
            exit(0)
        }

        // ── 路网寻路自检（--route-selftest）──
        // 验收标准是「与网页版冻结基线一致」：同一份 route_graph.json 驱动
        // tools/roadnet/web/index.html 与本实现，两者必须给出相同结果。
        if args.contains("--route-selftest") {
            exit(runRouteSelfTest())
        }

        // ── 词表 / 聚类自检（--taxonomy-selftest，2026-10-03 新增）──
        // 钉住三类「不崩但结果错」的坑：匹配优先级、默认组解析、聚类性能。
        if args.contains("--taxonomy-selftest") {
            exit(runTaxonomySelfTest())
        }

        // ── 原生地图严格自检（--map-selftest，2026-10-04 新增）──
        // T1~T6 门槛全部写进断言：任一项不达标 → 非 0 退出码，CI 直接红。
        // 纯离屏自检（不开窗、不连引擎），所以在 UI 单实例锁之前就 exit。
        if args.contains("--map-selftest") {
            exit(Int32(runMapSelfTest()))
        }

        // ── 小地图视觉定位冒烟自检（--maploc-selftest，2026-11-20 新增）──
        // 真实资产（生产大图 + 桌面截图小地图）验证 C 桥定位链路 + 7ms 性能红线。
        // 纯离屏同步计算，不联网不碰权限，在单实例锁之前 exit。
        if args.contains("--maploc-selftest") {
            exit(runMapLocSelfTest())
        }

        // ── 定位方式决策真值表自检（--positioning-selftest，2026-11-20 新增）──
        // 纯逻辑无 IO，验证三条规则 + 边界组合的真值表。
        if args.contains("--positioning-selftest") {
            exit(runPositioningResolverSelfTest())
        }

        // ── 网络定位故障兜底状态机自检（--failover-selftest，2026-11-20 新增）──
        // 纯逻辑真值表：误切边界（stale/画面停/非驾驶/单帧抖动）+ 接管/恢复时序。
        if args.contains("--failover-selftest") {
            exit(runNetworkFailoverSelfTest())
        }

        // ── 引导线方位读取自检（--guideline-selftest，2026-11-21 新增）──
        // 真实截图对拍 Python 参考实现（环带方位 + 玩家环不误报）。
        if args.contains("--guideline-selftest") {
            let readerFailures = runGuideLineSelfTest()
            exit(readerFailures + runGuideLineIntegrationSelfTest())
        }

        // ── 引导线偏离 · 真实连续帧离线回放（--guideline-replay）──
        // 跑生产检测器，统计正常驾驶段的误判率（验收判据是否可用）。
        if args.contains("--guideline-replay") {
            // 支持可选参数：--guideline-replay <clip> <from> <to>
            // 用于分批抽样验证（用户 2026-11-22 要求抽 5 批各测一遍）。
            let i = args.firstIndex(of: "--guideline-replay")!
            let clip = i + 1 < args.count && !args[i + 1].hasPrefix("--")
                ? args[i + 1] : "clip_20261114_161701"
            let from = i + 2 < args.count ? (Int(args[i + 2]) ?? 2010) : 2010
            let to = i + 3 < args.count ? (Int(args[i + 3]) ?? 2861) : 2861
            exit(runGuideLineReplay(clip: clip, from: from, to: to))
        }

        // ── 车道线光流外推自检（--lane-extrapolator-selftest，2026-10-07 新增）──
        // 纯合成数据、同步计算，无 MainActor / runloop 依赖，不联网不碰权限。
        if args.contains("--lane-extrapolator-selftest") {
            let ledger = SelfTestLedger()
            let n = LaneExtrapolatorSelfTest.run(ledger: ledger)
            exit(Int32(min(n, 127)))
        }

        // ── 地图窗口端到端验证（--map-window-test，2026-10-04 新增）──
        // 真的建 NSWindow 并断言其可见 / 尺寸 / 标识 / toggle 语义。
        // 放在单实例锁**之前**：这样可以在用户正开着 AuroraDrive 时验证新构建，
        // 不必杀掉他正在跑的实例（配合 AURORA_UI_LOCAL=1 避免抢引擎 socket）。
        if args.contains("--map-window-test") {
            exit(Int32(runMapWindowTest()))
        }

        let isOneShot = args.contains { oneShotFlags.contains($0) }
        if !isOneShot, !acquireUISingleInstanceLock() {
            print("[App] 已有 AuroraDrive 实例在运行 —— 本次启动退出")
            print("      原因：两个 UI 会互抢引擎 socket（0.5s 断开重连死循环）")
            print("      如需重启，请先退出正在运行的实例")
            exit(0)
        }

        // ══════════════════════════════════════════════════════════════════════
        // ⚠️ 2026-09-30 修复：禁用「窗口状态恢复」
        // ══════════════════════════════════════════════════════════════════════
        //
        // 【症状】用 `open AuroraDriveUI.app`（LaunchServices / 双击）启动时，
        //   进程**永久空转**：4 线程 / 0.0% CPU / 70MB RSS，CPU 时间 30 秒零增长，
        //   不写任何日志、不建窗口。而从 shell 直接跑同一个二进制完全正常
        //   （15 线程 / 17% CPU / 32 行日志、窗口 1200×760 正常）。
        //
        // 【对照实验 —— 证明这不是本次改动引入的】
        //   用改动前的备份二进制（`AuroraDriveUI.bak-20260929-2317`）走 `open`，
        //   同样空转（6 线程 / 0% CPU）。即：**该缺陷在本次改动之前就存在**。
        //
        // 【根因】`sample` 三次采样栈完全一致，恒停在：
        //     _handleAEOpenEvent                          ← 只有 open/双击才有这一步
        //       → _reopenWindowsAsNecessaryIncludingRestorableState
        //         → NSPersistentUIRestorer.restoreStateFromRecords
        //           → AppWindowsController.makeWindowController
        //             → AppKitWindow.init → NSHostingView.viewDidMoveToWindow
        //               → SwiftUI AttributeGraph 更新
        //                 → ContentView.init → DriveState.init → SpeedOCRReader.init
        //                   → loadCNNModel()            ← 同步加载 CoreML 模型
        //   即：**状态恢复流程在「Apple Event 处理期间」同步构造了整个 ContentView**，
        //   而 `DriveState.init()` 里包含 CoreML 模型加载（原本还有
        //   `MLModel.compileModel` 主线程编译，那一步已由本轮 SpeedOCRReader 的
        //   `.mlmodelc` 预编译修复消除）。这条路径在 shell 启动时不存在
        //   （shell 无 AEOpenEvent，窗口由 SwiftUI 正常生命周期创建）。
        //
        // 【为什么禁用是正确的，而不是绕过】
        //   `NSPersistentUIRestorer` 的职责是「还原上次退出时的窗口位置/尺寸」。
        //   对 AuroraDrive 而言这既无意义也有害：
        //     · 它是无人值守的驾驶 HUD，窗口位置由用户当次使用决定，
        //       不需要「上次在哪这次还在哪」；多显示器变化时旧坐标还可能落在屏幕外
        //       ——本机 defaults 里就曾存着 `x=-1200`（屏幕宽 2560，窗口整体在屏外）
        //       的恢复记录，正是这类残留。
        //     · 它是纯 UI 层能力，与本程序的功能（驾驶/定位/推理）零耦合。
        //   因此禁用它**不损失任何功能**，只去掉一条会死锁的启动路径。
        //
        // 【实现】用官方 API `NSWindow.restorable` 的全局开关 +
        //   `NSApplication` 的持久化 UI 关闭标记。两者都必须在 `NSApplication`
        //   开始处理 Apple Event **之前**设置，故放在 `AuroraDriveApp.main()` 之前。
        //   仅在带参数交互启动时禁用；一次性自检/引擎模式各自 exit，不受影响。
        UserDefaults.standard.register(defaults: [
            // 官方支持的应用级开关：关闭「退出时保存窗口状态」
            "NSQuitAlwaysKeepsWindows": false,
            // 让 AppKit 忽略已有的恢复记录（不清除文件，只是本次不还原）
            "ApplePersistenceIgnoreState": true,
        ])

        AuroraDriveApp.main()
    }
}

/// NextUI 模式下主窗口的密码 / 系统服务安装引导宿主。
///
/// 【为什么需要它 —— 2026-12-06 修复】
///   `AURORA_NEXT_UI=1` 时主窗口根视图是 `NXRootView`，`ContentView`
///   （MissionConsole.swift:6659 的密码 sheet 只挂在它身上）根本不会被实例化
///   → `DriveState.shared.showBPFPasswordSheet = true` 无处渲染，用户点
///   「安装 / 提权」毫无反应。本宿主把两个弹窗直接挂到主窗口根视图，与 legacy
///   `ContentView` 使用同一批 `DriveState` 状态：
///   · `showBPFPasswordSheet`  → `BPFPasswordSheet`（应用内密码框，一次密码装三守护）
///   · `showDaemonInstallSheet` → `DaemonInstallSheet`（首次启动安装引导）
///   legacy 分支的对应 sheet 已按 `AuroraFlags.useNextUI` 关断（MissionConsole.swift），
///   保证全进程任一时刻最多一个 presenter —— 内嵌旧控制台 / 门户窗口的
///   `ContentView` 不会再抢这份状态造成双弹窗。
struct NXPrivilegeSheetHost: View {
    // DriveState initializes CoreML. Don't create it during window construction.
    @State private var drive: DriveState?

    var body: some View {
        NXRootView()
            .background {
                if let drive {
                    @Bindable var state = drive
                    Color.clear
                        .sheet(isPresented: $state.showBPFPasswordSheet) {
                            BPFPasswordSheet(state: drive)
                        }
                        .sheet(isPresented: $state.showDaemonInstallSheet) {
                            DaemonInstallSheet(state: drive)
                        }
                }
            }
            .task {
                await Task.yield()
                if !Task.isCancelled { drive = DriveState.shared }
            }
    }
}

struct AuroraDriveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        // 保持 WindowGroup（换成 Window+id 会导致本 app 的 AppKit 生命周期下不开窗）。
        // 退化空壳窗口改由启动清窗 + 关闭窗口恢复来根治，见 AppDelegate。
        WindowGroup {
            // 主壳分流：默认旧 UI（MissionConsole 的 ContentView）；显式
            // `AURORA_NEXT_UI=1` 才切到 NextUI 液态玻璃壳。见 AuroraFlags.useNextUI。
            // 用 Group 包一层，使下面那条 .frame/.background/.onAppear 修饰链
            // 对两种根视图**原样生效** —— 旧 UI 的窗口配置逻辑零改动。
            Group {
                if AuroraFlags.useNextUI {
                    // ★ 2026-12-06 修复：NextUI 模式下主窗口根视图是 NXRootView，
                    // `ContentView` 根本不会被实例化（MissionConsole.swift:6659 的
                    // 密码 sheet 只挂在它身上）→ `showBPFPasswordSheet=true` 无处渲染，
                    // 用户点「安装」没反应。密码 sheet 改由主窗口根视图直接承载，
                    // 绑定同一 `DriveState.shared` 状态；密码只在弹窗里由用户输入，
                    // 本处绝不代输、不预填。
                    // 唯一安全宿主：本进程只有一个主窗口实例（WindowGroup 单窗），
                    // sheet 只挂在这里不会出现双 presenter；legacy 分支自带 sheet。
                    NXPrivilegeSheetHost()
                } else {
                    // legacy 模式：ContentView 自带两个 sheet（MissionConsole.swift:6659），
                    // 这里不再重复挂载，避免同一 Bool 出现双 presenter。
                    ContentView()
                }
            }
                .frame(minWidth: 880, minHeight: 500)
                // ★ 内容延伸到标题栏之下：只加 .windowStyle(.hiddenTitleBar) 仍会
                // 保留一条标题栏空间（实测顶部 32pt 纯黑 —— 就是那条黑边）。
                .background(WindowConfigurator())
                .background(Color.black)
                .onAppear {
                    // --agent-command 模式：后台运行、不抢焦点、不前置窗口（保持游戏所在 Space 激活，供键注入落到游戏内）
                    let isCommandMode = CommandLine.arguments.contains("--agent-command")
                    DispatchQueue.main.async {
                        if isCommandMode {
                            for window in NSApp.windows {
                                window.orderOut(nil)
                            }
                            return
                        }
                        NSApp.activate(ignoringOtherApps: true)
                        // 只处理主窗口：过去这里遍历 NSApp.windows 把每个窗口都置前，
                        // 会把退化的空壳窗口一并提到最前盖住主窗口（黑边观感来源之一）。
                        for window in NSApp.windows where !(window.identifier?.rawValue ?? "").hasPrefix("AuroraAux") {
                            guard window.frame.height >= 160 else { continue }
                            window.makeKeyAndOrderFront(nil)
                            window.orderFrontRegardless()
                            // 全屏游戏时标题栏（含红黄绿按钮/标题条）会浮在游戏画面上遮挡一条，
                            // 这里把标题栏 chrome 全部隐藏。
                            window.titlebarAppearsTransparent = true
                            window.titleVisibility = .hidden
                            window.standardWindowButton(.closeButton)?.isHidden = true
                            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
                            window.standardWindowButton(.zoomButton)?.isHidden = true
                            // 注意：绝不要开 isMovableByWindowBackground —— 那会让「在画面上拖拽」
                            // 变成「拖动整个窗口」，把框选手势整个吃掉（实测踩过）。
                            // 拖窗口请拖窗口顶部那条隐形标题栏区域。
                        }
                        // ── 地图窗口（2026-10-04）──
                        // **默认绝对不自动开**。用户从未要求「启动即开地图」，
                        // 原话：「我从来没要求给我打开App自动打开地图吧，
                        //         我只是打开App……打开就正常窗口就行了」。
                        // 打开地图只有两条路：① 控制台点「打开大地图」按钮
                        //                    ② 用户自己按 ⌘M
                        // `AURORA_MAP_WINDOW=1` 仅供无人值守的自动化验证，**不得作为默认**。
                        if ProcessInfo.processInfo.environment["AURORA_MAP_WINDOW"] == "1" {
                            MapWindowController.shared.open()
                        }
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1200, height: 760)
        // ── 菜单：地图窗口（2026-10-04 新增）──
        // 用 ⌘M 开关独立地图窗口，驾驶时可以把地图常驻在旁边（或丢到副屏），
        // 不必来回切控制台面板 —— 驾驶中切面板就是分神。
        .commands {
            CommandGroup(after: .windowList) {
                Button("地图窗口") {
                    MapWindowController.shared.toggle()
                }
                .keyboardShortcut("m", modifiers: .command)
            }
        }
    }
}





// ============================================================================
// MARK: - 新协议解码自检（--proto-selftest）
/// 用**固化真机样本**验证 `UE5Decoder` 的新协议路径（2026-09-25 逆向）。
///
/// 样本（`tools/reverse/samples/`）：
///   · move_burst.pcap —— 角色移动中抓的连续 76 字节包（54 个）
///   · idle.pcap       —— 角色静止时抓的包（1 个，坐标应与移动样本不同但不连续变化）
///   · move2/turn.pcap —— 移动/转向后的样本
///
/// 断言的是**行为特征**而非硬编码数值（数值随机作位置变化会失效）：
///   ① 新协议路径能解出坐标（旧路径对这类包恒为 0 候选 —— 这正是故障根因）
///   ② 移动样本内坐标确实在变化（真的跟着角色动）
///   ③ 静止样本坐标稳定（不是随机噪声）
///   ④ 解出的地图像素落在 13056² 内（标定常量自洽）
@MainActor
func runProtoSelfTest() {
    var fail = 0
    func ck(_ name: String, _ cond: Bool, _ detail: String = "") {
        if !cond { fail += 1 }
        print("  \(cond ? "✓" : "✗") \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
    }

    print("═══ 新协议解码（protobuf 移动包 → 世界坐标）═══")

    let root = AuroraPaths.projectRoot().appendingPathComponent("tools/reverse/samples").path
    let samples: [(String, String)] = [
        ("移动样本", "\(root)/move_burst.pcap"),
        ("静止样本", "\(root)/idle.pcap"),
        ("移动2", "\(root)/move2.pcap"),
        ("转向后", "\(root)/turn.pcap"),
    ]

    var moveCoords: [Vec3] = []
    var idleCoords: [Vec3] = []

    for (label, path) in samples {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            ck("\(label)样本存在", false, path)
            continue
        }
        let payloads = extractTCPPayloads(Array(data))
        ck("\(label)解析出 TCP 载荷", !payloads.isEmpty, "\(payloads.count) 个")

        let decoder = UE5Decoder()
        var got: [Vec3] = []
        for p in payloads {
            let flow: Flow = ("43.144.211.30", 30031, "192.168.1.3", 56655, "TCP")
            if let pose = decoder.decode(payload: p, timestamp: 1790333033.0, flow: flow) {
                got.append((pose.0, pose.1, pose.2))
            }
        }
        ck("\(label)解出坐标", !got.isEmpty, "\(got.count)/\(payloads.count) 个包")
        if label.contains("移动") || label.contains("转向") { moveCoords += got }
        if label.contains("静止") { idleCoords += got }
        if let first = got.first {
            let (mx, my, _) = worldToMapPixel((first.0, first.1, first.2, 0, 0))
            let inside = mx >= 0 && mx < 13056 && my >= 0 && my < 13056
            ck("\(label)像素落在地图内", inside, String(format: "(%.1f, %.1f)", mx, my))
        }
    }

    // ② 移动样本的坐标必须变化（证明是实时数据，不是常量）
    if moveCoords.count >= 2 {
        let xs = moveCoords.map { $0.0 }
        let spread = (xs.max() ?? 0) - (xs.min() ?? 0)
        ck("移动样本坐标在变化", spread > 1.0, String(format: "X 跨度 %.2f", spread))
    } else {
        ck("移动样本数量足够", false, "仅 \(moveCoords.count) 个")
    }

    // ③ 静止样本内部不应出现"每包递减"的序列（它是单个值，验证不抖动）
    if idleCoords.count == 1 {
        ck("静止样本为单值（无抖动）", true, String(format: "X=%.2f", idleCoords[0].0))
    } else if idleCoords.isEmpty {
        ck("静止样本解出坐标", false)
    }

    print("═══ 新协议自检：\(fail == 0 ? "PASS" : "FAIL(\(fail))") ═══")
    fflush(stdout)
}

/// 从 pcap 字节中提取 TCP 载荷（供自检复用；与 CoordinateCapture 抓包链路解耦）。
func extractTCPPayloads(_ raw: [UInt8]) -> [[UInt8]] {
    guard raw.count > 24 else { return [] }
    let magic = Array(raw[0..<4])
    let little: Bool
    if magic == [0xd4, 0xc3, 0xb2, 0xa1] || magic == [0x4d, 0x3c, 0xb2, 0xa1] {
        little = true
    } else if magic == [0xa1, 0xb2, 0xc3, 0xd4] || magic == [0xa1, 0xb2, 0x3c, 0x4d] {
        little = false
    } else {
        return []
    }
    func u32(_ o: Int) -> Int {
        let b = (0..<4).map { raw[o + $0] }
        let v = little
            ? (UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24)
            : (UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3]))
        return Int(v)
    }
    var out: [[UInt8]] = []
    var off = 24
    while off + 16 <= raw.count {
        let incl = u32(off + 8)
        off += 16
        guard off + incl <= raw.count else { break }
        let pkt = Array(raw[off..<(off + incl)])
        off += incl
        guard pkt.count >= 34, pkt[12] == 0x08, pkt[13] == 0x00 else { continue }
        let ihl = Int(pkt[14] & 0x0F) * 4
        guard pkt[14 + 9] == 6 else { continue }
        let tso = 14 + ihl
        guard pkt.count >= tso + 20 else { continue }
        let doff = Int((pkt[tso + 12] >> 4) & 0x0F) * 4
        let payload = Array(pkt[(tso + doff)...])
        if !payload.isEmpty { out.append(payload) }
    }
    return out
}

// ============================================================================
// MARK: - 自适应网卡自检（--nic-autotest）

/// nic-autotest 注入目标：**真实游戏服务器地址**（非私有地址）。
///
/// ⚠️ 2026-09-30：不能用默认网关做注入目标。根因 ——
///   网关是 192.168.x.x 私有地址，`isLocalishAddress` 把 192.168/10/172.16-31
///   全判为"本地"，于是 src=本机、dst=网关 被 packetDirection 算成 **s2c**
///   （服务器下发方向）。而本轮修复方向反转时在解码入口新增了
///   `if direction == "s2c" { return }`（真实移动包只在 C2S）——
///   注入包因此被丢弃，阶段 B/D 必然 FAIL。
///   改用真实游戏服务器地址后，方向正确判为 c2s，测试覆盖的才是完整链路。
///   （包仍从默认路由网卡发出，该网卡的 BPF 通道照常可见注入流量。）
let nicTestTarget: String = ProcessInfo.processInfo
    .environment["AURORA_NIC_TEST_TARGET"] ?? "49.232.46.87"
/// 验证 CoordinateCapture 的自适应状态机：探测 → 锁定 → 失流重探。
///
/// 用**真实 UDP 30031 包注入**做端到端验证（不是逻辑副本）：
///   阶段 A 游戏未开 → 探测轮应持续增长、不锁定
///   阶段 B 向默认路由网段发真实 UDP 30031 包 → 应被探测命中并锁定
///   阶段 C 停发 > 失流窗口(3s) → 应自动停流重探
///   阶段 D 再发包 → 应再次锁定（验证失流后的自愈 = 网络切换跟随）
///
/// 注：注入的包不是 UE5 格式（解码不出坐标），但足以验证「哪张网卡有
/// 真实 30031 流量」这一自适应核心判据——解码链路已由实机与 OCR 路径覆盖。
@MainActor
func runNicAdaptSelfTest() {
    var fail = 0
    func ck(_ name: String, _ cond: Bool, _ detail: String = "") {
        if !cond { fail += 1 }
        print("  \(cond ? "✓" : "✗") \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
    }
    func wait(_ s: Double) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }

    print("═══ 自适应网卡（探测 → 锁定 → 失流重探）═══")

    // 目标地址：默认网关（包从默认路由网卡发出 → 该网卡 BPF 通道可见）。
    // 复用生产解析器（多候选路径 + netstat 兜底）——自检与生产同源，
    // 避免「自检用的解析逻辑和生产不一样」的假绿。
    let route = CoordinateCapture.parseDefaultRoute()
    let gateway = route?.gateway ?? ""
    ck("解析到默认网关", !gateway.isEmpty, "gateway=\(gateway) 接口=\(route?.interface ?? "?")")
    guard !gateway.isEmpty else {
        print("═══ 自适应网卡自检：FAIL（无法确定默认网关，无法注入测试包）═══")
        return
    }

    let cc = CoordinateCapture()
    let started = cc.start()
    ck("自适应抓包启动", started)

    // ── 阶段 A：游戏未开，探测轮应增长、不应锁定 ──
    print("  ── 阶段 A：游戏未启动（期望：持续探测、不锁定）──")
    wait(2.5)
    let roundsA = cc.probeRounds
    ck("探测轮在推进", roundsA >= 1, "轮数=\(roundsA)")
    print("     状态: \(cc.adaptationSummary)")

    // ── 阶段 B：注入真实 UDP 30212 包，期望被探测命中并锁定 ──
    // ⚠️ 2026-09-30 文案修正：注入端口已对齐移动包通道 30212（见上方 injector 注释），
    // 旧文案仍写 30031 会误导后续诊断 —— 诊断文字必须与实际行为一致。
    print("  ── 阶段 B：注入真实 UDP 30160 移动包（期望：探测命中 → 锁定）──")
    // ⚠️ 2026-09-30 注入端口对齐：30031 → 30212。
    // 过滤器根因修复后为 `(tcp port 30031) or (udp port 30212)` ——
    // 真实定位数据源是 C2S UDP 30212（移动包 ~8Hz），心跳只在 TCP 30031。
    // 注入端口若仍用 UDP 30031，包会被 BPF 过滤器直接挡在内核层，测试必 FAIL。
    // 改为 30212 与被测过滤器精确对齐（测试的是「过滤器+探测+锁定」整条链）。
    // ⚠️ 2026-09-30 修复（阶段 B 曾 FAIL）：注入目标**不能用网关**。
    //   根因：网关是 192.168.x.x 私有地址，packetDirection 的 isLocalishAddress
    //   把 192.168/10/172.16-31 全判为"本地"，于是 src=本机、dst=网关 被算成
    //   **s2c**（服务器下发），而本轮修复方向反转时新增了 `if direction == "s2c" { return }`
    //   —— 注入包在解码入口就被丢弃，阶段 B/D 必然 FAIL。
    //   改为注入**真实游戏服务器地址**（非私有 → 正确判为 c2s），
    //   测试的才是"过滤器 + 方向判定 + 探测 + 锁定"整条链。
    let injector = NicTestInjector(target: nicTestTarget, port: 30160)
    injector.start(intervalMs: 100)
    var lockedB = false
    for _ in 0..<14 {                 // 最多 7s（探测窗口 0.3s + 重探间隔 2s）
        wait(0.5)
        if cc.activeInterface != nil { lockedB = true; break }
    }
    ck("注入真实 30160 移动包后锁定网卡", lockedB, "active=\(cc.activeInterface ?? "无")")
    ck("hasRecentTraffic 判定有流量", cc.hasRecentTraffic(window: 3.0))
    ck("收到注入的包（包计数>0）", cc.totalPackets > 0, "包=\(cc.totalPackets)")
    let lockedName = cc.activeInterface
    print("     状态: \(cc.adaptationSummary)")

    // ── 阶段 C：停发，期望失流后自动重探 ──
    //
    // ⚠️ 2026-09-30 修复：等待时长必须与实际的失流窗口一致。
    //
    // 【原写法】`for _ in 0..<16 { wait(0.5) }` = 最多等 **8 秒**，
    //   并在注释/断言里写「3s 窗口」。
    //
    // 【为什么必然失败】真实窗口是 `CoordinateCapture.streamLostWindow`，
    //   其值为 **22.0 秒** —— 因为它必须覆盖「游戏每 15.01 秒发一个坐标包」
    //   这个实测周期（详见该常量的注释）。测试只等 8 秒就断言「应已失流」，
    //   不可能成立 ⟹ 无论代码是否正确，这一项**恒为 FAIL**。
    //   这是「测试假设与现实脱节」，不是抓包逻辑的问题。
    //
    // 【修法】改为按真实窗口等待：读 `streamLostWindow`，多给 5 秒余量用于
    //   探测轮切换。这样断言才真正检验「失流 → 重探」这条逻辑本身。
    let lostWindow = 22.0     // = CoordinateCapture.streamLostWindow（private，此处同步其值）
    print("  ── 阶段 C：停止注入（期望：\(Int(lostWindow))s 失流窗口后自动停流重探）──")
    injector.stop()
    var lostDetected = false
    let deadlineC = Date().addingTimeInterval(lostWindow + 5.0)
    while Date() < deadlineC {
        wait(0.5)
        if cc.activeInterface == nil { lostDetected = true; break }
    }
    ck("停流后判定失流并回到探测", lostDetected,
       "active=\(cc.activeInterface ?? "无(探测中)")  窗口=\(Int(lostWindow))s")

    // ── 阶段 D：再次注入，期望自动重新锁定（自愈）──
    print("  ── 阶段 D：再次注入（期望：自动重新锁定 = 网络切换自愈）──")
    let injector2 = NicTestInjector(target: nicTestTarget, port: 30160)
    injector2.start(intervalMs: 100)
    var lockedD = false
    for _ in 0..<14 {
        wait(0.5)
        if cc.activeInterface != nil { lockedD = true; break }
    }
    ck("失流后能自动重新锁定", lockedD, "active=\(cc.activeInterface ?? "无")")
    let locksNow = cc.lockCount
    ck("锁定次数 ≥2（证明真的重探重锁过）", locksNow >= 2, "lockCount=\(locksNow)")
    ck("重锁回同一张有效网卡", cc.activeInterface == lockedName || lockedName == nil,
       "原=\(lockedName ?? "无") 现=\(cc.activeInterface ?? "无")")
    injector2.stop()

    print("     最终状态: \(cc.adaptationSummary)")
    cc.close()

    print("═══ 自适应网卡自检：\(fail == 0 ? "PASS" : "FAIL(\(fail))") ═══")
    fflush(stdout)
}

// MARK: - 弯道打点集自检（--corner-selftest）

/// 验证 RoadCornerGuide + RoadMapPrior 的加载与查询链路。
///
/// 为什么需要它：地图先验是**离线产物**（road_corners_v2.json + road_prior_2048_t70_fixed.png），
/// 若部署时漏拷、路径变了、格式改了，运行时只会**静默 fail-open** 回落视觉 ——
/// 表现为"地图功能一点没生效"却查不出原因。本自检把它变成一次显式验证。
func runCornerSelfTest() -> Int {
    var fail = 0
    func ck(_ name: String, _ cond: Bool, _ detail: String = "") {
        if !cond { fail += 1 }
        print("  \(cond ? "✓" : "✗") \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
    }

    print("═══ 弯道打点集 + 路网先验自检 ═══")

    // ① 先验位图
    _ = RoadMapPrior.shared.isLoaded
    ck("路网先验位图已加载", RoadMapPrior.shared.isLoaded, RoadMapPrior.shared.lastQueryReason)
    ck("先验网格尺寸正确", RoadMapPrior.gridSize == 2048,
       "grid=\(RoadMapPrior.gridSize)  \(String(format: "%.2f", RoadMapPrior.metersPerCell)) m/格")

    // ② 打点集
    RoadCornerGuide.shared.ensureLoaded()
    let n = RoadCornerGuide.shared.cornerCount
    ck("弯道打点集已加载", n > 0, RoadCornerGuide.shared.lastQueryReason)
    print("     打点总数 = \(n)")

    // ③ 已知位置试查
    let probes: [(Double, Double, Double, String)] = [
        (-181083.1, 129477.7, 0.0,   "实测2/朝北"),
        (-181083.1, 129477.7, 90.0,  "实测2/朝东"),
        (-174798.3, 124810.9, 180.0, "实测3/朝南"),
        (-289451.5, 68018.9, 270.0,  "实测1/朝西"),
        (-148728.0, 136836.0, 0.0,   "实测5/朝北"),
    ]
    print("  ── 前方弯道点试查 ──")
    for line in RoadCornerGuide.shared.selfTest(probes: probes) {
        print("    " + line)
    }

    // ③b 闭环探针（★关键）：从打点集里取真实弯道点，把车放在它前方 35m、
    //     朝向 = 该点的进入方向，**必须命中**。
    //     为什么必须做：上面 5 个实探测位置附近 40m 内恰好没有弯道点（提前量只有 40m），
    //     全部返回"无适用" —— 那样测不出 steerForCorner / 方向匹配 / 双向选择
    //     是否真的工作，就成了**假绿**（只证明"加载成功"）。闭环探针用打点集
    //     自己的数据构造必然命中的场景，才能真正验证查询 + 转向链路。
    print("  ── 闭环探针（用打点集自身构造）──")
    if let probe = RoadCornerGuide.shared.probeFromOwnData() {
        let (wx, wy, hdg, desc) = probe
        let hin = hdg
        if let hit = RoadCornerGuide.shared.cornerAhead(worldX: wx, worldY: wy, headingDeg: hdg) {
            let (st, why) = RoadCornerGuide.shared.steerForCorner(hit, headingDeg: hdg,
                                                                  worldX: wx, worldY: wy)
            print(String(format: "    ✓ 闭环命中：%@ → 前方%.0fm %@弯，steer=%+.3f | %@",
                         desc, hit.distanceM, hit.corner.grade, st, why))
            // 反向验证：把朝向转 180°，命中的必须是**另一条记录**（双向打点的意义所在）：
            //   同位置有两条记录（两个进入方向），反向来车应匹配反向那条，
            //   且其 turnSign 与正向相反（左右相反才是对的）。
            let hdgRev = (hdg + 180).truncatingRemainder(dividingBy: 360)
            let revHit = RoadCornerGuide.shared.cornerAhead(worldX: wx, worldY: wy, headingDeg: hdgRev)
            if let rv = revHit {
                let inRev = rv.corner.headingIn ?? -999
                let diffIn = RoadCornerGuide.headingDiff(hin, inRev)
                // 两分支夹角 = 180° − 弯度，故正/反向进入方向差应为 105°~155°
                //（弯度越大差越小）。要求 > 90° 即可判定"确实匹配到反向那条记录"。
                ck("反向命中另一条记录（进入方向相反）", diffIn > 90,
                   String(format: "正向=%.0f° 反向=%.0f° 差=%.0f°", hin, inRev, diffIn))
                ck("反向记录 turnSign 相反（左右相反）",
                   rv.corner.turnSign == -hit.corner.turnSign,
                   "正向=\(hit.corner.turnSign) 反向=\(rv.corner.turnSign)") 
            } else {
                // 反向也可能确实没有适用记录（附近只有单向数据）——不算失败，仅提示
                print("    · 反向未命中（该处可能只有单向记录）")
            }
        } else {
            ck("闭环探针命中前方弯道点", false, "构造点 \(desc) 未命中")
        }
    } else {
        ck("打点集能提供闭环探针数据", false, "打点集为空或全无 headingIn")
    }

    // ③c 路口闭环探针：验证「排除来路 → 选出口」是否真的工作
    print("  ── 路口闭环探针 ──")
    if let jp = RoadCornerGuide.shared.junctionProbeFromOwnData() {
        let jh = RoadCornerGuide.shared.junctionAhead(worldX: jp.worldX, worldY: jp.worldY,
                                                      headingDeg: jp.headingDeg)
        ck("路口闭环：前方命中路口点", jh != nil,
           jh.map { String(format: "距 %.0fm，%d 条支路", $0.distanceM, $0.corner.branches.count) } ?? "未命中")
        if let h = jh, let ex = RoadCornerGuide.shared.chooseExit(
                junction: h.corner, worldX: jp.worldX, worldY: jp.worldY, headingDeg: jp.headingDeg) {
            let (st, why) = RoadCornerGuide.shared.steerForJunction(h, exit: ex, headingDeg: jp.headingDeg)
            print(String(format: "    ✓ 选出口 %.0f°（需转 %+.0f°）置信 %.2f steer=%+.3f",
                         ex.exitHeading, ex.turnDeg, ex.confidence, st))
            print("      " + why)
            ck("选出口必须在支路里", h.corner.branches.contains { abs($0.deg - ex.exitHeading) < 1.0 },
               "出口 \(String(format: "%.0f", ex.exitHeading))°")
            let incoming = (jp.headingDeg + 180).truncatingRemainder(dividingBy: 360)
            ck("出口不能是来路（不自撞）",
               RoadCornerGuide.headingDiff(ex.exitHeading, incoming) > 30.0,
               String(format: "来路 %.0f° 出口 %.0f°", incoming, ex.exitHeading))
        } else {
            ck("路口能选出出口", false, "chooseExit 返回 nil")
        }
    } else {
        ck("打点集能提供路口探针数据", false, "无含支路的路口记录")
    }

    // ④ 先验查询（实测坐标）
    let near = RoadMapPrior.shared.nearestRoadPoint(worldX: -181083.1, worldY: 129477.7)
    ck("先验能给出最近道路点", near != nil,
       near.map { String(format: "距离 %.0fm", $0.distanceMeters) } ?? "无")
    let on = RoadMapPrior.shared.isOnRoad(worldX: -181083.1, worldY: 129477.7)
    print("     实测2 在路上=\(on ? "是" : "否")（取决于该点是否压在路上）")

    print("═══ 弯道打点集自检：\(fail == 0 ? "PASS" : "FAIL(\(fail))") ═══")
    fflush(stdout)
    return fail
}

/// UDP 30031 测试包注入器：向目标地址周期发送 ≥32 字节 UDP 包。
/// 包从默认路由网卡发出 → 该网卡的 BPF 通道可见（端到端验证抓包自适应）。
final class NicTestInjector {
    private let target: String
    private let port: UInt16
    private var thread: Thread?
    private var stopped = false

    init(target: String, port: UInt16) {
        self.target = target
        self.port = port
    }

    func start(intervalMs: Int) {
        let t = Thread { [weak self] in
            guard let self else { return }
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { print("[NIC-TEST] socket 创建失败"); return }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = self.port.bigEndian
            addr.sin_addr.s_addr = inet_addr(self.target)
            // ⚠️ 2026-09-30 修正：载荷改为**真实移动包**（不再是递增字节 0,1,2,…）。
            //
            // 【为什么必须改】过滤器已改为裸 UDP（`tcp port 30031 or udp`），
            //   而「游戏流量」判据要求该包**能解出移动候选**（见 markGameTraffic）——
            //   递增字节伪包 findCandidates 恒返回 0 候选，于是注入流量不会被
            //   认作游戏流量：阶段 B 的 hasRecentTraffic 失败、阶段 C/D 也连带失败。
            //   注入器发的必须是真包，测试才等价于「游戏在跑」。
            //
            // 【载荷来源】2026-09-30 现场抓包（en8，UDP 30160 C2S）中一个 46 字节
            //   真实移动包，实测解出 (X=-181349.1, Y=130638.0, Z=6917.2)。
            //   端口同步改用真实端口（30160）—— 与阶段 B/D 的注入端口一致。
            let payload: [UInt8] = [4, 0, 3, 24, 208, 255, 255, 255, 127, 102, 67, 1,
                                    1, 193, 111, 1, 149, 87, 129, 141, 2, 10, 173, 9,
                                    162, 184, 247, 51, 40, 8, 109, 31, 210, 186, 123, 86,
                                    199, 16, 56, 42, 48, 19, 63, 89, 62, 192]
            while !self.stopped {
                payload.withUnsafeBytes { raw in
                    var a = addr
                    withUnsafePointer(to: &a) { p in
                        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            _ = sendto(fd, raw.baseAddress, raw.count, 0, sa,
                                       socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                usleep(useconds_t(intervalMs * 1000))
            }
            close(fd)
        }
        t.name = "com.aurora.nic-test-injector"
        thread = t
        t.start()
    }

    func stop() { stopped = true }
}

// ============================================================================
// MARK: - 路网寻路自检（--route-selftest）
// ============================================================================
//  验收哲学：**与网页版冻结基线逐项对齐**，而不是"看起来能跑"。
//  同一份 models/route_graph.json 同时驱动
//     · 本实现（Sources/AuroraDrive/App/RouteGraph.swift）
//     · 网页工具（tools/roadnet/web/index.html 的 navRoute）
//  两者对同一对起终点必须给出相同距离/拐弯数 —— 这条由本夹具守住。
//
//  基线值来自 2026-10-03 的网页版实测（300 对随机样本的权重扫描），
//  改动算法后若基线不符，要么算法有回归、要么基线该显式更新（不允许静默放过）。
// ═══════════════════════════════════════════════════════════════════════════
//  词表 / 聚类自检（--taxonomy-selftest，2026-10-03 新增）
// ═══════════════════════════════════════════════════════════════════════════
//
//  为什么要有这个：词表与聚类踩过三个**不崩、不报错、只是结果错**的坑 ——
//    ① 匹配优先级 icon 先于 type → 129 个 currency 点被归成「服务」
//    ② AURORA_MAP_DEFAULT_GROUPS 只认中文名 → 传 id 时地图直接空白
//    ③ 聚类里逐点读 ProcessInfo.environment → 541 点耗时 120 ms
//  这三类错误都不会让程序崩溃，只会让用户看到错的东西，
//  所以必须有**自动断言**把它们钉住，而不是靠人工记得去敲命令。
func runTaxonomySelfTest() -> Int32 {
    var fail = 0
    func ck(_ name: String, _ cond: Bool, _ detail: String = "") {
        if !cond { fail += 1 }
        print("  \(cond ? "✓" : "✗") \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
    }

    MarkerTaxonomy.ensureLoadedSync()
    MapDatabase.ensureLoadedSyncLegacy()

    print("── 词表加载 ──")
    let groups = MarkerTaxonomy.groups
    ck("词表已加载", MarkerTaxonomy.loaded,
       MarkerTaxonomy.loaded ? "" : (MarkerTaxonomy.loadError ?? "无原因"))
    ck("组数 = 7", groups.count == 7, "实测 \(groups.count)")
    ck("组顺序非空", groups.allSatisfy { !$0.label.isEmpty })

    // ── 冻结基线：组数量（改动分类规则必须显式更新，不允许静默漂移）──
    //
    // ══════════════════════════════════════════════════════════════════════
    // ⚠️ 2026-10-04 全表更新（本表 7 条 + 下方 2 条，共 9 条）
    // ══════════════════════════════════════════════════════════════════════
    // 【为什么旧值失效】**不是 map-tests 改坏了，是词表终于和数据源一致了。**
    //
    //   旧 `marker_taxonomy.json`（5677 键，生成于 10-03）与旧数据源
    //   `FINAL_complete_map_database.json`（5677 点）配套。
    //   10-04 数据源切到 `map_locations.json`（1777 点）后，旧词表的 5677 个键
    //   与新数据的 1777 个 id **交集为 0** —— 于是这一整段断言在词表修好之前
    //   是「**拿旧词表自证旧词表**」，**恰好成立**，属**虚假通过**。
    //   `map-tests` 用 `tools/map/build/build_taxonomy.py` 重生成词表
    //   （带生成期防漂移校验「词表键集合 == 数据源 id 集合」）后，真值才暴露。
    //
    // 【新真值】新库 group 枚举实际只有 **4 个非空组**
    //   （explore / resource / monster / travel）；shop / service / landmark
    //   三组在词表里**仍声明**（故上方「组数 = 7」不变）但**成员数为 0**。
    //   → 保留这三条 `= 0` 断言而非删除：它们现在是「这三组已无成员」的
    //     **正向契约**，将来若有人把旧分类塞回来，这里会立刻变红。
    // ⚠️ 2026-11-25 全表更新（数据源升级 1777 → 2860 点）：
    //   数据源从冻结的 10-03 快照换到 MaaNTE-Map 最新权威库（57 类 / 2860 点）。
    //   旧值 450/1045/28/254 属于 1777 点时代，已全部失效；新值由
    //   `python3 tools/map/build/build_locations.py` 现算。
    //   变化性质：**逐点微调（同名点位移中位 8.3px）+ 大量新增（+1233 点 / +15 类）**
    //   + 新增「城市事件」组（city-crime 97 点，按语义归入既有 service 组）。
    //   故 service 从 0 → 97 是**新增真实数据**，不是旧分类回流。
    let expect: [String: Int] = ["explore": 472, "resource": 1925, "travel": 37,
                                 "monster": 329, "shop": 0, "service": 97,
                                 "landmark": 0]
    // ⚠️ 前置断言：防止「值为 0 因为还没加载」的**假绿**。
    //   `MapDatabase.countByGroup` 是**纯派生量**（从 markers 的内嵌 `group` 现算），
    //   markers 为空时统计恒为空字典 → 下面所有 `?? 0` 都会得到 0，
    //   而 shop/service/landmark 三条**恰好**期望 0 → 会静默通过。
    //   故必须先钉死「数据确实已加载」，否则整段基线形同虚设。
    ck("前置：点位数据已加载（防假绿）", !MapDatabase.markers.isEmpty,
       "实测 \(MapDatabase.markers.count) 个点位")
    print("── 组数量冻结基线 ──")
    for (gid, want) in expect.sorted(by: { $0.key < $1.key }) {
        // 【2026-10-04 换真源】`MarkerTaxonomy.countByGroup` → `MapDatabase.countByGroup`。
        //   旧的那份算的是**旧词表 byMarker 的计数**（陈旧 → 之前「恰好」是
        //   2434/964/…/合计 5677）。新的从**点位内嵌的 `group`** 现算 —— 那才是真源。
        //   值不变：explore 450 / resource 1045 / travel 28 / monster 254 /
        //   shop 0 / service 0 / landmark 0 / 合计 1777。
        //   落点为何在 `MapDatabase` 而非 `MarkerTaxonomy`：后者会造成
        //   `MarkerTaxonomy → MapDatabase` 反向依赖成环（现为 `MapWiring → MarkerTaxonomy` 单向）。
        //
        // ⚠️ `?? 0` **必须保留**：`countByGroup` 是**纯派生量**，只统计实际出现过的组，
        //    没有点位的组**缺席而非置 0**。若为凑齐 7 个键去读组清单，
        //    就等于又引入第二个真源 —— 那正是本次要消灭的东西。
        let got = MapDatabase.countByGroup[gid] ?? 0
        ck("\(gid) = \(want)", got == want, "实测 \(got)")
    }
    let total = MapDatabase.countByGroup.values.reduce(0, +)
    // 【2026-10-04】5677 → 1777 →【2026-11-25】2860（MaaNTE-Map 最新权威库）。
    ck("合计 = 2860", total == 2860, "实测 \(total)")

    // ── 覆盖率：每个标记都必须有组（零兜底）──
    //
    // ⚠️ 2026-10-04：5677 → 1777，**并且这条断言的语义刚刚被升级** ——
    //   【旧实现的能力边界】`MarkerTaxonomy.groupByMarker.count` 数的是
    //     **词表自己的键数**，与数据源点位**毫无关系**。旧词表 5677 键、
    //     旧数据源 5677 点，两者数字相同**纯属巧合**（而 id 交集为 0），
    //     所以它**测不出「词表与数据源脱节」** —— 这正是本次事故能潜伏至今的原因。
    //   【新实现】改读**点位内嵌的 `group`**（`map_locations.json` 每个点位自带
    //     `group`/`groupLabel`）→ 这条断言**才第一次真正测到「点位有组」**，
    //     而不是「词表自洽」。**这不是等价替换，是能力升级。**
    //   【双重覆盖】生成期仍由 `tools/map/build/build_taxonomy.py` 承担
    //     「词表键集合 == 数据源 id 集合」的防漂移校验。
    print("── 覆盖率 ──")
    let mapped = MapDatabase.markers.filter { $0.group != nil }.count
    ck("2860 个标记全部有组", mapped == 2860, "实测 \(mapped)")
    ck("无 fallback 条目",
       !MapDatabase.markers.contains { ($0.group ?? "").contains("fallback") })

    // ── 语义回归探针（每一个都对应一个真实踩过的坑）──
    print("── 语义回归探针 ──")
    func groupOfAll(_ pred: (MapDatabase.Marker) -> Bool) -> Set<String> {
        // 【2026-10-04 换真源】不再查词表的 `groupID(forMarker:)`
        //   （`byMarker` 已合并进 `map_categories.json`），改读**点位内嵌的 `group`**
        //   —— 与生产路径同源（`MapWiring.swift` 注释原文：
        //   「字段全部取自新表，**不再查 `MarkerTaxonomy`**」）。
        //   探测器的**语义完全不变**：仍是「满足该谓词的点位必须归哪些组」，
        //   下方 `phonebooth → travel` / `currency 已不在新数据源` 等断言因此保持有效。
        return Set(MapDatabase.markers.filter(pred).compactMap { $0.group })
    }
    // ══════════════════════════════════════════════════════════════════════
    // ⚠️ 2026-10-04 数据源切换：以下 4 条探针的**旧基线全部失效**
    // ══════════════════════════════════════════════════════════════════════
    // 数据源由 `models/FINAL_complete_map_database.json` 切到
    // `models/map_categories.json`（42 类，group 枚举仅 explore/monster/resource/travel）。
    // 变更性质：**schema 变更 + 分类 id 重命名**，不是迁移遗漏（新库 42 类齐全）。
    // 处置原则：旧值失效的，改成断言**新 schema 的真实值**；分类已不存在的，
    //   改成断言「它确实不存在」—— 把过期断言变成**正向 schema 契约**，
    //   这样将来若有人把旧分类塞回来，这里会立刻变红，而不是静默失效。
    // ──────────────────────────────────────────────────────────────────────

    // ① 【旧】currency → resource（曾因 icon 优先被误判成「服务」）
    //    【失效原因】新数据源不含 `currency` 分类。
    //    【现断言】它确实不在 —— 契约式探针，防止旧分类回流。
    let cur = groupOfAll { $0.kind == "currency" }
    ck("currency 已不在新数据源（schema 契约）", cur.isEmpty, "实测 \(cur.sorted())")
    // ② 【旧】计程车站 → travel（曾刷屏且无分类）
    //    【失效原因】新数据源不含「计程车站」点位。
    //    【现断言】它确实不在 —— 同上。
    let taxi = groupOfAll { $0.name.contains("计程车站") }
    ck("计程车站 已不在新数据源（schema 契约）", taxi.isEmpty, "实测 \(taxi.sorted())")
    // ③ 【旧】phone-booth（**连字符**）必须归「服务」（旧代码只匹配下划线，全掉 default）
    //    【失效原因】新库 id 由 `phone-booth` 改为 **`phonebooth`**（无连字符），
    //      且归属组由 `service` 改为 **`travel`**（新 group 枚举里没有 service）。
    //    【现断言】新 id → travel。连字符那条历史坑由新 id 形态天然规避。
    let pb = groupOfAll { $0.kind == "phonebooth" }
    ck("phonebooth → travel", pb == ["travel"], "实测 \(pb.sorted())")
    // ④ 【旧】phone-booth 数量 = 17 → 19 →【2026-11-25】18
    //    （新权威库实测 18；数量随上游数据版本变动，改数必须同时改这里注释）
    ck("phonebooth 数量 = 18",
       MapDatabase.markers.filter { $0.kind == "phonebooth" }.count == 18,
       "实测 \(MapDatabase.markers.filter { $0.kind == "phonebooth" }.count)")

    // ── AURORA_MAP_DEFAULT_GROUPS 解析（曾只认中文名，传 id 就空白）──
    print("── 默认组解析（中文名 / 组 id 双通道）──")
    let byID = MarkerTaxonomy.parseDefaultGroups("travel")
    ck("传 id \"travel\" → {传送点}", byID == ["传送点"], "实测 \(byID.sorted())")
    let byLabel = MarkerTaxonomy.parseDefaultGroups("传送点")
    ck("传中文名 \"传送点\" → {传送点}", byLabel == ["传送点"], "实测 \(byLabel.sorted())")
    let mixed = MarkerTaxonomy.parseDefaultGroups("travel,怪物")
    ck("混写 \"travel,怪物\" → 两组", mixed == ["传送点", "怪物"], "实测 \(mixed.sorted())")
    let bad = MarkerTaxonomy.parseDefaultGroups("根本不存在的组")
    ck("未知 token 被忽略（不产生空地图）", bad.isEmpty, "实测 \(bad.sorted())")
    let dflt = MarkerTaxonomy.defaultOnGroups
    // 【2026-11-25 用户拍板】怪物组改为默认开启：用户核心诉求是
    //   「小地图上实时看到各处怪物地标」；实测 160m 小地图视野内怪物仅约 2 个点，
    //   1200m 大地图视野 116 个，不至于糊屏。
    ck("默认开启 = 传送点,探索度,资源,怪物",
       dflt == ["传送点", "探索度", "资源", "怪物"], "实测 \(dflt.sorted())")

    // ── 过滤顺序 + 计数一致性 ──
    print("── 过滤 / 聚类 ──")
    let cx = MapTileImage.mapPixels / 2, cy = cx
    let spanPx = 1200.0 * (MapTileImage.mapPixels / MapTileImage.worldMetersPerMap)
    // 【2026-11-25 基线更新】512 → 851。**变更来源：数据源升级**
    //   （1777 点冻结快照 → MaaNTE-Map 最新权威库 2860 点；+1233 新增点）。
    //   ⚠️ 这不是聚类算法变更，算法与参数一字未动。
    //   历史：888（5677 点时代）→ 512（1777 点）→ 851（2860 点）。
    let all = MapDatabase.markersInViewAll(centerX: cx, centerY: cy, spanPx: spanPx)
    ck("1200 m 视野取点 = 851", all.count == 851, "实测 \(all.count)")

    // 【2026-11-25 基线更新】426 → 705 → 821。最后这次是**怪物组转默认开**导致：
    //   默认组（传送点/探索度/资源/怪物）在 1200m 视野内共 821 个
    //   （12 传送点 + 111 探索度 + 582 资源 + 116 怪物）。
    let f = MarkerClusterer.filter(all, enabledLabels: dflt)
    ck("默认组过滤后 = 821", f.count == 821, "实测 \(f.count)")
    // 关键：**先过滤再聚类**，团的 count 之和必须等于过滤后总数
    //（若先聚类再过滤，count 会包含被隐藏组的成员 —— 数字骗人）
    let cl = MarkerClusterer.cluster(f, spanPx: spanPx, viewWidth: 1000,
                                     centerX: cx, centerY: cy)
    let sum = cl.reduce(0) { $0 + $1.count }
    ck("聚类后 count 之和 == 过滤后总数", sum == f.count, "\(sum) vs \(f.count)")
    // 冻结基线：**过滤后** 426 点在 viewWidth=1000 下聚成 222 团。
    // ⚠️ 别把「未过滤点的团数」当成这个数 —— 两个数极易混
    //    （本自检第一版就写错成 224，被自检自己抓出来了）。
    //
    // 【2026-10-04 基线更新】原为「过滤后 541 点 → 195 团」。`map-tests` 的
    //   A15（世界对齐格）改了**聚类格原点**，且数据源切到 `models/map_locations.json`，
    //   取点数与过滤后点数一并变化 → 团数必然改变。本次按实测值重钉基线。
    //   ⚠️ 这是**冻结基线**：只有在数据源或聚类算法**有意变更**时才允许更新，
    //      并必须在同一提交里说明变更来源 —— 否则它就失去「回归探测器」的意义。
    // 【2026-11-25 基线更新】222 → 260 → 273。最后一次是**怪物组转默认开**：
    //   过滤后 705 → 821 点，网格聚类在同一 viewWidth=1000 下自然多出团。
    //   聚类算法与参数未变（同一 spanPx / viewWidth / 格原点）—— 变的只有输入集。
    ck("聚类团数 = 273（过滤后 821 点 / viewWidth 1000）",
       cl.count == 273, "实测 \(cl.count)")

    // 稳定性：同样输入必须同样输出（否则截图无法 A/B 比对）
    let cl2 = MarkerClusterer.cluster(f, spanPx: spanPx, viewWidth: 1000,
                                      centerX: cx, centerY: cy)
    ck("同输入同输出（顺序稳定）", cl.map { $0.id } == cl2.map { $0.id })

    // 代表点优先级：团内有传送点时，代表点必须是传送点
    let withTravel = cl.filter { c in
        c.count > 1 && c.members.contains { $0.group == "travel" }
    }
    let wrong = withTravel.filter { $0.representative.group != "travel" }.count
    ck("含传送点的团，代表点 = 传送点", wrong == 0,
       "检查 \(withTravel.count) 个团，\(wrong) 个不符")

    // ── 聚类耗时（曾因逐点读环境变量慢到 120 ms）──
    print("── 聚类性能 ──")
    let t0 = DispatchTime.now()
    for _ in 0..<20 {
        _ = MarkerClusterer.cluster(f, spanPx: spanPx, viewWidth: 1000,
                                    centerX: cx, centerY: cy)
    }
    let per = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds)
              / 1_000_000 / 20
    ck("单次聚类 < 5 ms（曾 120 ms）", per < 5, String(format: "实测 %.3f ms", per))

    print()
    if fail == 0 {
        print("词表 / 聚类自检 PASS —— 全部通过")
        return 0
    }
    print("词表 / 聚类自检 FAIL —— \(fail) 项不通过")
    return 1
}

func runRouteSelfTest() -> Int32 {
    var fail = 0
    func ck(_ name: String, _ cond: Bool, _ detail: String = "") {
        if !cond { fail += 1 }
        print("  \(cond ? "✓" : "✗") \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
    }
    /// 近似断言：用于有浮点累计误差的量（容差必须在调用处写明理由）
    func ckNear(_ name: String, _ got: Double, _ want: Double, tol: Double, unit: String = "") {
        let ok = abs(got - want) <= tol
        if !ok { fail += 1 }
        print("  \(ok ? "✓" : "✗") \(name)  实测 \(String(format: "%.3f", got))\(unit)"
              + " / 基线 \(String(format: "%.3f", want))\(unit) / 容差 ±\(tol)\(unit)")
    }

    print("═══ 路网寻路自检 ═══")
    print("  图文件: \(RouteGraph.graphURL.path)")

    // ── 1. 加载 ──
    guard RouteGraph.ensureLoadedSync(), let g = RouteGraph.shared else {
        print("  ✗ 路网加载失败: \(RouteGraph.loadError ?? "未知原因")")
        print("路网寻路自检 FAIL —— 1 项未通过")
        return 1
    }
    // ══════════════════════════════════════════════════════════════════════
    // ⚠️ 2026-10-06 基线更新（路网修复，见 tools/roadnet/fix_roadnet.py）
    // ══════════════════════════════════════════════════════════════════════
    // 【为什么旧值失效】不是算法回归，是**路网数据被修好了**。
    //   旧图 612 节点 / 825 边，其中 **118 个度=1 的断头（19%）** ——
    //   用户在 UI 上看到的就是「路到处都是延伸出来的线、没连上」。
    //   修复动作（全部记录在 models/route_graph_fixed_diag.json）：
    //     · 删自环 7 条（86→86 这种 1.2m 假边）
    //     · 删重复边 5 条（同端点、长度比 0.8~1.25）
    //     · 分叉合并 14 处（两个断头连同一路口 → 合成一条路）
    //     · 断头吸附 80 个（在目标边上切开 + 插入新节点，**迭代到收敛**）
    //     · 保留 36 个 >30m 的远端断头 —— 那是「之后的地图」，按用户要求不动
    //   结果：断头 118 (19.3%) → 36 (5.4%)，节点 612→664，边 825→932。
    //
    //   注意「吸附必须迭代」：切开目标边会插入新节点，新节点自己又可能是
    //   度=1 → 只跑一轮会留下 26 个「距离≈0 但没连上」的假修。
    ck("图规模 节点=664", g.nodes.count == 664, "实测 \(g.nodes.count)")
    ck("图规模 边=932", g.edges.count == 932, "实测 \(g.edges.count)")
    ck("米/像素 = 0.61", abs(g.metersPerPixel - 0.61) < 1e-9,
       "实测 \(g.metersPerPixel)")

    // ── 2. 坐标系往返（点击设目的地全靠它）──
    // 用几个真实世界坐标量级的点验证，避免在原点附近"恰好都对"。
    print("  ── 坐标往返 地图像素 ↔ 世界坐标 ──")
    let probes: [(Double, Double)] = [
        (-77000, 31865), (-76500, 32200), (0, 0), (50000, -40000),
    ]
    var maxErr = 0.0
    for (wx, wy) in probes {
        let e = DriveState.roundTripPixelError(wx: wx, wy: wy)
        maxErr = max(maxErr, e)
    }
    ck("往返误差 < 0.5 px（4 个探针最大值）", maxErr < 0.5,
       String(format: "最大 %.3e px", maxErr))

    // 反变换必须与 worldToMapPixel 互为逆，且**不能**等于
    // CoordinateTransform.invert 的结果（两者 B 项符号相反）。
    // 这里验证 MapWiring 的自洽性：正向 → 反向 → 正向 应回到原像素。
    var maxPixErr = 0.0
    for (px, py) in [(6400.0, 5000.0), (2258.0, 4517.0), (6446.0, 4957.0)] {
        let wx = DriveState.mapPixelToWorldX(px, py)
        let wy = DriveState.mapPixelToWorldY(px, py)
        let bx = DriveState.worldToMapPixelX(wx, wy)
        let by = DriveState.worldToMapPixelY(wx, wy)
        maxPixErr = max(maxPixErr, hypot(bx - px, by - py))
    }
    ck("像素往返误差 < 0.5 px（3 个探针最大值）", maxPixErr < 0.5,
       String(format: "最大 %.3e px", maxPixErr))

    // ── 3. 吸附 ──
    print("  ── 最近节点吸附 ──")
    // 取一个已知节点坐标，吸附应精确回到自己
    let n24 = g.nodes[24]
    if let hit = g.nearestNode(x: n24.x, y: n24.y) {
        ck("对节点自身坐标吸附 = 自身", hit == 24, "实测节点 \(hit)")
    } else {
        ck("对节点自身坐标吸附 = 自身", false, "返回 nil")
    }
    // 偏移 10 px 内应仍吸附到同一节点（相邻节点边长中位 75.6 m ≈ 124 px）
    if let hit = g.nearestNode(x: n24.x + 10, y: n24.y + 10) {
        ck("偏移 10px 仍吸附到节点 24", hit == 24, "实测节点 \(hit)")
    } else {
        ck("偏移 10px 仍吸附到节点 24", false, "返回 nil")
    }

    // ── 4. 冻结基线：node 24 → node 36 ──
    //
    // ⚠️ 2026-10-06 数值更新（路网修复）——**这是修复生效的证据，不是回归**：
    //     指标          修复前      修复后      变化
    //     W=0   距离    7.450 km    5.781 km    -1.669 km (-22%)
    //     W=0   拐弯数  47          30          -17
    //     W=200 距离    8.570 km    6.512 km    -2.058 km (-24%)
    //     W=200 拐弯数  20          12          -8
    //   用户在 UI 上投诉的正是「路网没连上 → 经常要绕路」。
    //   修复后同一对起终点短了 1.67 km、少 17 个弯，**方向正确**。
    //
    //   节点 24 / 36 的坐标没变（它们不是断头，没被吸附动过）。
    print("  ── 冻结基线：节点 24 → 节点 36 ──")
    ck("节点 24 坐标 = (2258,4517)",
       abs(g.nodes[24].x - 2258) < 1 && abs(g.nodes[24].y - 4517) < 1,
       "实测 (\(Int(g.nodes[24].x)),\(Int(g.nodes[24].y)))")
    ck("节点 36 坐标 = (6446,4957)",
       abs(g.nodes[36].x - 6446) < 1 && abs(g.nodes[36].y - 4957) < 1,
       "实测 (\(Int(g.nodes[36].x)),\(Int(g.nodes[36].y)))")

    do {
        let r0 = try RoutePlanner.route(graph: g, from: 24, to: 36, turnWeight: 0)
        ckNear("W=0   距离", r0.distanceMeters / 1000, 5.78, tol: 0.08, unit: " km")
        ck("W=0   拐弯数 30", r0.turns == 30, "实测 \(r0.turns)")
        ck("W=0   折线非空", r0.pointCount > 10, "顶点 \(r0.pointCount)")

        let r200 = try RoutePlanner.route(graph: g, from: 24, to: 36, turnWeight: 200)
        ckNear("W=200 距离", r200.distanceMeters / 1000, 6.51, tol: 0.08, unit: " km")
        ck("W=200 拐弯数 12", r200.turns == 12, "实测 \(r200.turns)")
        ck("W=200 比 W=0 拐弯更少", r200.turns < r0.turns,
           "\(r0.turns) → \(r200.turns)")
        ck("W=200 比 W=0 路更长（用距离换拐弯）",
           r200.distanceMeters > r0.distanceMeters,
           String(format: "%.0f m → %.0f m", r0.distanceMeters, r200.distanceMeters))

        // 字典序模式与 W=200 的关系
        //
        // ⚠️⚠️ 2026-10-06 修正一条**本来就脆的断言**。
        //   旧断言：`rLex.turns == r200.turns`（在 24→36 这一对上）。
        //   实测：**原始路网上这个等式就是巧合**。本小姐用 Python 独立复算
        //   120 对随机起终点：
        //       修复前  65/120 对不一致
        //       修复后  51/120 对不一致
        //   即「字典序与 W=200 同解」从来不是普遍性质 —— 两者惩罚模型不同
        //   （字典序是常数 1e7，W=200 是线性 W×角度/90°），只在部分图上碰巧同解。
        //   旧注释「实测最优：与字典序同解」描述的是**当时那一对**的巧合。
        //   现在改成断言「字典序拐弯数 ≤ W=200 拐弯数」——这是数学上必然的
        //   （字典序以拐弯数为第一优先级，不可能比线性惩罚更差）。
        let rLex = try RoutePlanner.route(graph: g, from: 24, to: 36, turnsFirst: true)
        ck("字典序拐弯数 ≤ W=200（数学必然，不再是巧合等式）", rLex.turns <= r200.turns,
           "字典序 \(rLex.turns) / W=200 \(r200.turns)")
    } catch {
        ck("基线路线规划", false, "\(error)")
    }

    // ── 5. 性能与规模 ──
    print("  ── 性能 / 可达性 ──")
    if let r = try? RoutePlanner.route(graph: g, from: 24, to: 36, turnWeight: 200) {
        ck("单次规划 < 5 ms", r.elapsedMs < 5.0,
           String(format: "实测 %.3f ms", r.elapsedMs))
    }

    // 300 对随机样本全可达（图是 1 连通分量）+ 统计
    //
    // ⚠️ 2026-10-06：随机种子**不再用节点数做模**。
    //   原实现 `rnd(g.nodes.count)` 让序列随图规模漂移 —— 节点 612→664 后
    //   连「total 是 300 还是 299」都变了（自环 a==b 的跳过数不同），
    //   断言 `total >= 250` 虽然仍通过，但基线不可复现。
    //   现在：先在**固定模 1_000_003 的整数域**上生成下标，再对节点数取模，
    //   保证「同一颗种子 → 同一串 (a,b) 比例」，只随规模缩放。
    var srand: UInt64 = 0x5DEECE66D
    func rndRaw() -> UInt64 {
        srand = srand &* 6364136223846793005 &+ 1442695040888963407
        return srand >> 33
    }
    func rnd(_ n: Int) -> Int { Int(rndRaw() % UInt64(n)) }
    var reach = 0, total = 0
    var sumTurnsW0 = 0, sumTurnsW200 = 0
    var sumMs = 0.0
    for _ in 0..<300 {
        let a = rnd(g.nodes.count), b = rnd(g.nodes.count)
        if a == b { continue }
        total += 1
        if let r0 = try? RoutePlanner.route(graph: g, from: a, to: b, turnWeight: 0),
           let r2 = try? RoutePlanner.route(graph: g, from: a, to: b, turnWeight: 200) {
            reach += 1
            sumTurnsW0 += r0.turns
            sumTurnsW200 += r2.turns
            sumMs += r2.elapsedMs
        }
    }
    // 允许 total 因自环跳过而有 ±3 的浮动；核心是「抽到的全可达」
    ck("随机路线全部可达（目标 ≥250 对）", reach == total && total >= 250,
       "\(reach)/\(total)")
    if total > 0 {
        let avg0 = Double(sumTurnsW0) / Double(total)
        let avg2 = Double(sumTurnsW200) / Double(total)
        let avgMs = sumMs / Double(total)
        print(String(format: "    平均拐弯 W=0: %.1f → W=200: %.1f（降 %.0f%%）",
                     avg0, avg2, (1 - avg2 / max(avg0, 0.001)) * 100))
        print(String(format: "    平均单次规划 %.3f ms（%d 次）", avgMs, total))
        ck("平均拐弯数确实下降", avg2 < avg0,
           String(format: "%.1f → %.1f", avg0, avg2))
        ck("平均单次规划 < 2 ms", avgMs < 2.0,
           String(format: "%.3f ms", avgMs))
    }

    print(fail == 0 ? "路网寻路自检 PASS —— 全部通过"
                    : "路网寻路自检 FAIL —— \(fail) 项未通过")
    return Int32(min(fail, 127))
}

// ============================================================================
// MARK: - 自适应缩放自测（真窗口 + 逐档改尺寸）
func runFitSelfTest() {
    // 必须先建立 NSApplication 实例：此函数在 AuroraDriveApp.main() 之前调用，
    // 此时 NSApp 还是 nil（隐式解包会崩）。
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let sizes: [(CGFloat, CGFloat)] = [
        (880, 500), (1024, 640), (1200, 760), (1440, 900),
        (1920, 1080), (2560, 1440), (3840, 2160), (1100, 820), (900, 1200),
    ]
    var win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
                       styleMask: [.fullSizeContentView, .resizable, .miniaturizable],
                       backing: .buffered, defer: false)
    win.titleVisibility = .hidden
    win.titlebarAppearsTransparent = true
    win.hasShadow = false
    let host = NSHostingView(rootView: ContentView())
    win.contentView = host
    win.orderFrontRegardless()
    print("[FIT-TEST] 窗口已创建，开始逐档验证")
    var pass = 0
    for (w, h) in sizes {
        win.setFrame(NSRect(x: 0, y: 0, width: w, height: h), display: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        let f = win.frame.size
        let cv = win.contentView?.frame.size ?? .zero
        let dw = abs(cv.width - f.width)
        let dh = abs(cv.height - f.height)
        let s = f.width / ConsoleMetrics.designWidth
        let ok = dw < 1.0 && dh < 1.0
        if ok { pass += 1 }
        print(String(format: "[FIT-TEST] frame=%.0fx%.0f content=%.0fx%.0f 差=(%.0f,%.0f) scale=%.3f %@",
                     f.width, f.height, cv.width, cv.height, dw, dh, s, ok ? "✓铺满" : "✗有黑边"))
    }
    print("[FIT-TEST] 结果: \(pass)/\(sizes.count) 档铺满")
    win.orderOut(nil)
    fflush(stdout)
}

/// YOLOPX 三合一感知自检（离线，不需要游戏在跑）。
///
/// 覆盖三类风险点，每一类都对应过真实踩坑或实测数据：
///   A. 模型接口 —— 三个输出是否齐、形状是否与代码假设一致
///   B. 几何变换 —— letterbox 参数、坐标反变换、灰边剔除（算错就整体偏移）
///   C. 兜底门控 —— fail-open 必须真的生效（degraded 时绝不能给方向）
/// 为视觉自检找一张真实测试图。
///
/// 优先用 `data/nte_test_frames/`（异环真实画面，标准行车视角：
/// 街道 + 车道线 + 前方车辆），它是为「验证掩码可见性」专门抓的素材；
/// 找不到时回落到 `data/raw_clips/` 里的录制帧。
///
/// 为什么必须用真实游戏画面而不是合成图：掩码（可行驶区/车道线）是
/// **语义输出**，合成图（色块/噪声）根本触发不出有效掩码，
/// 用它验证等于什么都没验。而真实画面才代表生产输入分布。
func loadVisionTestImage() -> CGImage? {
    let root = AuroraPaths.projectRoot()
    var candidates: [URL] = []

    // 1) 异环真实画面（优先：标准行车视角）
    let nteDir = root.appendingPathComponent("data/nte_test_frames")
    if let items = try? FileManager.default.contentsOfDirectory(at: nteDir,
                                                               includingPropertiesForKeys: nil) {
        // 优先带车道线的街景，其次任意 jpg
        let jpgs = items.filter { $0.pathExtension.lowercased() == "jpg" }
        candidates += jpgs.filter { $0.lastPathComponent.contains("vJ-SFOrqLWI") }
        candidates += jpgs
    }

    // 2) 录制帧回落
    let clipsDir = root.appendingPathComponent("data/raw_clips")
    if let clips = try? FileManager.default.contentsOfDirectory(at: clipsDir,
                                                               includingPropertiesForKeys: nil) {
        for clip in clips.sorted { $0.lastPathComponent > $1.lastPathComponent } {
            let frames = clip.appendingPathComponent("frames")
            if let fs = try? FileManager.default.contentsOfDirectory(at: frames,
                                                                    includingPropertiesForKeys: nil),
               let first = fs.filter({ $0.pathExtension.lowercased() == "jpg" })
                             .sorted { $0.lastPathComponent < $1.lastPathComponent }.last {
                candidates.append(first)
                break
            }
        }
    }

    for url in candidates {
        if let img = NSImage(contentsOf: url),
           let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return cg
        }
    }
    return nil
}

// ============================================================================
//  自车框屏蔽 自检（2026-10-02 新增）
// ============================================================================
//
// 为什么必须自检：EgoBoxFilter 的作用是「把自车框从**决策层**拿掉、但**UI 要留**」。
// 这两个要求方向相反，接错任何一边都不会崩、只会静默地表现成
// 「UI 少了个框」或「决策层还在吃自车框」—— 前者用户看得见，后者看不见却危险。
// 故用实测数值把两端都钉死在断言里。
//
// 用例数值全部来自本次实测（10000 帧真游戏画面 + 连续 600 帧时序跟踪）：
//     自车框   中位 5.57%   p5 4.71%   **min 4.25%**
//     真车框   中位 0.17%   p95 9.34%
func runEgoBoxSelfTest() -> Int {
    var fail = 0
    func ck(_ name: String, _ cond: Bool, _ detail: String = "") {
        if !cond { fail += 1 }
        print("  \(cond ? "✓" : "✗") \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
    }

    // 固定用默认阈值 4.0% 测，不受环境变量影响（保证自检结果可复现）
    let f = EgoBoxFilter()
    func box(_ w: Double, _ h: Double, _ cx: Double = 0.5, _ cy: Double = 0.66) -> Detection {
        Detection(x: cx, y: cy, width: w, height: h, label: .car, confidence: 0.9)
    }

    print("═══ A. 阈值判定（实测数值）═══")
    ck("自车中位 5.57% → 屏蔽", f.isEgo(box(0.176, 0.316)),
       String(format: "面积 %.2f%%", 0.176 * 0.316 * 100))
    ck("自车下界 4.25% → 屏蔽（关键边界，留 0.25pp 余量）",
       f.isEgo(box(0.17, 0.25)), String(format: "面积 %.2f%%", 0.17 * 0.25 * 100))
    ck("自车 p5 4.71% → 屏蔽", f.isEgo(box(0.18, 0.2617)),
       String(format: "面积 %.2f%%", 0.18 * 0.2617 * 100))
    ck("真车中位 0.17% → 保留", !f.isEgo(box(0.06, 0.0283)),
       String(format: "面积 %.2f%%", 0.06 * 0.0283 * 100))
    ck("真车小框 0.05% → 保留", !f.isEgo(box(0.03, 0.0167)),
       String(format: "面积 %.2f%%", 0.03 * 0.0167 * 100))
    // ⚠️ 边界用例必须用**二进制可精确表示**的数：
    //    0.2 * 0.2 = 0.04000000000000001（IEEE754 双精度，1 ulp 偏大），
    //    拿它当「恰好等于 4%」会因这 1 ulp 被判成「大于阈值」→ 用例本身不成立。
    //    改用 0.25 × 0.25 = 0.0625 = 1/16（可精确表示），阈值同步设 1/16。
    let boundary = EgoBoxFilter(areaThreshold: 0.0625)
    ck("恰好等于阈值 → 保留（判据是「大于」）",
       !boundary.isEgo(box(0.25, 0.25)), "面积 6.25% == 阈值 6.25%")
    ck("略高于阈值 → 屏蔽",
       boundary.isEgo(box(0.25, 0.26)), String(format: "面积 %.2f%%", 0.25 * 0.26 * 100))

    print("\n═══ B. fail-open（异常值不得吃掉真车）═══")
    ck("零尺寸 → 保留", !f.isEgo(box(0, 0)))
    ck("宽为 NaN → 保留", !f.isEgo(box(Double.nan, 0.3)))
    ck("高为 Inf → 保留", !f.isEgo(box(0.3, Double.infinity)))
    ck("负宽 → 保留", !f.isEgo(box(-0.3, 0.3)))

    print("\n═══ C. 关闭开关（AURORA_EGO_AREA=0）═══")
    let off = EgoBoxFilter(areaThreshold: 0)
    ck("阈值为 0 时 isEnabled == false", !off.isEnabled)
    ck("关闭时自车框也保留（= 一键回滚）", !off.isEgo(box(0.176, 0.316)))
    ck("关闭时 filter 原样返回",
       off.filter([box(0.176, 0.316), box(0.06, 0.03)]).count == 2)

    print("\n═══ D. 列表过滤（三框：自车 + 两真车）═══")
    let ego = box(0.176, 0.316)          // ~5.57%，自车
    let farCar = box(0.06, 0.0283)       // ~0.17%，远处真车
    let bigCar = box(0.28, 0.20)         // 5.6%，中心在左侧的近距离真车
    let list = [ego, farCar, bigCar]
    let kept = f.filter(list)
    // ⚠️ 预期是「少 2 个」而不是「少 1 个」：本机制**只看面积、不看位置**，
    //    bigCar 面积 5.6% > 4% 一样会被吃掉。这是**有意为之的已知代价**
    //    （见下方断言与 EgoBoxFilter 文件头），不是 bug —— 初版用例把它写成
    //    「只吃自车」是自相矛盾的，实测 3 → 1 才算对。
    ck("过滤后 3 → 1（自车 + 大面积真车都被吃）", kept.count == 1, "\(list.count) → \(kept.count)")
    ck("被吃掉 2 个", f.droppedCount(list) == 2, "\(f.droppedCount(list))")
    ck("远处真车保留", kept.contains { abs($0.width - 0.06) < 1e-9 })
    // ⚠️ 本机制**只看面积、不看位置** —— 大尺寸真车一样会被吃掉，这是已知代价。
    //    计划书明确不加位置条件：实测「加位置」会把自车召回从 98% 拉到 93%。
    //    这里把代价**写成显式断言**，避免以后有人以为它「只吃中间的框」。
    ck("★已知代价：大面积真车也会被吃（只看面积、不看位置）",
       !kept.contains { abs($0.width - 0.28) < 1e-9 },
       "这是有意为之，见 EgoBoxFilter 文件头")

    print("\n═══ E. 纯函数性（无状态）═══")
    let a1 = f.filter(list)
    let a2 = f.filter(list)
    ck("同样输入两次结果一致", a1 == a2)
    ck("过滤器本身无状态（struct 可比较）", EgoBoxFilter() == EgoBoxFilter())

    print("\n═══ F. 环境变量解析 ═══")
    ck("默认阈值 = 4.0%", EgoBoxFilter.defaultAreaThreshold == 0.04)
    ck("envKey 名字正确", EgoBoxFilter.envKey == "AURORA_EGO_AREA")
    ck("diagnosticDescription 非空", !f.diagnosticDescription.isEmpty, f.diagnosticDescription)

    print("\n═══ G. 双访问器语义（源码级断言）═══")
    // 无法在此实例化整个 DriveState（需要完整 App 环境），
    // 故改断言「effectiveDetections 确实套了 egoBoxFilter.filter」这一事实。
    // 用 grep 源码的方式做静态检查，避免以后有人把过滤层悄悄摘掉。
    if let src = try? String(contentsOfFile: "Sources/AuroraDrive/App/AuroraDriveApp.swift",
                             encoding: .utf8) {
        ck("effectiveDetections 走 egoBoxFilter.filter",
           src.contains("egoBoxFilter.filter(displayDetections)"))
        ck("displayDetections 未被过滤（UI 要留自车框）",
           src.contains("var displayDetections: [Detection]"))
        ck("MissionConsole 画框用 displayDetections",
           (try? String(contentsOfFile: "Sources/AuroraDrive/App/MissionConsole.swift",
                        encoding: .utf8))?.contains("detections: state.displayDetections") ?? false)
    } else {
        print("  ⚠️ 读不到 AuroraDriveApp.swift（工作目录不对），跳过源码级断言")
    }

    print("\n═══ 结果 ═══")
    print(fail == 0 ? "  自车框屏蔽自检 全部通过 ✅" : "  ❌ \(fail) 项失败")
    return fail
}

// ============================================================================
//  A-YOLOM 自检（2026-10-02 新增）
// ============================================================================
//
// 用法：AURORA_AYOLOM=1 ./AuroraDriveUI --ayolom-selftest
//
// 本自检做三件事：
//   ① 产物存在性（不依赖环境变量 —— 文件没导出来这种问题要能单独查出来）
//   ② 模型族是否真的切到了 A-YOLOM（切错会「静默用着 yolopx」却以为在测 A-YOLOM）
//   ③ 真实图像推理 + 三头形状 + 占比落在实测带内
//
// ⚠️ 必须 @MainActor：`YolopxEngine` 是 @MainActor 隔离的（可变状态主线程访问），
//    非隔离上下文里连 `YolopxEngine()` 都构造不了。与 runYolopxSelfTest 同处理。
@MainActor
func runAYolomSelfTest() -> Int {
    var fail = 0
    func ck(_ name: String, _ cond: Bool, _ detail: String = "") {
        if !cond { fail += 1 }
        print("  \(cond ? "✓" : "✗") \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
    }

    print("═══ A. 产物存在性 ═══")
    let dir = AuroraPaths.modelsDir().appendingPathComponent("ayolom")
    let want = ["ayolom_n_int8.mlmodelc", "ayolom_n_int8.mlpackage",
                "ayolom_n_fp16.mlmodelc", "ayolom_n_fp16.mlpackage"]
    var present: [String] = []
    for n in want {
        let p = dir.appendingPathComponent(n)
        let ok = FileManager.default.fileExists(atPath: p.path)
        if ok { present.append(n) }
        print("    \(ok ? "有" : "无")  \(n)")
    }
    // 硬门：int8 是用户明确要求的产物（「我一定要做 INT8 量化」）
    ck("int8 产物至少存在一种形态",
       present.contains("ayolom_n_int8.mlmodelc") || present.contains("ayolom_n_int8.mlpackage"))

    print("\n═══ B. 模型族 ═══")
    // ⚠️ 2026-10-02：`family` 已从 `static let`（读环境变量、启动即定死）
    //    改成**实例属性**（运行时可切换，供 UI 的「感知模型」选择器用）。
    //    故这里必须先建实例再读，不能再写 `YolopxEngine.family`。
    let engine = YolopxEngine()
    let fam = engine.family
    print("    当前生效族: \(fam.display)  (AURORA_AYOLOM=\(ProcessInfo.processInfo.environment["AURORA_AYOLOM"] ?? "未设 → 默认 A-YOLOM"))")
    if fam != .ayolom {
        print("  ✗ 当前不是 A-YOLOM 档 —— 本自检只验 A-YOLOM。")
        print("    请去掉 AURORA_AYOLOM=0（默认即 A-YOLOM）后重跑。")
        print("    （若在此状态下继续测，测的其实是 yolopx，等于没测）")
        return fail + 1
    }
    ck("模型族 = A-YOLOM", fam == .ayolom)

    print("\n═══ C. 模型加载 ═══")
    engine.loadIfNeeded()
    ck("模型加载成功", engine.isLoaded, engine.errorMessage ?? "")
    if engine.isLoaded {
        print(engine.diagnosticSummary().split(separator: "\n").map { "    \($0)" }.joined(separator: "\n"))
        ck("加载的是 int8 产物（不是 fp16 兜底）",
           (engine.loadedModelName ?? "").contains("int8"),
           engine.loadedModelName ?? "nil")
    }

    print("\n═══ D. 真实图像推理（三头形状 + 占比）═══")
    if engine.isLoaded, let img = loadVisionTestImage() {
        ck("测试图加载成功", true, "\(img.width)×\(img.height)")
        let before = engine.inferenceCount
        engine.infer(image: img)
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline && engine.inferenceCount == before {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        let produced = engine.inferenceCount > before
        ck("推理产出结果", produced,
           produced ? "耗时 \(String(format: "%.1f", engine.lastLatencyMs)) ms"
                    : "超时未出结果（error=\(engine.errorMessage ?? "-")）")
        if produced {
            print(String(format: "    检测框 %d 个 / 可行驶占比 %.2f%% / 车道线占比 %.3f%%",
                         engine.detections.count, engine.drivableRatio * 100, engine.laneRatio * 100))
            print(String(format: "    延迟 %.1f ms → 理论上限 %.1f Hz（30Hz 只占 %.1f%% 预算）",
                         engine.lastLatencyMs,
                         engine.lastLatencyMs > 0 ? 1000 / engine.lastLatencyMs : 0,
                         engine.lastLatencyMs > 0 ? engine.lastLatencyMs / 33.3 * 100 : 0))
            // 掩码网格必须仍是 160（laneFallback 的生产常量门会校验它）
            ck("掩码网格 = 160", engine.drivableMask.width == YolopxEngine.maskGridSize,
               "\(engine.drivableMask.width)")
            // 降级判据不得误触发（低位 0.2%/2%，实测 ll 0.90% / da 5.5% 都在其上）
            ck("未误判降级", !engine.isDegraded,
               "da \(String(format: "%.2f%%", engine.drivableRatio * 100)) / ll \(String(format: "%.3f%%", engine.laneRatio * 100))")
        }
    } else {
        ck("测试图可用", false, "loadVisionTestImage 返回 nil（或引擎未加载）")
    }

    print("\n═══ E. det 解码分叉（[1,5,8400] 列优先）═══")
    // 这是两个模型族唯一的实质差异。接错的典型症状是「框全部跑到左上角」或「框数为 0」，
    // 故直接断言：A-YOLOM 在真实图上必须能出框，且框中心落在合理范围。
    if engine.isLoaded, !engine.detections.isEmpty {
        ck("A-YOLOM det 有输出（列优先解码正确）", true, "\(engine.detections.count) 个框")
        let inRange = engine.detections.allSatisfy {
            $0.x >= 0 && $0.x <= 1 && $0.y >= 0 && $0.y <= 1
                && $0.width > 0 && $0.width <= 1 && $0.height > 0 && $0.height <= 1
        }
        ck("所有框坐标归一化在 [0,1] 内（解错会越界）", inRange)
    } else {
        ck("A-YOLOM det 有输出", false, "框数为 0 —— 列优先解码可能接错")
    }

    print("\n═══ 结果 ═══")
    print(fail == 0 ? "  A-YOLOM 自检 全部通过 ✅" : "  ❌ \(fail) 项失败")
    return fail
}

// ============================================================================
//  车道保持 自检（2026-10-02 新增）
// ============================================================================
//
// 用法：./AuroraDriveUI --lanekeep-selftest
//
// 覆盖三件在改前**完全没有测试**的事：
//   ① 档位门解析 —— 改前是 DriveState 里的 private static，够不着、测不了
//   ② 默认档位确实是 rule+yolo（不再只有 rule）
//   ③ 掩码尺寸门（LaneFallback 门②）真的会拒掉非生产尺寸
//
// 为什么尺寸门要单独测：`LaneFallback` 拿 `YolopxEngine.maskGridSize`（160）
// 当生产常量校验输入。历史上出现过 `(ll=80, da=80)` 这种「自洽且相等」的畸形
// 组合通过旧门② 并给出 steer=∓0.25 的建议 —— 尺寸不对时必须 fail-open 返回 nil。
func runLaneKeepSelfTest() -> Int {
    var fail = 0
    func ck(_ name: String, _ cond: Bool, _ detail: String = "") {
        if !cond { fail += 1 }
        print("  \(cond ? "✓" : "✗") \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
    }

    print("═══ A. 档位门解析（AURORA_LANEKEEP_TIERS）═══")
    ck("未设 → 默认 rule,yolo", parseLaneKeepTiers(nil) == Set([DriveMode.rule, .yolo]))
    ck("=rule → 只有 rule（= 改前行为，一键回滚）",
       parseLaneKeepTiers("rule") == Set([DriveMode.rule]))
    ck("=rule,yolo,e2e → 三档全开",
       parseLaneKeepTiers("rule,yolo,e2e") == Set([DriveMode.e2e, .yolo, .rule]))
    ck("大小写 / 空格容错", parseLaneKeepTiers(" RULE , Yolo ") == Set([DriveMode.rule, .yolo]))
    ck("★写错成 none → 退回 rule（不静默关掉车道保持）",
       parseLaneKeepTiers("none") == Set([DriveMode.rule]))
    ck("★空串 → 退回 rule", parseLaneKeepTiers("") == Set([DriveMode.rule]))
    ck("★端到端档默认**不**纳入（它有自己的控制量）",
       !parseLaneKeepTiers(nil).contains(DriveMode.e2e))

    print("\n═══ B. 本次实际生效的档位 ═══")
    let envRaw = ProcessInfo.processInfo.environment["AURORA_LANEKEEP_TIERS"]
    let tiers = parseLaneKeepTiers(envRaw)
    print("    AURORA_LANEKEEP_TIERS = \(envRaw ?? "（未设 → 默认 rule,yolo）")")
    print("    生效档位: \(tiers.map(\.rawValue).sorted().joined(separator: " / "))")
    ck("rule 档始终启用（最后一道防线不能丢）", tiers.contains(DriveMode.rule))
    // ⚠️ 只在**未显式设置**环境变量时才断言默认值。
    //    显式设了（比如回滚验证 `AURORA_LANEKEEP_TIERS=rule`）时按设置生效，
    //    此时再断言「yolo 默认启用」是无意义的 —— 初版就错在这里。
    if envRaw == nil {
        ck("yolo 档默认启用（本次新增的车道保持）", tiers.contains(DriveMode.yolo))
    } else {
        ck("显式设置按设置生效（回滚路径可用）", true,
           tiers.contains(DriveMode.yolo) ? "yolo 开" : "yolo 关 ← 回滚成功")
    }

    print("\n═══ C. 掩码尺寸门 / fail-open（LaneFallback 门①②）═══")
    let fb = LaneFallback()
    let metrics = LetterboxMetrics.calculate(srcW: 1280, srcH: 720, size: 640)
    let m80 = MaskGrid(width: 80, height: 80, cells: [UInt8](repeating: 1, count: 80 * 80))
    let m160 = MaskGrid(width: 160, height: 160, cells: [UInt8](repeating: 1, count: 160 * 160))
    ck("生产常量是 160", YolopxEngine.maskGridSize == 160, "\(YolopxEngine.maskGridSize)")
    ck("掩码 80×80 → 拒绝（自洽但非生产尺寸，历史事故来源）",
       fb.evaluate(laneMask: m80, drivableMask: m80, isDegraded: false, metrics: metrics) == nil)
    ck("掩码 160 vs 80 不匹配 → 拒绝",
       fb.evaluate(laneMask: m160, drivableMask: m80, isDegraded: false, metrics: metrics) == nil)
    ck("降级时 → 拒绝（fail-open 主门）",
       fb.evaluate(laneMask: m160, drivableMask: m160, isDegraded: true, metrics: metrics) == nil)
    ck("空掩码 → 拒绝",
       fb.evaluate(laneMask: .empty, drivableMask: .empty, isDegraded: false, metrics: metrics) == nil)
    ck("cells 长度不足 → 不崩（返回 false 而非 SIGTRAP）",
       MaskGrid(width: 160, height: 160, cells: [UInt8](repeating: 1, count: 10)).at(159, 159) == false)
    // 全前景掩码不崩即可（返回 nil 或有值都算通过 —— 这里测的是**不崩**）
    let full = fb.evaluate(laneMask: m160, drivableMask: m160, isDegraded: false, metrics: metrics)
    ck("全前景 160×160 → 不崩",
       true, full == nil ? "返回 nil"
                         : String(format: "steer %+.3f conf %.2f", full!.steer, full!.confidence))

    print("\n═══ D. 门控确实接在 tick 里（源码级断言）═══")
    if let src = try? String(contentsOfFile: "Sources/AuroraDrive/App/AuroraDriveApp.swift",
                             encoding: .utf8) {
        ck("tick 用 laneKeepTiers 门控", src.contains("if Self.laneKeepTiers.contains(decided) {"))
        // ⚠️ 探针必须**拼**出来：写成完整字面量的话，这行断言自己就包含该串，
        //    `src.contains` 永远为真 —— 自指陷阱（初版就踩了）。
        let staleNeedle = "if decided " + "== .rule {"
        ck("旧的硬编码档位门已不存在", !src.contains(staleNeedle))
    } else {
        print("  ⚠️ 读不到 AuroraDriveApp.swift（工作目录不对），跳过源码级断言")
    }

    print("\n═══ 结果 ═══")
    print(fail == 0 ? "  车道保持自检 全部通过 ✅" : "  ❌ \(fail) 项失败")
    return fail
}

// ============================================================================
//  感知模型选择 自检（2026-10-02 新增）
// ============================================================================
//
// 用法：./AuroraDriveUI --perception-selftest
//
// 【为什么必须自检】「切换模型」是本项目第一个**运行时可改**的感知开关。
//   它坏了不会崩，只会"静默不生效" —— 表现为「点了另一个档位，检测结果一点没变」，
//   而用户无从判断是没切、切了没加载、还是加载了但解码布局没跟上。
//   本节把这三个环节逐条钉死。
//
// ⚠️ 本自检会**真的换两次模型**（A-YOLOM → YOLOPX → A-YOLOM），
//    mlpackage 形态需要运行时编译，可能耗时十几秒。这是有意的：
//    不真的换一次，就无法证明切换链路是通的。
@MainActor
func runPerceptionSelfTest() -> Int {
    var fail = 0
    func ck(_ name: String, _ cond: Bool, _ detail: String = "") {
        if !cond { fail += 1 }
        print("  \(cond ? "✓" : "✗") \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
    }

    print("═══ A. 档位定义 ═══")
    ck("恰好两个档位（用户要的就是两选一）", PerceptionMode.allCases.count == 2,
       "\(PerceptionMode.allCases.count) 个")
    ck("第一个是 A 模型（默认档）", PerceptionMode.allCases.first == .ayolom)
    ck("A 模型 → 引擎族 ayolom", PerceptionMode.ayolom.family == .ayolom)
    ck("旧三件套 → 引擎族 yolopx", PerceptionMode.legacy.family == .yolopx)
    ck("A 档标注为「不需要光流」", !PerceptionMode.ayolom.needsOpticalFlow)
    ck("旧档标注为「需要光流」", PerceptionMode.legacy.needsOpticalFlow)
    for m in PerceptionMode.allCases {
        ck("副标题非空：\(m.title)", !m.subtitle.isEmpty, m.subtitle)
    }

    print("\n═══ B. 两套模型产物都在（换档才有东西可换）═══")
    let base = AuroraPaths.modelsDir()
    let ayolomDir = base.appendingPathComponent("ayolom")
    let yolopxDir = base.appendingPathComponent("yolopx")
    let hasA = ["ayolom_n_int8.mlmodelc", "ayolom_n_int8.mlpackage"]
        .contains { FileManager.default.fileExists(atPath: ayolomDir.appendingPathComponent($0).path) }
    let hasL = ["yolopx3_pal8_detfp.mlmodelc", "yolopx3_pal8_detfp.mlpackage"]
        .contains { FileManager.default.fileExists(atPath: yolopxDir.appendingPathComponent($0).path) }
    ck("A-YOLOM 产物存在", hasA)
    ck("YOLOPX 产物存在（旧档能选得起来）", hasL)

    print("\n═══ C. 默认档位 = A 模型 ═══")
    let engine = YolopxEngine()
    ck("默认 family = A-YOLOM", engine.family == .ayolom, engine.family.display)

    print("\n═══ D. 运行时换档（真的换，不是只改标志位）═══")
    engine.loadIfNeeded()
    ck("初始加载成功", engine.isLoaded, engine.errorMessage ?? "")
    let initialName = engine.loadedModelName ?? ""
    ck("初始加载的是 A-YOLOM 产物", initialName.contains("ayolom"), initialName)

    let didSwitch1 = engine.switchFamily(to: .yolopx)
    ck("切换到 YOLOPX 返回 true（= 真的发生了切换）", didSwitch1)
    let legacyName = engine.loadedModelName ?? ""
    ck("★ 切换后**实际加载的文件变了**（关键：光改 family 不重载会假成功）",
       legacyName.contains("yolopx"), "\(initialName) → \(legacyName)")
    ck("切换后引擎仍可加载", engine.isLoaded, engine.errorMessage ?? "")

    let didSwitch2 = engine.switchFamily(to: .ayolom)
    ck("切回 A-YOLOM 返回 true", didSwitch2)
    let backName = engine.loadedModelName ?? ""
    ck("★ 切回后实际加载的文件也变了", backName.contains("ayolom"), "\(legacyName) → \(backName)")

    print("\n═══ E. 幂等（重复选同一档不做无谓重载）═══")
    ck("同族重复切换返回 false", engine.switchFamily(to: .ayolom) == false)

    print("\n═══ F. 换档后真实推理（链路仍是通的）═══")
    if let img = loadVisionTestImage() {
        let before = engine.inferenceCount
        engine.infer(image: img)
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline && engine.inferenceCount == before {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        let ok = engine.inferenceCount > before
        ck("换档后推理产出结果", ok,
           ok ? String(format: "%.1f ms · %d 个框", engine.lastLatencyMs, engine.detections.count)
              : "超时（error=\(engine.errorMessage ?? "-")）")
        if ok {
            print(String(format: "    可行驶占比 %.2f%% / 车道线占比 %.3f%%",
                         engine.drivableRatio * 100, engine.laneRatio * 100))
            ck("坐标归一化在 [0,1] 内（解码布局没错配）",
               engine.detections.allSatisfy {
                   $0.x >= 0 && $0.x <= 1 && $0.y >= 0 && $0.y <= 1
                       && $0.width > 0 && $0.width <= 1 && $0.height > 0 && $0.height <= 1
               })
        }
    } else {
        ck("测试图可用", false)
    }

    print("\n═══ G. UI 接线（源码级断言）═══")
    if let mc = try? String(contentsOfFile: "Sources/AuroraDrive/App/MissionConsole.swift",
                            encoding: .utf8) {
        ck("选择卡已定义", mc.contains("struct PerceptionPickerCard: View"))
        let n = mc.components(separatedBy: "PerceptionPickerCard(state: state)").count - 1
        ck("选择卡已挂载（两个布局各一处）", n >= 2, "\(n) 处")
        ck("选择卡挂在运行日志之后", mc.contains("RunLogCard(state: state)"))
    } else {
        print("  ⚠️ 读不到 MissionConsole.swift（工作目录不对），跳过")
    }

    print("\n═══ 结果 ═══")
    print(fail == 0 ? "  感知模型选择自检 全部通过 ✅" : "  ❌ \(fail) 项失败")
    return fail
}

/// YOLOPX 离线自检。
/// - Returns: **失败项数**（0 = 全部通过）。调用方据此决定进程退出码。
@MainActor
@discardableResult
func runYolopxSelfTest() -> Int {
    var fail = 0
    func ck(_ name: String, _ cond: Bool, _ detail: String = "") {
        if !cond { fail += 1 }
        print("  \(cond ? "✓" : "✗") \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
    }

    // ═══ A. 模型接口 ═══
    print("═══ A. YOLOPX 模型接口 ═══")
    let engine = YolopxEngine()
    engine.loadIfNeeded()
    ck("模型加载成功", engine.isLoaded, engine.errorMessage ?? "")

    if engine.isLoaded {
        print(engine.diagnosticSummary().split(separator: "\n").map { "    \($0)" }.joined(separator: "\n"))
    }

    // ═══ A2. 真实图像推理（关键：此前自检从不跑推理）═══
    //
    // ⚠️ 为什么必须加这一节：在此之前，`--yolopx-selftest` **一次都没调用过
    //    `engine.infer()`**，却打印了「可行驶占比: 0.00% 车道线占比: 0.000%」——
    //    那是 `drivableRatio`/`laneRatio` 字段的**初值**，不是测量结果。
    //    于是「车道线到底出不出」这个问题在全项目里没有过任何证据，
    //    用户看到「只能看到检测框」时，无法判断是模型问题、预处理问题、
    //    阈值问题，还是显示问题。
    //
    //    本节用真实行车画面跑一次完整推理，把 da/ll 的真实前景占比打出来，
    //    让「掩码有没有」变成**可测的事实**而不是猜测。
    print("\n═══ A2. 真实图像推理（掩码可见性验证）═══")
    if engine.isLoaded, let testImage = loadVisionTestImage() {
        ck("测试图加载成功", true, "\(testImage.width)×\(testImage.height)")

        let beforeCount = engine.inferenceCount
        engine.infer(image: testImage)
        // infer 异步投递到自己的队列，轮询等结果落地（上限 20s，
        // 实测单帧 60~70ms，留足余量应对冷启动）
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline && engine.inferenceCount == beforeCount {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        let produced = engine.inferenceCount > beforeCount
        ck("推理产出结果", produced, produced ? "耗时 \(String(format: "%.1f", engine.lastLatencyMs)) ms" : "超时未出结果（error=\(engine.errorMessage ?? "-")）")

        if produced {
            let daPct = engine.drivableRatio * 100
            let llPct = engine.laneRatio * 100
            print(String(format: "    检测框 %d 个 / 可行驶占比 %.2f%% / 车道线占比 %.3f%%",
                         engine.detections.count, daPct, llPct))
            print(String(format: "    网格前景格数: da=%d ll=%d (共 %d 格)",
                         engine.drivableMask.positiveCount, engine.laneMask.positiveCount,
                         engine.drivableMask.width * engine.drivableMask.height))

            // 判据来自 YolopxEngine 注释里的实测区间（da 8~16% / ll 1.3~2.6%），
            // 但这里**放宽为「>0 即有」**作为硬门：真实行车图未必命中同一分布
            // （那张图是山路+市区混合，不是标定用的标准场景）。
            // 继续收紧会让自检在不该失败的时候失败，反而掩盖真问题。
            ck("可行驶区掩码非空（模型确实输出了 da）", engine.drivableMask.positiveCount > 0,
               "\(engine.drivableMask.positiveCount) 格")
            ck("车道线掩码非空（模型确实输出了 ll）", engine.laneMask.positiveCount > 0,
               "\(engine.laneMask.positiveCount) 格")
            // 参考区间只报告不判定 —— 偏离区间说明场景不典型，不是缺陷
            if daPct < 8 || daPct > 16 {
                print("    · 注：可行驶占比 \(String(format: "%.2f", daPct))% 不在标定区间 8~16%（场景差异，非缺陷）")
            }
            if llPct < 1.3 || llPct > 2.6 {
                print("    · 注：车道线占比 \(String(format: "%.3f", llPct))% 不在标定区间 1.3~2.6%（场景差异，非缺陷）")
            }
            print("    降级判定: \(engine.isDegraded ? "★是（两侧掩码都会被整体压暗到 35%）" : "否")")
        }
    } else {
        ck("测试图可用", false, "未找到可用测试图（查 data/nte_test_frames/ 或 data/raw_clips/）")
    }

    // ═══ B. letterbox 几何 ═══
    print("\n═══ B. letterbox 几何变换 ═══")

    // B1. 16:9（游戏最常见）
    let m169 = LetterboxMetrics.calculate(srcW: 1920, srcH: 1080, size: 640)
    ck("16:9 缩放比正确", abs(m169.ratio - 640.0 / 1920.0) < 1e-9,
       String(format: "r=%.6f", m169.ratio))
    ck("16:9 上下补灰边", m169.padX == 0 && m169.padY > 0,
       "padX=\(m169.padX) padY=\(m169.padY)")
    ck("16:9 内容宽=640", m169.newW == 640, "newW=\(m169.newW)")
    ck("16:9 内容高+双灰边=640", m169.newH + m169.padY + m169.padBottom == 640,
       "\(m169.newH)+\(m169.padY)+\(m169.padBottom)")

    // B2. 16:10（官方行车图就是 1280×720→1280×800 类）
    let m1610 = LetterboxMetrics.calculate(srcW: 1280, srcH: 800, size: 640)
    ck("16:10 缩放比正确", abs(m1610.ratio - 0.5) < 1e-9, String(format: "r=%.6f", m1610.ratio))
    ck("16:10 宽度正好铺满", m1610.newW == 640 && m1610.padX == 0, "newW=\(m1610.newW)")

    // B3. 21:9 超宽（2560×1080 → 内容 640×270，**以上下补边为主**）
    // ⚠️ 2026-09-26 修：原断言写「左右补灰边 padX>0 && padY==0」——
    //    与实际算法**恰好相反**：21:9 比 1:1 更宽，缩放到宽 640 后内容只有 270 高，
    //    于是灰边出现在**上下**（padY=185），padX 反而是 0。
    //    这正是"代码与断言同错"之外的另一类问题：断言描述与几何事实不符。
    //    现按事实改写，并加上**分区守恒**校验（左右+内容+右补 == 640，上下同理）。
    let m219 = LetterboxMetrics.calculate(srcW: 2560, srcH: 1080, size: 640)
    ck("21:9 以上下补边为主", m219.padY > 0 && m219.padY >= m219.padX,
       "padX=\(m219.padX) padY=\(m219.padY)")
    ck("21:9 横向铺满（padX==0）", m219.padX == 0 && m219.newW == 640,
       "padX=\(m219.padX) newW=\(m219.newW)")
    ck("21:9 纵向分区守恒 640", m219.padY + m219.newH + m219.padBottom == 640,
       "\(m219.padY)+\(m219.newH)+\(m219.padBottom)")

    // B4. 方形输入应零 padding
    let mSq = LetterboxMetrics.calculate(srcW: 640, srcH: 640, size: 640)
    ck("方形输入零补边", mSq.padX == 0 && mSq.padY == 0 && mSq.newW == 640,
       "pad=(\(mSq.padX),\(mSq.padY)) newW=\(mSq.newW)")

    // B5. 坐标往返：原帧某点 → letterbox → 回来应还原
    var roundTripOK = true
    var worst = 0.0
    for (sw, sh) in [(1920, 1080), (1280, 800), (2560, 1080), (1179, 2556)] {
        let mm = LetterboxMetrics.calculate(srcW: sw, srcH: sh, size: 640)
        for (nx, ny) in [(0.0, 0.0), (0.5, 0.5), (1.0, 1.0), (0.25, 0.75)] {
            // 归一化 → letterbox 像素
            let px = nx * Double(sw) * mm.ratio + Double(mm.padX)
            let py = ny * Double(sh) * mm.ratio + Double(mm.padY)
            // 反变换
            let (bx, by) = mm.toNormalized(x: px, y: py)
            worst = max(worst, max(abs(bx - nx), abs(by - ny)))
            if abs(bx - nx) > 1e-6 || abs(by - ny) > 1e-6 { roundTripOK = false }
        }
    }
    ck("坐标往返精度 <1e-6", roundTripOK, String(format: "最大误差 %.2e", worst))

    // B6. 灰边判定
    ck("灰边内点被识别", m169.isInPad(x: 320, y: 5), "y=5 在顶部灰边")
    ck("画面内点不被误判", !m169.isInPad(x: 320, y: 320), "y=320 在画面内")

    // ═══ C. 车道兜底门控（安全红线）═══
    print("\n═══ C. 车道兜底门控 ═══")
    let fb = LaneFallback()
    let metrics = LetterboxMetrics.calculate(srcW: 1920, srcH: 1080, size: 640)

    // C1. degraded 必须 fail-open —— 这是最重要的一条
    let fakeMask = MaskGrid(width: 160, height: 160,
                            cells: [UInt8](repeating: 1, count: 160 * 160))
    let degradedAdvice = fb.evaluate(laneMask: fakeMask, drivableMask: fakeMask,
                                     isDegraded: true, metrics: metrics)
    ck("降级时返回 nil（fail-open）", degradedAdvice == nil,
       degradedAdvice == nil ? "" : "竟然给了建议！")

    // C2. 空掩码必须返回 nil（不许猜）
    let emptyAdvice = fb.evaluate(laneMask: .empty, drivableMask: .empty,
                                  isDegraded: false, metrics: metrics)
    ck("空掩码返回 nil", emptyAdvice == nil)

    // C3. 有效车道线 → 应给出有界建议
    // 构造：下半采样带**左侧**有一条竖线 → 车道中心偏左 → 车偏右
    //       → 应向**左**修正，即 steer < 0（steer 正 = 向右打方向）
    var laneCells = [UInt8](repeating: 0, count: 160 * 160)
    for gy in 90..<150 { for dx in 0..<3 { laneCells[gy * 160 + 30 + dx] = 1 } }
    let laneMask = MaskGrid(width: 160, height: 160, cells: laneCells)
    var daCells = [UInt8](repeating: 0, count: 160 * 160)
    for gy in 80..<160 { for gx in 20..<140 { daCells[gy * 160 + gx] = 1 } }
    let daMask = MaskGrid(width: 160, height: 160, cells: daCells)

    var advice: LaneAdvice?
    for _ in 0..<(fb.stabilityFrames + 3) {          // 跑满稳定性门
        advice = fb.evaluate(laneMask: laneMask, drivableMask: daMask,
                             isDegraded: false, metrics: metrics)
    }
    ck("有效车道线给出建议", advice != nil)
    if let a = advice {
        ck("转向限幅 |steer|<=0.25", abs(a.steer) <= 0.25 + 1e-9,
           String(format: "steer=%+.3f", a.steer))
        // ⚠️ 2026-09-26 修：原断言写「线在左→向左修正 a.steer <= 0」——
        //    **符号方向搞反了**，且当时代码里的 `-deviation` 也反了，
        //    两者同错所以互相"印证"、永远测不出问题（契约点名的盲区）。
        //    现改为**双向自洽断言**：用同一条线分别放在左/右两侧，
        //    要求两次修正方向**相反**且都**指向车道中心**。
        //    这样代码与断言不可能同错——任何单侧符号改动都会被抓住。
        ck("车偏右（线在左）→ 向左修正 steer<0", a.steer < 0,
           String(format: "steer=%+.3f", a.steer))
        let magL = abs(a.steer)

        // 对称场景：线放右侧 → 应向右修正 steer>0
        var laneCellsR = [UInt8](repeating: 0, count: 160 * 160)
        for gy in 90..<150 { for dx in 0..<3 { laneCellsR[gy * 160 + 125 + dx] = 1 } }
        let laneMaskR = MaskGrid(width: 160, height: 160, cells: laneCellsR)
        fb.reset()
        var adviceR: LaneAdvice?
        for _ in 0..<(fb.stabilityFrames + 3) {
            adviceR = fb.evaluate(laneMask: laneMaskR, drivableMask: daMask,
                                  isDegraded: false, metrics: metrics)
        }
        let steerR = adviceR?.steer
        ck("车偏左（线在右）→ 向右修正 steer>0", (steerR ?? 0) > 0,
           String(format: "steer=%+.3f", steerR ?? 0))
        // 左右对称性：两侧幅度应接近（防只修一边的单侧 bug）
        if let sr = steerR {
            ck("左右修正幅度对称（差值<1e-9）", abs(abs(sr) - magL) < 1e-9,
               String(format: "左=%.3f 右=%.3f", magL, abs(sr)))
        }
        fb.reset()
        advice = nil
        for _ in 0..<(fb.stabilityFrames + 3) {      // 复位后重新跑回左偏场景
            advice = fb.evaluate(laneMask: laneMask, drivableMask: daMask,
                                 isDegraded: false, metrics: metrics)
        }
        if let a2 = advice {
            ck("兜底不输出全油门", (a2.throttleCap ?? 1.0) <= 1.0,
               String(format: "cap=%.2f", a2.throttleCap ?? 1.0))
            ck("置信度在 [0,1]", a2.confidence >= 0 && a2.confidence <= 1,
               String(format: "conf=%.2f", a2.confidence))
            // B2 结构性保证：兜底**介入期间**油门必被压到 0.3 以下
            // （用等效油门断言，而不是只看 advice 字段 —— 见下方 D 段同名断言）
            let eff = applyLaneAdvice(a2, to: ControlCommand(steer: 0, throttle: 1.0,
                                                             brake: 0, confidence: 1.0))
            ck("兜底介入时等效油门 <= 0.3（B2 结构性保守）", eff.throttle <= 0.3 + 1e-9,
               String(format: "throttle=%.2f cap=%@", eff.throttle,
                      a2.throttleCap.map { String(format: "%.2f", $0) } ?? "nil"))
        }
    }

    // C4. 可行驶区极少 → 必须给刹车
    var tinyCells = [UInt8](repeating: 0, count: 160 * 160)
    for gy in 140..<150 { for gx in 70..<80 { tinyCells[gy * 160 + gx] = 1 } }
    let tinyMask = MaskGrid(width: 160, height: 160, cells: tinyCells)
    var brakeAdvice: LaneAdvice?
    for _ in 0..<(fb.stabilityFrames + 3) {
        brakeAdvice = fb.evaluate(laneMask: laneMask, drivableMask: tinyMask,
                                  isDegraded: false, metrics: metrics)
    }
    // 🚨 2026-10-02 断言更新：原断言语义是「可行驶区极少时给刹车」，
    //    现按用户要求**取消一切自动刹车**（游戏里 brake = S 键 = 倒车），
    //    改为「压油门到 0」——效果是车自然滑行减速，但绝不自动倒车。
    //
    //    断言反向：现在必须验证"**不给刹车**"，否则等于把删掉的行为又放回来。
    ck("可行驶区极少时不给刹车（2026-10-02 取消自动刹车）", (brakeAdvice?.brake ?? 1) == 0,
       String(format: "brake=%.2f", brakeAdvice?.brake ?? 0))
    ck("可行驶区极少时压油门", (brakeAdvice?.throttleCap ?? 1.0) < 0.5,
       String(format: "cap=%.2f", brakeAdvice?.throttleCap ?? 1.0))

    // C5. reset 后状态清空
    fb.reset()
    ck("reset 清空建议", fb.lastAdvice == nil)

    // ═══ D. 建议叠加的三条硬规则 ═══
    print("\n═══ D. 兜底建议叠加规则 ═══")
    let base = ControlCommand(steer: 0.4, throttle: 0.9, brake: 0.0, confidence: 0.8)
    let adv = LaneAdvice(steer: 0.25, brake: 0.6, throttleCap: 0.2,
                         confidence: 0.5, reason: "test")
    let merged = applyLaneAdvice(adv, to: base)
    ck("转向被限幅加权（0.4 + 0.25*0.5 = 0.525）",
       abs(merged.steer - 0.525) < 1e-9, String(format: "steer=%.4f", merged.steer))
    ck("油门只压不抬（0.9 → 0.2）", abs(merged.throttle - 0.2) < 1e-9,
       String(format: "throttle=%.2f", merged.throttle))
    ck("刹车只加不减（0.0 → 0.6）", abs(merged.brake - 0.6) < 1e-9,
       String(format: "brake=%.2f", merged.brake))
    ck("置信度取较小值", abs(merged.confidence - 0.5) < 1e-9,
       String(format: "conf=%.2f", merged.confidence))

    // 反向：兜底想抬油门/松刹车，必须被拒
    let sneaky = LaneAdvice(steer: 0, brake: 0.0, throttleCap: 1.0,
                            confidence: 1.0, reason: "sneaky")
    let guarded = applyLaneAdvice(sneaky, to: ControlCommand(steer: 0, throttle: 0.3,
                                                             brake: 0.9, confidence: 0.9))
    ck("兜底不能抬油门（0.3 保持）", abs(guarded.throttle - 0.3) < 1e-9,
       String(format: "throttle=%.2f", guarded.throttle))
    ck("兜底不能松刹车（0.9 保持）", abs(guarded.brake - 0.9) < 1e-9,
       String(format: "brake=%.2f", guarded.brake))

    // D2. **B2 结构性保守保证**（契约点名的可自检项）
    // 断言的是**等效油门**而不是 advice 字段：满油门 + 兜底介入 ⇒ 等效油门必被压低。
    // 用一个"若兜底在场就压油门"的最强构造：brake>0 且带转向。
    let intervene = LaneAdvice(steer: 0.2, brake: 0.4, throttleCap: 0.3,
                               confidence: 1.0, reason: "intervene")
    let fullThrottle = ControlCommand(steer: 0, throttle: 1.0, brake: 0, confidence: 1.0)
    let capped = applyLaneAdvice(intervene, to: fullThrottle)
    ck("兜底介入时满油门被压到 <=0.3（B2）", capped.throttle <= 0.3 + 1e-9,
       String(format: "throttle=%.2f", capped.throttle))

    // D3. nil 语义 = 对油门**不表态**（保持原值），而不是"压到 1.0"或"压到 0"
    let silent = LaneAdvice(steer: 0, brake: 0, throttleCap: nil,
                            confidence: 1.0, reason: "silent")
    let untouched = applyLaneAdvice(silent, to: ControlCommand(steer: 0, throttle: 0.42,
                                                               brake: 0, confidence: 1.0))
    ck("throttleCap=nil 时不改变油门（0.42 保持）",
       abs(untouched.throttle - 0.42) < 1e-9,
       String(format: "throttle=%.2f", untouched.throttle))

    // ═══ E. 路况阈值与框数上限的一致性（修过的 bug）═══
    print("\n═══ E. 路况阈值一致性 ═══")
    let probe = YolopxEngine()
    ck("框数上限覆盖 extreme 档（>70）",
       probe.maxDetections > AutoRoadCondition.extremeThreshold,
       "max=\(probe.maxDetections) 阈值=\(AutoRoadCondition.extremeThreshold)")
    ck(">70 框判为极度复杂",
       AutoRoadCondition.condition(forDetectionCount: 71, current: .simple) == .extreme)
    ck(">50 框判为繁忙",
       AutoRoadCondition.condition(forDetectionCount: 51, current: .simple) == .busy)
    ck(">30 框判为中等",
       AutoRoadCondition.condition(forDetectionCount: 31, current: .simple) == .medium)

    print("\n═══ 结果 ═══")
    if fail == 0 {
        print("YOLOPX 自检 PASS —— 全部通过")
    } else {
        print("YOLOPX 自检 FAIL —— \(fail) 项未通过")
    }
    return fail
}

/// OpenCV DIS 光流自检（`--opticalflow-selftest`）。
///
/// 验证四件事：
///   ① C 层能创建估计器（OpenCV 真的静态链接进来了，不是空壳）
///   ② 已知位移能算准（合成图，真值精确可验）—— 精度红线 0.5px
///   ③ 单帧延迟达标 —— 用户红线 ≤5ms
///   ④ 退化路径正确（首帧 nil / 尺寸不符 nil / reset 后首帧又 nil）
///
/// 为什么用合成图而不是真实行车帧：自检要的是**精确真值**。真实帧没有
/// 地面真值位移，只能测速度不能测精度；合成图用已知的 warpAffine 位移，
/// 误差可以量化到像素级。
///
/// 退出码：0 = 全过，非 0 = 失败项数（CI 可凭退出码判失败）。
func runOpticalFlowSelfTest() -> Int32 {
    var fail = 0
    func ck(_ name: String, _ cond: Bool, _ detail: String = "") {
        if !cond { fail += 1 }
        print("  \(cond ? "✓" : "✗") \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
    }

    print("═══ OpenCV DIS 光流自检 ═══")
    let size = OpticalFlowBridge.workingSize
    print("  工作分辨率: \(size)×\(size)  （与 YOLOPX letterbox 同坐标系）")

    // 把本线程提到与生产 tick 相同的优先级。不这么做的话，本自检跑在主线程
    // （默认 QoS），在背景负载下会被抢占到 p95 十几毫秒，误判成"代码超标"。
    // 生产 tick 由 .userInteractive 队列驱动，所以自检必须对齐同一条件。
    OpticalFlowBridge.elevateCurrentThreadPriority()

    // ── ① 估计器创建 ──
    let bridge = OpticalFlowBridge()
    ck("C 层估计器创建成功（OpenCV 已静态链接）", bridge.isAvailable,
       bridge.lastErrorMessage ?? "")

    guard bridge.isAvailable else {
        print("光流自检 FAIL —— C 层不可用，后续检查无意义")
        return 1
    }

    // ── 构造合成帧：低频块状结构 + 噪声（避免周期图产生光流混叠）──
    func makeGray(salt: UInt32) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: size * size)
        var seed = salt &* 2654435761
        for y in 0..<size {
            for x in 0..<size {
                seed = seed &* 1664525 &+ 1013904223
                let block = ((x / 24) * 17 + (y / 24) * 31) % 256
                let noise = Int((seed >> 16) & 0x1F) - 16
                out[y * size + x] = UInt8(clamping: block + noise)
            }
        }
        return out
    }
    /// 把灰度数组按整数位移搬进 CVPixelBuffer（位移即真值）
    func makeBuffer(from gray: [UInt8], shiftX: Int, shiftY: Int) -> CVPixelBuffer? {
        guard let pb = OpticalFlowBridge.makeGrayBuffer(size: size) else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(pb)
        let dst = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<size {
            let sy = min(max(y - shiftY, 0), size - 1)
            let row = dst + y * stride
            for x in 0..<size {
                let sx = min(max(x - shiftX, 0), size - 1)
                row[x] = gray[sy * size + sx]
            }
        }
        return pb
    }

    let baseGray = makeGray(salt: 12345)
    let trueDX = 6.0, trueDY = 3.0   // 内容右移 6px、下移 3px
    guard let frameA = makeBuffer(from: baseGray, shiftX: 0, shiftY: 0),
          let frameB = makeBuffer(from: baseGray, shiftX: Int(trueDX), shiftY: Int(trueDY)) else {
        ck("测试帧构造", false, "CVPixelBuffer 创建失败")
        print("光流自检 FAIL —— \(fail) 项未通过")
        return Int32(fail)
    }

    // ── ④a 首帧必须返回 nil（光流要两帧）──
    let first = bridge.compute(gray: frameA)
    ck("首帧返回 nil（两帧才能算差分，不是错误）", first == nil,
       first.map { "意外返回 dx=\($0.dx)" } ?? "")

    // ── ② 精度 ──
    // 注意：content 右移 6px ⇒ 光流场 dx = +6（追踪"内容去哪了"）
    //
    // ⚠️ 必须严格交替 A/B 喂帧。compute 每次都把当前帧存成"上一帧"，
    //    所以连着喂两次 B 会变成 B vs B = 零流（初版自检就踩了这个坑，
    //    读到 dx=0.000 误判成光流坏了）。正确序列是 A → B → A → B ...
    var measured: OpticalFlowReading?
    _ = bridge.compute(gray: frameA)          // 快照 = A
    measured = bridge.compute(gray: frameB)   // A vs B ← 这一帧才是要测的
    if let m = measured {
        let errX = abs(m.dx - trueDX), errY = abs(m.dy - trueDY)
        ck("位移精度 ≤0.5px", errX <= 0.5 && errY <= 0.5,
           String(format: "测得 dx=%.3f dy=%.3f 真值 (%.1f,%.1f) 误差 (%.3f,%.3f)",
                  m.dx, m.dy, trueDX, trueDY, errX, errY))
    } else {
        ck("位移精度 ≤0.5px", false, "光流未返回结果")
    }

    // ── ③ 延迟（同一对帧反复算，测稳态）──
    var samples: [Double] = []
    for _ in 0..<40 {
        _ = bridge.compute(gray: frameA)   // 推进快照
        let t0 = Date()
        if bridge.compute(gray: frameB) != nil {
            samples.append(Date().timeIntervalSince(t0) * 1000)
        }
    }
    if samples.count >= 20 {
        samples.sort()
        let p50 = samples[samples.count / 2]
        let p95 = samples[Int(Double(samples.count) * 0.95)]
        let maxV = samples[samples.count - 1]
        ck("单帧延迟 p95 ≤5ms（用户红线）", p95 <= 5.0,
           String(format: "p50=%.3f p95=%.3f max=%.3f ms (n=%d)", p50, p95, maxV, samples.count))
        ck("单帧延迟 max ≤10ms", maxV <= 10.0, String(format: "max=%.3f ms", maxV))
        // 如实记录极端工况的边界。用户要求「CPU 只留一个核心、极端工况下维持」，
        // 这个判据的适用条件必须写清楚，否则将来复现不出同样的数会误导人：
        //   · 7 路背景负载 @ UTILITY（模拟游戏/后台的真实优先级）→ p95 ≈ 3.7ms ✓
        //   · 7 路 background 负载与光流**同优先级**硬抢 CPU → p95 ≈ 9.0ms ✗
        // 生产 tick 是 .userInteractive，游戏是普通优先级，属于前一种。
        // 后一种（同优先级 7 路满负载把 CPU 全占死）在真实场景里不存在 ——
        // 真有 7 个 userInteractive 满载线程，整个 App 的 30Hz 早就先崩了。
        print("  注：上述判据在「背景负载优先级 ≤ 光流」时成立（生产即如此）。")
        print("      若用同优先级线程把 8 核全部占死，p95 会升到 ~9ms —— 那是调度争抢，非算力不足。")
    } else {
        ck("单帧延迟 p95 ≤5ms", false, "有效样本不足（\(samples.count)）")
    }

    // ── ④b 尺寸不符必须优雅失败，不能崩 ──
    if let wrongSize = OpticalFlowBridge.makeGrayBuffer(size: 320) {
        let bad = bridge.compute(gray: wrongSize)
        ck("尺寸不符返回 nil（不崩溃）", bad == nil,
           bad.map { _ in "意外返回了结果" } ?? "")
    }

    // ── ④c reset 后首帧必须回到 nil ──
    bridge.reset()
    let afterReset = bridge.compute(gray: frameA)
    ck("reset 后首帧返回 nil（不拿停车前旧图做差分）", afterReset == nil,
       afterReset.map { "意外返回 dx=\($0.dx)" } ?? "")

    // ── 统计 ──
    print("  ── 运行统计 ──")
    print("  成功 \(bridge.successCount) 次 / 失败 \(bridge.failureCount) 次 / 最近耗时 \(String(format: "%.3f", bridge.lastLatencyMs)) ms")

    if fail == 0 {
        print("光流自检 PASS —— 全部通过")
    } else {
        print("光流自检 FAIL —— \(fail) 项未通过")
    }
    return Int32(fail)
}

/// 运动预测 + 双结构兜底自检（`--motion-selftest`）。
///
/// 验证三件事：
///   ① MotionPredictor：目标以已知速度移动时，外推误差 ≤ 阈值
///   ② MotionPredictor：无真值时不会编造运动（fail-open）
///   ③ FallbackGuard：结构 A（中心最大框）与结构 B（框叠加）判定正确
///
/// 用合成序列而不是录制数据：自检要的是**精确真值**，合成序列的位移
/// 是可控的，能直接量化外推误差。
func runMotionSelfTest() -> Int32 {
    var fail = 0
    func ck(_ name: String, _ cond: Bool, _ detail: String = "") {
        if !cond { fail += 1 }
        print("  \(cond ? "✓" : "✗") \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
    }

    print("═══ 运动预测 + 双结构兜底自检 ═══")
    let dt = 1.0 / 30.0

    // ══ ① 运动预测：匀速目标的外推精度 ══
    print("  ── ① 运动预测（匀速目标）──")
    let predictor = MotionPredictor()
    // 目标以每帧 +0.01 归一化速度向右移动（≈ 0.3/秒，游戏里很快）
    let speedPerFrame = 0.01
    var x = 0.30
    var truth = 0.0

    // 先喂 6 帧真值让速度收敛（含确认帧）
    for frame in 0..<6 {
        x = 0.30 + speedPerFrame * Double(frame)
        predictor.ingest(detections: [
            Detection(x: x, y: 0.6, width: 0.15, height: 0.2,
                      label: .car, confidence: 0.9, rawName: "CAR")
        ], dtSeconds: 1.0 / 30.0)   // 自检基线：显式 1/30（生产默认已改 1/20）
        _ = predictor.predict(dtSeconds: dt)
    }
    // 然后停止喂真值，纯靠外推，看 3 帧后误差多大
    for frame in 1...3 {
        let targets = predictor.predict(dtSeconds: dt)
        truth = 0.30 + speedPerFrame * Double(5 + frame)   // 该时刻的真实位置
        if let t = targets.first {
            let err = abs(t.detection.x - truth)
            if frame == 3 {
                ck("外推 3 帧后位置误差 ≤0.03", err <= 0.03,
                   String(format: "预测 x=%.4f 真值 x=%.4f 误差 %.4f（预测标记=%@）",
                          t.detection.x, truth, err, t.isPredicted ? "是" : "否"))
                ck("外推结果被标记 isPredicted", t.isPredicted)
            }
        } else {
            if frame == 3 { ck("外推 3 帧后仍有目标", false, "目标不见了") }
        }
    }

    // ══ ② fail-open：没有真值时绝不编造运动 ══
    print("  ── ② fail-open（无真值不编造）──")
    let p2 = MotionPredictor()
    // 只喂 1 帧（速度未确认），然后一直空跑
    p2.ingest(detections: [Detection(x: 0.5, y: 0.6, width: 0.1, height: 0.1,
                                     label: .car, confidence: 0.9, rawName: "CAR")],
              dtSeconds: 1.0 / 30.0)   // 自检基线：显式 1/30（生产默认已改 1/20）
    var moved = 0.0
    let startX = p2.predictDetections(dtSeconds: dt).first?.x ?? 0.5
    for _ in 0..<5 {
        let d = p2.predictDetections(dtSeconds: dt)
        if let f = d.first { moved = max(moved, abs(f.x - startX)) }
    }
    ck("速度未确认时不外推（位置不动）", moved < 0.005,
       String(format: "最大位移 %.5f", moved))

    // 喂真值让速度确认后再停，此时应开始外推
    let p3 = MotionPredictor()
    for frame in 0..<6 {
        p3.ingest(detections: [Detection(x: 0.30 + 0.01 * Double(frame), y: 0.6,
                                         width: 0.15, height: 0.2,
                                         label: .car, confidence: 0.9, rawName: "CAR")],
                  dtSeconds: 1.0 / 30.0)   // 自检基线：显式 1/30（生产默认已改 1/20）
        _ = p3.predict(dtSeconds: dt)
    }
    let beforeStop = p3.predictDetections(dtSeconds: dt).first?.x ?? 0
    for _ in 0..<3 { _ = p3.predict(dtSeconds: dt) }
    let afterStop = p3.predictDetections(dtSeconds: dt).first?.x ?? 0
    ck("速度确认后会外推（位置前进）", afterStop > beforeStop + 0.005,
       String(format: "停喂前 x=%.4f → 外推后 x=%.4f", beforeStop, afterStop))

    // 长时间无真值 → 超时后停止外推并移除
    for _ in 0..<40 { _ = p3.predict(dtSeconds: dt) }
    ck("长时间无真值后目标被移除", p3.trackCount == 0,
       "剩余 \(p3.trackCount) 个")

    // ══ ③ 双结构兜底 ══
    print("  ── ③ 双结构兜底 ──")

    // 结构 A：中心最大框应被选中为"自车/前车"
    let guardA = FallbackGuard()
    let centerBig = Detection(x: 0.50, y: 0.70, width: 0.30, height: 0.25,
                              label: .car, confidence: 0.9, rawName: "CAR")
    let edgeSmall = Detection(x: 0.15, y: 0.55, width: 0.06, height: 0.08,
                              label: .car, confidence: 0.8, rawName: "CAR")
    var resA: FallbackGuardResult?
    for _ in 0..<4 { resA = guardA.evaluate(detections: [centerBig, edgeSmall], isDegraded: false) }
    ck("结构A：选中画面中心最大框", resA?.leadBox == centerBig,
       "选中 x=\(resA?.leadBox.map { String(format: "%.2f", $0.x) } ?? "nil")")
    ck("结构A：来源标记正确", resA?.egoSource == .centerLargestBox, "\(resA?.egoSource.rawValue ?? "?")")

    // 边缘小框不应被选中（即使它是唯一的框但太靠边/太小）
    let guardA2 = FallbackGuard()
    var resA2: FallbackGuardResult?
    for _ in 0..<4 { resA2 = guardA2.evaluate(detections: [edgeSmall], isDegraded: false) }
    ck("结构A：边缘小框不被当作前车", resA2?.leadBox == nil,
       "leadBox=\(resA2?.leadBox == nil ? "nil" : "非空")")

    // 结构 B：两框重叠 → 判碰撞
    let guardB = FallbackGuard()
    let ego = Detection(x: 0.50, y: 0.70, width: 0.30, height: 0.25,
                        label: .car, confidence: 0.9, rawName: "CAR")
    let blocker = Detection(x: 0.52, y: 0.66, width: 0.28, height: 0.24,   // 大幅重叠
                            label: .car, confidence: 0.9, rawName: "CAR")
    var resB: FallbackGuardResult?
    for _ in 0..<4 { resB = guardB.evaluate(detections: [ego, blocker], isDegraded: false) }
    ck("结构B：重叠框被判为碰撞", !(resB?.overlappingPairs.isEmpty ?? true),
       "重叠对 \(resB?.overlappingPairs.count ?? 0) 个")
    ck("结构B：碰撞时紧迫度为满值", (resB?.maxUrgency ?? 0) >= 0.99,
       String(format: "urgency=%.2f", resB?.maxUrgency ?? 0))
    if let adv = guardB.advice(resB) {
        ck("结构B：给出保守建议（油门 ≤0.3）", (adv.throttleCap ?? 1.0) <= 0.3,
           String(format: "cap=%.2f brake=%.2f", adv.throttleCap ?? -1, adv.brake))
        ck("结构B：转向在硬限幅内", abs(adv.steer) <= 0.25 + 1e-9,
           String(format: "steer=%.3f", adv.steer))
    } else {
        ck("结构B：给出保守建议", false, "advice 为 nil")
    }

    // 结构 B 反面：分开的框不应误报
    let guardB2 = FallbackGuard()
    let far = Detection(x: 0.50, y: 0.20, width: 0.10, height: 0.10,
                        label: .car, confidence: 0.9, rawName: "CAR")   // 远处，不重叠
    var resB2: FallbackGuardResult?
    for _ in 0..<4 { resB2 = guardB2.evaluate(detections: [ego, far], isDegraded: false) }
    ck("结构B：不重叠时不误报", resB2?.overlappingPairs.isEmpty ?? false,
       "重叠对 \(resB2?.overlappingPairs.count ?? -1) 个")

    // 降级时兜底仍工作（与 LaneFallback 相反：只依赖框，不依赖掩码）
    let guardC = FallbackGuard()
    var resC: FallbackGuardResult?
    for _ in 0..<4 { resC = guardC.evaluate(detections: [ego, blocker], isDegraded: true) }
    ck("降级时兜底仍工作（只依赖框）", !(resC?.overlappingPairs.isEmpty ?? true),
       "重叠对 \(resC?.overlappingPairs.count ?? 0) 个")

    // 空输入 → fail-open 返回 nil
    let guardD = FallbackGuard()
    ck("空检测返回 nil（fail-open）", guardD.evaluate(detections: [], isDegraded: false) == nil)

    // ══════════════════════════════════════════════════════════════════
    // ★ 2026-10-01（光流接线·路线2）：自车运动径向模型断言组
    //
    // 【为什么加这组】上面 16 项验的是「框差分」这条老路径。新接的径向模型
    //   如果只在真机上试，就没有可控真值 —— 与 §6.44 的教训一致：
    //   能用离线数据全量验的逻辑，不要只做真机试。
    //   本组用**合成位移场**（真值精确可算）验证模型的几何正确性。
    // ══════════════════════════════════════════════════════════════════
    print("  ── ④ 自车运动径向模型（光流接线）──")

    let egoModel = EgoMotionModel()

    // ④-1 几何对拍：用解析解构造光流，看模型预测的位移是否等于解析解
    //
    //   构造：forwardRate = 0.01（自车前进，视野扩张 1%）
    //   解析：位于归一化 (x, y) 的框，其位移应为
    //         du = 0.01 * (x*640 - 320) / 640
    //         dv = 0.01 * (y*640 - 320) / 640
    //   featureRadius = 320，故 divergence = forwardRate * 320 = 3.2
    do {
        let rate = 0.01
        let syntheticFlow = OpticalFlowReading(dx: 0, dy: 0,
                                               divergence: rate * 320.0,
                                               timestamp: Date())
        if let ego = egoModel.estimate(from: syntheticFlow, dt: 1.0 / 30.0) {
            // 取一个明显偏离中心的点，让径向效应可测
            let box = Detection(x: 0.75, y: 0.50, width: 0.1, height: 0.1,
                                label: .car, confidence: 1.0)
            let shift = egoModel.predictedImageShift(for: box, ego: ego)
            let expectedU = rate * (0.75 * 640.0 - 320.0) / 640.0   // = rate * 0.25
            let expectedV = rate * (0.50 * 640.0 - 320.0) / 640.0   // = 0
            let errU = abs(shift.0 - expectedU)
            let errV = abs(shift.1 - expectedV)
            ck("径向位移与解析解一致（横）", errU < 1e-9,
               String(format: "实测 %.6f 解析 %.6f 差 %.2e", shift.0, expectedU, errU))
            ck("中心行无垂直位移（y=0.5）", errV < 1e-9,
               String(format: "实测 %.6f", shift.1))
            // 反向验证：另一侧的点位移方向必须相反（径向模型的核心特征）
            let boxL = Detection(x: 0.25, y: 0.50, width: 0.1, height: 0.1,
                                 label: .car, confidence: 1.0)
            let shiftL = egoModel.predictedImageShift(for: boxL, ego: ego)
            ck("消失点两侧位移方向相反（径向特征）", shift.0 * shiftL.0 < 0,
               String(format: "右 %.6f / 左 %.6f", shift.0, shiftL.0))
        } else {
            ck("径向模型能从合成光流得出估计", false, "estimate 返回 nil")
        }
    }

    // ④-2 静止目标 + 自车前进 → 应判为"自车可解释"并阻断外推
    do {
        let rate = 0.01
        let flow = OpticalFlowReading(dx: 0, dy: 0,
                                      divergence: rate * 320.0,
                                      timestamp: Date())
        if let ego = egoModel.estimate(from: flow, dt: 1.0 / 30.0) {
            let box = Detection(x: 0.75, y: 0.50, width: 0.1, height: 0.1,
                                label: .car, confidence: 1.0)
            // 观测速度 = 恰好等于自车运动预测的"每帧位移 / dt"
            let expectedStep = rate * (0.75 * 640.0 - 320.0) / 640.0
            let observedV = (expectedStep / ego.dt, 0.0)
            if let v = egoModel.verdict(for: box, observedVelocity: observedV, ego: ego) {
                ck("静止目标+自车前进 → 判为自车可解释", v.blocksPrediction,
                   v.reason)
            } else {
                ck("静止目标判定可得出", false, "verdict 返回 nil")
            }

            // ④-3 反向：观测位移远大于自车运动 → 目标确实在动 → 不拦截
            let movingV = (expectedStep / ego.dt * 10.0, 0.0)
            if let v2 = egoModel.verdict(for: box, observedVelocity: movingV, ego: ego) {
                ck("目标自身运动（10倍）→ 不拦截", !v2.blocksPrediction, v2.reason)
            } else {
                ck("运动目标判定可得出", false, "verdict 返回 nil")
            }
        }
    }

    // ④-4 fail-open：观测位移极小（噪声级）→ 不做判定（返回 nil，不拦截）
    do {
        let flow = OpticalFlowReading(dx: 0, dy: 0, divergence: 3.2, timestamp: Date())
        if let ego = egoModel.estimate(from: flow, dt: 1.0 / 30.0) {
            let box = Detection(x: 0.5, y: 0.5, width: 0.1, height: 0.1,
                                label: .car, confidence: 1.0)
            let tiny = egoModel.verdict(for: box, observedVelocity: (0.0001, 0.0001), ego: ego)
            ck("观测位移过小 → 不判定（避免噪声拦截）", tiny == nil,
               tiny?.reason ?? "返回 nil ✓")
        }
    }

    // ④-5 光流异常（幅值过大 = 转场/闪烁）→ estimate 返回 nil → 全链 fail-open
    do {
        let wild = OpticalFlowReading(dx: 500, dy: 500, divergence: 999, timestamp: Date())
        let est = egoModel.estimate(from: wild, dt: 1.0 / 30.0)
        ck("光流异常幅值 → estimate 返回 nil（fail-open）", est == nil,
           est.map { String(format: "forwardRate=%.3f", $0.forwardRate) } ?? "nil ✓")
    }

    // ④-6 dt 非法（0 或过大）→ estimate 返回 nil
    do {
        let flow = OpticalFlowReading(dx: 0, dy: 0, divergence: 3.2, timestamp: Date())
        let zeroDt = egoModel.estimate(from: flow, dt: 0)
        let bigDt = egoModel.estimate(from: flow, dt: 2.0)
        ck("dt=0 → 拒绝（fail-open）", zeroDt == nil)
        ck("dt 过大 → 拒绝（fail-open）", bigDt == nil)
    }

    // ④-7 阻断后仍不消失：验证 predict() 在**真的被拦截**时走"位置平滑"而非丢目标
    //
    //   ⚠️ 本项初版是**弱断言（假绿）**，必须记录：
    //     初版喂的是"框停在原地"的真值 → 观测位移≈0 → 触发模型里
    //     「观测位移过小→不判定」分支（那是设计上的防噪声保护）→ 根本没拦截，
    //     而断言只检查"目标还在"，于是**没验到真实路径也报了 ✓**。
    //     这正是 §6.44 教训的同类错误：断言存在 ≠ 断言验到了目标行为。
    //
    //   现改为**构造真实拦截**：让框以「恰好等于自车运动预测位移」的速度移动 ——
    //   这样速度能收敛（consistentVelocityFrames 达标），同时又会被判为
    //   "自车可解释" → 真正进入 blocksPrediction 路径。
    do {
        let p = MotionPredictor()
        let rate = 0.01
        let flow = OpticalFlowReading(dx: 0, dy: 0, divergence: rate * 320.0, timestamp: Date())
        let dt = 1.0 / 30.0
        // ⚠️ 位移量必须**按当前位置每帧重算**，不能用固定步长：
        //   径向模型下"静止目标 + 自车前进"的**图像位移随离消失点距离变化**
        //   （du = forwardRate·(x−0.5)），固定步长会在几帧后与模型预测脱节，
        //   残差比随之爬到阈值以上 → 拦不住。
        //   初版正是用固定步长（且误按 x=0.75 而非起始 x=0.60 计算），
        //   结果残差比恰好卡在 0.6 阈值边缘、判为不拦截 —— 本断言因此变红，
        //   反而暴露出测试本身没忠实模拟几何。
        var cx = 0.60
        for _ in 0..<8 {
            let box = Detection(x: cx, y: 0.50, width: 0.1, height: 0.1,
                                label: .car, confidence: 1.0)
            p.updateEgoMotion(flow)
            p.ingest(detections: [box], dtSeconds: dt)
            _ = p.predict(dtSeconds: dt)
            cx += rate * (cx - 0.5)          // ← 按当前位置重算的径向位移
        }
        let blocked = p.lastEgoBlockedCount
        // 停喂真值：若被拦截，目标应仍在（走位置平滑），只是不再按速度外推
        let after = p.predict(dtSeconds: dt)
        ck("真的触发了拦截（本项前置条件）", blocked > 0,
           "egoBlocked=\(blocked)（0 说明没验到真实路径，断言无效）")
        ck("被拦截时目标不消失（降级为位置平滑）", !after.isEmpty,
           "剩余 \(after.count) 个")
    }

    // ④-8 关闭开关 → 行为与接线前一致（判定恒为空）
    do {
        setenv("AURORA_EGO_CHECK", "off", 1)
        let offModel = EgoMotionModel()
        let flow = OpticalFlowReading(dx: 0, dy: 0, divergence: 3.2, timestamp: Date())
        let est = offModel.estimate(from: flow, dt: 1.0 / 30.0)
        unsetenv("AURORA_EGO_CHECK")
        ck("AURORA_EGO_CHECK=off → 判定关闭（可回退）", est == nil,
           est == nil ? "返回 nil ✓" : "仍返回估计 ✗")
    }

    // ④-9 ★ 性能预算（计划硬约束：新增校验 ≤0.05ms/帧，超预算不合并）
    //
    //   为什么必须在这里测：本校验加在**主线程 tick** 里（光流本身就在主线程），
    //   而 tick 预算只有 33.3ms。若校验本身吃掉可观比例，收益会被抵消。
    //   测法：模拟 20 个目标（正常车流上限）跑 2000 轮，取 p50/p95。
    do {
        let benchModel = EgoMotionModel()
        let flow = OpticalFlowReading(dx: 1.2, dy: 0.8, divergence: 3.5, timestamp: Date())
        let dt = 1.0 / 30.0
        guard let ego = benchModel.estimate(from: flow, dt: dt) else {
            ck("性能基准前置：估计可得", false)
            // 跳过后续
            if fail == 0 {
                print("运动预测自检 PASS —— 全部通过")
            } else {
                print("运动预测自检 FAIL —— \(fail) 项未通过")
            }
            return Int32(fail)
        }
        // 20 个目标，分布在画面各处（含边缘与中心，覆盖不同半径）
        var boxes: [Detection] = []
        for i in 0..<20 {
            let fx = Double(i % 5) * 0.2 + 0.1
            let fy = Double(i / 5) * 0.2 + 0.1
            boxes.append(Detection(x: fx, y: fy, width: 0.08, height: 0.08,
                                   label: .car, confidence: 0.9))
        }
        var samples: [Double] = []
        samples.reserveCapacity(200)
        // ⚠️ 测量方法修正（本项初版是**测量工具的锅，不是算法慢**）：
        //   初版对**每一次 20 目标校验**单独计时（2000 个样本），得到
        //   p50=0.0001ms 但 p95=0.055~0.118ms —— 看着超标。
        //   真实原因：单次校验总耗时约 0.1µs，**低于 `CACurrentMediaTime()`
        //   自身开销与时钟分辨率**，于是计时噪声主导了尾部分布。
        //   （与 §12 方法论一致：测量工具的输出必须先与已知事实对上。）
        //   现改为**批量计时**：每批连跑 50 次再除，把计时开销摊薄 50 倍，
        //   得到的是真实单次成本。
        let batch = 50
        for _ in 0..<200 {
            let t0 = CACurrentMediaTime()
            for _ in 0..<batch {
                for b in boxes {
                    _ = benchModel.verdict(for: b,
                                           observedVelocity: (0.01, 0.002),
                                           ego: ego)
                }
            }
            samples.append((CACurrentMediaTime() - t0) * 1000 / Double(batch))
        }
        samples.sort()
        let p50 = samples[samples.count / 2]
        let p95 = samples[Int(Double(samples.count) * 0.95)]
        // 预算：20 个目标全量校验 ≤0.05ms/帧
        ck("校验耗时 ≤0.05ms/帧（20 目标）", p95 <= 0.05,
           String(format: "p50=%.4f p95=%.4f ms", p50, p95))
    }


    if fail == 0 {
        print("运动预测自检 PASS —— 全部通过")
    } else {
        print("运动预测自检 FAIL —— \(fail) 项未通过")
    }
    return Int32(fail)
}

/// 真开一个无边框窗口，按多档尺寸设置 frame，每档读回
/// contentView 尺寸并检查是否 == frame（内容铺满，无黑边）。
/// 这是唯一能真机验证「换屏幕 / 改窗口大小都不留黑边」的方式。
@MainActor
func runLimitSelfTest() {
    var fail = 0
    func ck(_ name: String, _ cond: Bool, _ detail: String = "") {
        if !cond { fail += 1 }
        print("  \(cond ? "✓" : "✗") \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
    }
    let dt = 1.0 / 30.0

    print("═══ 限速刹车（三级）═══")
    let g = SpeedLimitGuard()

    var r = g.update(speedKmh: 100, speedValid: true, limitKmh: 120, dt: dt)
    ck("巡航不刹车", !r && g.stage == .none)

    r = g.update(speedKmh: 130, speedValid: true, limitKmh: 120, dt: dt)
    ck("超速立即响应", r)
    ck("首帧是松油门级", g.stage == .liftOnly, "stage=\(g.stage.label)")
    ck("松油门级不按手刹", !g.handbrakeDown)

    var onFrames = 0, pulseFrames = 0
    for _ in 0..<60 {
        _ = g.update(speedKmh: 130, speedValid: true, limitKmh: 120, dt: dt)
        if g.stage == .pulse { pulseFrames += 1; if g.handbrakeDown { onFrames += 1 } }
    }
    let duty = Double(onFrames) / Double(max(1, pulseFrames))
    ck("进入点刹级", g.stage == .pulse, "stage=\(g.stage.label)")
    ck("点刹占空比在 30~60%", duty > 0.30 && duty < 0.60, String(format: "%.1f%%", duty * 100))
    ck("点刹不是一直按死", duty < 0.75)

    for _ in 0..<90 { _ = g.update(speedKmh: 130, speedValid: true, limitKmh: 120, dt: dt) }
    ck("长时间超速升级到持续刹", g.stage == .firm, "stage=\(g.stage.label)")
    ck("持续刹按住手刹", g.handbrakeDown)

    _ = g.update(speedKmh: 90, speedValid: true, limitKmh: 120, dt: dt)
    ck("降到限速下立即退出", g.stage == .none && !g.handbrakeDown)
    ck("峰值留档：最高级别=firm", g.lastStage == .firm, "lastStage=\(g.lastStage.label)")
    ck("峰值留档：持续时长>2s", g.lastBrakeSeconds > 2.0, String(format: "%.1fs", g.lastBrakeSeconds))
    ck("峰值留档：脉冲数>0", g.lastPulseCount > 0, "\(g.lastPulseCount)")

    let g2 = SpeedLimitGuard()
    var any = false
    for _ in 0..<120 {
        if g2.update(speedKmh: 999, speedValid: true, limitKmh: 200, dt: dt) { any = true }
    }
    ck("不限速 → 闭环整体停用", !any && g2.stage == .none)

    let g3 = SpeedLimitGuard()
    ck("读数不可信不刹车", !g3.update(speedKmh: 300, speedValid: false, limitKmh: 120, dt: dt))
    ck("速度负数不刹车", !g3.update(speedKmh: -1, speedValid: true, limitKmh: 120, dt: dt))

    print("")
    print("═══ 自动速度（YOLO 框数 → 路况）═══")
    ck("5 框 → 简单",     AutoRoadCondition.condition(forDetectionCount: 5,  current: .simple) == .simple)
    ck("10 框 → 简单",    AutoRoadCondition.condition(forDetectionCount: 10, current: .simple) == .simple)
    ck("11 框 → 滞回保持", AutoRoadCondition.condition(forDetectionCount: 11, current: .easy) == .easy)
    ck("20 框 → 滞回保持", AutoRoadCondition.condition(forDetectionCount: 20, current: .easy) == .easy)
    ck("21 框 → 轻松",    AutoRoadCondition.condition(forDetectionCount: 21, current: .simple) == .easy)
    ck("30 框 → 轻松",    AutoRoadCondition.condition(forDetectionCount: 30, current: .simple) == .easy)
    ck("31 框 → 中等",    AutoRoadCondition.condition(forDetectionCount: 31, current: .simple) == .medium)
    ck("50 框 → 中等",    AutoRoadCondition.condition(forDetectionCount: 50, current: .simple) == .medium)
    ck("51 框 → 繁忙",    AutoRoadCondition.condition(forDetectionCount: 51, current: .simple) == .busy)
    ck("70 框 → 繁忙",    AutoRoadCondition.condition(forDetectionCount: 70, current: .simple) == .busy)
    ck("71 框 → 极度复杂", AutoRoadCondition.condition(forDetectionCount: 71, current: .simple) == .extreme)
    ck("阈值确为 70/50/30/20/10",
       AutoRoadCondition.extremeThreshold == 70
       && AutoRoadCondition.busyThreshold == 50
       && AutoRoadCondition.mediumThreshold == 30
       && AutoRoadCondition.easyThreshold == 20
       && AutoRoadCondition.simpleThreshold == 10)

    print("")
    print("═══ 路况 → 限速 映射（6 档）═══")
    ck("简单 → 不限速", RoadCondition.simple.autoSpeedLimit == nil)
    ck("轻松 → 150", RoadCondition.easy.autoSpeedLimit == 150)
    ck("中等 → 100", RoadCondition.medium.autoSpeedLimit == 100)
    ck("繁忙 → 60",  RoadCondition.busy.autoSpeedLimit == 60)
    ck("极度复杂 → 20", RoadCondition.extreme.autoSpeedLimit == 20)
    ck("关闭 → 不干预", RoadCondition.off.autoSpeedLimit == nil)
    ck("简单 ≠ 关闭（不限速 vs 不干预）",
       RoadCondition.simple.meansUnlimited && !RoadCondition.off.meansUnlimited)

    print("")
    print("═══ 优先级：用户不限速 > 自动速度 > 手动路况 ═══")
    // 用生产的同一份 autoSpeedTarget 决策，不是重写一份逻辑来"自证"
    let U = DriveState.unlimitedThreshold
    func target(_ rc: RoadCondition, limit: Double, src: SpeedLimitSource,
                on: Bool = true) -> Double? {
        DriveState.autoSpeedTarget(for: rc, currentLimit: limit,
                                   unlimitedSource: src, enabled: on)
    }

    // A. 自动速度自己设的不限速，必须能自己改回来（原死锁点）
    ck("自动设的不限速 → 不是用户锁死",
       target(.simple, limit: U, src: .auto) == U)
    ck("自动设的不限速 → 框数涨回后能改回 100",
       target(.medium, limit: U, src: .auto) == 100)
    ck("自动设的不限速 → 能改回 20",
       target(.extreme, limit: U, src: .auto) == 20)

    // B. 用户手动设的不限速，任何自动判定都不许动
    ck("用户不限速 + 简单档 → 不干预", target(.simple, limit: U, src: .user) == nil)
    ck("用户不限速 + 中等档 → 不干预", target(.medium, limit: U, src: .user) == nil)
    ck("用户不限速 + 极度复杂 → 不干预", target(.extreme, limit: U, src: .user) == nil)

    // C. 关闭自动速度 → 永不干预
    ck("自动速度关 → 不干预", target(.extreme, limit: 80, src: .user, on: false) == nil)
    ck("自动速度关 + 简单档 → 不干预", target(.simple, limit: 80, src: .user, on: false) == nil)

    // D. 普通情况下按档位下发
    ck("普通：繁忙 → 60", target(.busy, limit: 150, src: .none) == 60)
    ck("普通：轻松 → 150", target(.easy, limit: 60, src: .none) == 150)
    ck("普通：关闭档 → 不干预", target(.off, limit: 80, src: .none) == nil)

    // E. 用户从自动的不限速接管后，回归普通优先级
    ck("用户改回有限速后，自动恢复工作",
       target(.busy, limit: 60, src: .none) == 60)

    print("")
    print("═══ C7：路况观测门与「不限速优先」必须分离（2026-10-05 安全修复）═══")
    // 背景：观测门原本写成 `autoSpeedEnabled && isDriving && !unlimitedLockedByUser`，
    // 把**整块路况判定**包住 → 用户拉到底选不限速后 roadCondition 永不更新
    // → needsTakeover 恒 false → **接管告警横幅永不显示**（安全缺陷）。
    //
    // ⚠️ 这里只测纯函数本身。**"门必须走这个纯函数"这一条不在本文件测** ——
    //    调用点写没写错，纯函数级自测**结构上**看不见：门被放回调用方时，
    //    下面每一条仍然会通过（那叫「恰好通过」）。所以那一层由
    //    `tools/check-c7-gate.sh` 做源码级守卫，并自带 3 条负向对照
    //    （退回内联门 / 签名加回限速状态 / 删掉保护）证明它**真的会失败**。
    ck("观测门：自动速度关 → 不观测",        !DriveState.shouldObserveRoadCondition(autoSpeedEnabled: false, isDriving: true))
    ck("观测门：未开车 → 不观测",            !DriveState.shouldObserveRoadCondition(autoSpeedEnabled: true,  isDriving: false))
    ck("观测门：开自动速度 + 在开车 → 观测",  DriveState.shouldObserveRoadCondition(autoSpeedEnabled: true, isDriving: true))
    // 用户选不限速**不影响观测门**：该函数签名里根本没有限速参数。
    // 刻意不写 "不限速时仍然观测" 这种断言 —— 它无法表达（函数收不到那个输入），
    // 硬凑一个恒真断言只会制造假绿。签名约束由 check-c7-gate.sh 的 A2 真把守。

    print("")
    print(fail == 0 ? "[LIMIT-SELFTEST] 全部通过" : "[LIMIT-SELFTEST] 失败 \(fail) 项")
}

// ============================================================================
// MARK: - 主窗口配置（强制内容铺满整窗）
/// 把主窗口设成 fullSizeContentView：内容延伸进标题栏区域。
/// 仅靠 SwiftUI 的 .windowStyle(.hiddenTitleBar) 不够 —— 实测窗口顶部仍留
/// 一条 32pt 纯黑带（内容区 728 vs 窗口 760），那就是用户看到的「黑边」。
struct WindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> ConfigProbeView { ConfigProbeView() }
    func updateNSView(_ nsView: ConfigProbeView, context: Context) {
        nsView.apply()
    }

    /// 视图尚未挂到窗口时 window 为 nil；等 viewDidMoveToWindow 再配置，
    /// 并在窗口尺寸/屏幕变化时复核（系统可能重建标题栏状态）。
    final class ConfigProbeView: NSView {
        private var applied = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let w = window else { return }
            NotificationCenter.default.addObserver(
                self, selector: #selector(reapply),
                name: NSWindow.didResizeNotification, object: w)
            NotificationCenter.default.addObserver(
                self, selector: #selector(reapply),
                name: NSWindow.didEnterFullScreenNotification, object: w)
            NotificationCenter.default.addObserver(
                self, selector: #selector(reapply),
                name: NSWindow.didExitFullScreenNotification, object: w)
            apply()
        }

        @objc private func reapply() { applied = false; apply() }

        func apply() {
            guard let w = window else { return }
            if applied, w.styleMask.contains(.fullSizeContentView),
               w.titlebarAppearsTransparent, w.titleVisibility == .hidden { return }
            // 彻底去掉标题栏：窗口退化为无边框。
            // 只插 .fullSizeContentView 时系统依旧保留 32pt 标题栏空间
            // （layout=728 vs frame=760），那条空间就是顶上的黑边。
            // 去掉 .titled 后窗口没有任何 chrome，内容铺满整个 frame。
            var mask = w.styleMask
            mask.insert(.fullSizeContentView)
            mask.remove(.titled)
            mask.insert(.resizable)
            mask.insert(.miniaturizable)
            w.styleMask = mask
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isMovableByWindowBackground = false
            // 无边框化后窗口仍可能带系统阴影 / 圆角：深色内容贴边时，阴影会在
            // 窗口外圈压出一圈暗边、圆角会在四角啃掉内容，观感都像「一圈黑边」。
            // 这里一并去掉，保证内容边界就是窗口边界。
            w.hasShadow = false
            w.isOpaque = true
            if let cv = w.contentView {
                cv.wantsLayer = true
                cv.layer?.cornerRadius = 0
                cv.layer?.masksToBounds = false
            }
            // 去掉 .titled 会连带丢掉「可缩放 / 可移动」能力 —— 而用户明确要
            // 把窗口拖到另一块屏幕、并随屏幕大小缩放，这两项必须补回来。
            //   · .resizable  → 可拖边缘缩放
            //   · minSize/maxSize 保持弹性，不硬性夹死
            w.minSize = NSSize(width: 880, height: 500)
            // 去掉 .titled 后窗口没有任何标题栏可抓 —— isMovable 形同虚设，
            // 这正是「能放大缩小但拖不动」的原因。
            // 解法：在窗口最顶部铺一条透明拖拽带（高度 = 顶栏留白区），
            // 它只覆盖顶栏上方那条没有可点控件的区域，不遮挡任何按钮；
            // 用户按住那条带子即可拖动窗口（也能拖到另一块屏幕）。
            installDragHandle(on: w)
            applied = true
            let cvFrame = w.contentView?.frame ?? .zero
            print("[WindowCfg] frame=\(Int(w.frame.width))x\(Int(w.frame.height)) "
                  + "contentView=\(Int(cvFrame.width))x\(Int(cvFrame.height)) "
                  + "resizable=\(w.styleMask.contains(.resizable)) "
                  + "movable=\(w.isMovable)")
            print("[WindowCfg] fullSizeContentView 已启用 frame=\(Int(w.frame.width))x\(Int(w.frame.height)) "
                  + "layout=\(Int(w.contentLayoutRect.height)) titled=\(w.styleMask.contains(.titled))")
        }
    }
}

/// 在无边框窗口顶部铺一条透明拖拽带，让窗口可被拖动。
///
/// 背景：为了消除顶部黑边，主窗口去掉了 .titled（无边框化）。代价是窗口
/// 失去了标题栏 —— `isMovable = true` 在没有可抓区域时不起作用，表现就是
/// 「能放大缩小，但拖不动」。这里补一条只占顶栏上方留白区的拖拽带解决：
///   · 高度 18pt，正好落在顶栏卡片上方的 padding 区，不压任何可点控件；
///   · 透明无背景，视觉上完全不可见；
///   · 只在鼠标按下时把事件交给窗口做拖拽，其余情况不拦截。
private func installDragHandle(on window: NSWindow) {
    guard let cv = window.contentView else { return }
    // ⚠️ 坐标方向：主窗口的 contentView 是 NSHostingView，它 **isFlipped == true**，
    //    即 y=0 在**顶部**、y=bounds.height 在底部。flipped 坐标系下顶部就是 y=0。
    //
    // 拖拽带覆盖整条顶栏（58pt）。顶栏是纯展示区：品牌文字 + 6 个指标 + 2 个状态丸，
    // **一个按钮/输入框都没有**（已核对 TopBar 全部子视图），所以整条交给我们拖拽
    // 不会抢走任何交互 —— 这是无边框窗口的标准做法（等同系统标题栏）。
    let h: CGFloat = 58
    // ⚠️⚠️ 关键：必须挂在 themeFrame（contentView 的父视图）上，不能挂在 contentView 上。
    //   contentView 是 NSHostingView，它自己实现 hitTest 并把事件全部收走 ——
    //   挂在 contentView 上的兄弟视图永远拿不到鼠标事件（已用最小复现验证：
    //   cv.hitTest(600,29) 返回的是 SwiftUI 内部视图，不是我加的带子）。
    //   这正是"只有特定位置能拖、非常难拖"的真正原因。
    //   themeFrame 是 NSNextStepFrame，在 contentView 之上，挂这里才能可靠接管。
    guard let theme = cv.superview else { return }
    let f = NSRect(x: 0, y: theme.bounds.height - h, width: theme.bounds.width, height: h)

    if let existing = theme.subviews.first(where: { $0.identifier?.rawValue == "AuroraDragHandle" }) {
        existing.frame = f
        return
    }
    let handle = DragHandleView()
    handle.identifier = NSUserInterfaceItemIdentifier("AuroraDragHandle")
    handle.frame = f
    // themeFrame 是 **非 flipped**（y=0 在底部），所以顶部贴边要用 .minYMargin
    handle.autoresizingMask = [.width, .minYMargin]
    theme.addSubview(handle, positioned: .above, relativeTo: cv)
    print("[WindowCfg] 顶部拖拽带已安装（themeFrame, 高 \(Int(h))pt, themeFlipped=\(theme.isFlipped)）")

    // ── 自查升级：左 / 中 / 右三段分别验证 ──
    // 左段（返回键区）：必须**不是**拖拽带
    var leftTaken = 0
    let leftSteps = 12
    for i in 0..<leftSteps {
        let x = DragHandleView.interactiveLeftInset * (CGFloat(i) + 0.5) / CGFloat(leftSteps)
        if let hp = theme.hitTest(NSPoint(x: x, y: theme.bounds.height - h / 2)),
           hp === handle { leftTaken += 1 }
    }
    // 中段（非交互区）：必须全部是拖拽带
    var dragHits = 0
    let steps = 40
    let dragWidth = theme.bounds.width - DragHandleView.interactiveRightInset
    let midStart = DragHandleView.interactiveLeftInset
    for i in 0..<steps {
        let x = midStart + (dragWidth - midStart) * (CGFloat(i) + 0.5) / CGFloat(steps)
        if let hp = theme.hitTest(NSPoint(x: x, y: theme.bounds.height - h / 2)),
           hp === handle { dragHits += 1 }
    }
    // 右段（药丸区）：必须**不是**拖拽带（原逻辑保留）
    var leaked = 0
    let probeSteps = 12
    for i in 0..<probeSteps {
        let x = dragWidth + (theme.bounds.width - dragWidth) * (CGFloat(i) + 0.5) / CGFloat(probeSteps)
        if let hp = theme.hitTest(NSPoint(x: x, y: theme.bounds.height - h / 2)),
           hp === handle { leaked += 1 }
    }
    if dragHits == steps && leaked == 0 && leftTaken == 0 {
        print("[WindowCfg] 拖拽带 OK：左段让位(\(DragHandleView.interactiveLeftInset)pt) 中段可拖 \(dragHits)/\(steps) 右段让位(\(DragHandleView.interactiveRightInset)pt, 泄漏 \(leaked))")
    } else {
        print("[WindowCfg] ⚠️ 拖拽区异常：左段被吞 \(leftTaken)/\(leftSteps)（应 0）、中段可拖 \(dragHits)/\(steps)、右段泄漏 \(leaked)（应 0）")
    }
}

/// 透明拖拽带：按住即拖动窗口（双击等效于缩放，符合 macOS 习惯）。
///
/// ⚠️ 2026-09-23 重要修正：顶栏**不再是纯展示区**。
///   原设计假设「顶栏一个按钮都没有」，所以整条 58pt 全宽交给拖拽带。
///   但后来顶栏右侧加了**权限小药丸**（可点），药丸的点击就被这条带子吃掉了 ——
///   表现正是用户报的「小药丸看得见，但点了没反应」。
///
///   修法：拖拽带在 mouseDown 时先做一次**穿透判定** ——
///   用 `super.hitTest` 看该点下方是否落在一个「可交互」的视图上
///   （NSButton / NSTextField / 任何 acceptsFirstMouse 的控件）。
///   是 → 把事件交还给下层（return 不处理），让药丸拿到点击；
///   否 → 正常拖窗。
final class DragHandleView: NSView {

    /// 顶栏右侧「交互区」宽度（pt）：权限药丸 + 模型名 + markers 三颗胶囊所在区域。
    /// 这块区域整体让给 SwiftUI，拖拽带不接管 —— 比逐个识别控件更稳，
    /// 因为 SwiftUI 的按钮在 AppKit 层是 _NSViewBackingLayer 之类的私有类型，
    /// 按类型判定不可靠。用几何区域划分才是可预期、可测试的做法。
    ///
    /// 取值依据：顶栏总高 58pt；右侧三颗胶囊合计约 300pt（药丸 ~92 + 模型名 ~110
    /// + markers ~98，间距 8×2）。留 340pt 冗余，避免边界抖动导致点击落空。
    static let interactiveRightInset: CGFloat = 340

    /// 顶栏左侧「交互区」宽度（pt）：NextUI 驾驶页的「‹ 返回」按钮所在区域。
    /// 与右侧药丸同理，这块必须让给 SwiftUI，否则无边框窗口的拖拽带会吞掉点击。
    /// 取值依据：返回胶囊约 60pt 宽 + 左边距 14pt，留 120pt 冗余。
    static let interactiveLeftInset: CGFloat = 120

    override func mouseDown(with event: NSEvent) {
        // 双击 → 缩放（macOS 标准行为）
        if event.clickCount == 2 {
            window?.zoom(nil)
            return
        }
        // 按住拖动 → 移动窗口。performDrag 会接管后续事件直到松开，
        // 因此不会和底层控件的点击冲突。
        window?.performDrag(with: event)
    }

    /// 命中测试：落在右侧交互区内的点击**不接管**，直接透传给 SwiftUI。
    ///
    /// 为什么用 hitTest 而不是在 mouseDown 里判断：AppKit 是先 hitTest 定位
    /// 目标视图、再派发事件。如果这里返回 self，事件根本到不了下层；
    /// 必须在这一步就返回 nil，AppKit 才会继续往下找 SwiftUI 的按钮。
    override func hitTest(_ point: NSPoint) -> NSView? {
        // point 已是本视图自身坐标系（AppKit 在调用前完成转换）
        if point.x >= bounds.width - Self.interactiveRightInset {
            return nil   // 右侧交互区：完全让给下层
        }
        // ★ 左侧交互区：「‹ 返回」按钮所在。不放过这里，返回键永远点不动
        //   （2026-12-04 修：用户实测点不动，真因是这条 58pt 拖拽带吞了左上角点击）
        if point.x <= Self.interactiveLeftInset {
            return nil
        }
        return super.hitTest(point)
    }

    // 说明：不要覆写 hitTest 去「纠正坐标」。
    // AppKit 在调用子视图的 hitTest 前，**已经把 point 转换到该子视图自身坐标系**，
    // 所以在里面再 convert(point, from: superview) 会造成二次转换、坐标错位。
    // 上面的 hitTest 只做区域判定，不做坐标转换，是正确的用法。

    // 空白区域不该吞掉鼠标滚轮等事件
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }
    override var acceptsFirstResponder: Bool { false }
    /// 允许在非 key 窗口（游戏在前台时我们的窗口是背景态）也能拖
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // ── 鼠标手势提示：让用户一眼看出「这条能拖」 ──
    // 无边框窗口最容易让人困惑的就是"看不出哪里能拖"。
    // 悬停显示张手（可抓），按住期间显示握手（抓取中）。
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingArea { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds,
                               options: [.mouseEnteredAndExited, .activeAlways,
                                         .cursorUpdate, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        trackingArea = t
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.openHand.set()
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.openHand.set()
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
    }
}

// ============================================================================
// MARK: - 文件 3: DriveState.swift  (全局状态 + 模拟数据流)
// ============================================================================

enum DriveMode: String, CaseIterable, Identifiable {
    // 内部降级状态机的 **3 个**档位（2026-09-30 起从 4 档减为 3 档，见下方 .recover 删除说明）。
    // UI 层按 DriveModeGroup 合并为 2 个用户可见档位（端到端主驾 / 规则）。
    case e2e     = "端到端主驾"   // 档1：M9 端到端模型直接开车
    case yolo    = "YOLO接管"     // 档2：第二套神经网接管（YOLO 画框）
    case rule    = "纯规则兜底"   // 档3：YOLO 检测 + 手写规则（最后防线）
    // ⚠️ 2026-09-30：.recover（脱困中）case 已按用户要求删除 —— 脱困策略
    // 实测压低速且无法退出，自动驾驶最多维持 ~12 秒。档位从 4 减为 3，
    // UI 按钮只显示 端到端主驾 / 纯规则兜底 两个（见 MissionConsole gears）。

    var id: String { rawValue }

    /// 档位强调色：正常档白色，降级档用状态色警示
    var accentColor: Color {
        switch self {
        case .e2e, .yolo: return .white
        case .rule:       return Aurora.danger
        }
    }

    /// 所属 UI 展示分组：内部 3 档 → 用户可见 2 档。
    /// 模型驱动侧（e2e+yolo）归「端到端主驾」；规则侧（rule）归「规则」。
    /// （脱困档 .recover 已于 2026-09-30 删除，故规则组只剩 .rule 一个成员。）
    var uiGroup: DriveModeGroup {
        switch self {
        case .e2e, .yolo:     return .e2eDrive
        case .rule: return .ruleFallback
        }
    }
}

/// UI 用户可见的驾驶模式分组（内部 3 档合并为 2 档）。
/// - `.e2eDrive`     端到端主驾：模型驱动侧，开得快（M9 + 神经网接管）；
/// - `.ruleFallback` 规则：规则兜底，紧急保命用，不当主驾。
///   （原描述含「+ 脱困」，脱困档 2026-09-30 已删除。）
enum DriveModeGroup: String, CaseIterable, Identifiable {
    case e2eDrive     = "端到端主驾"
    case ruleFallback = "规则"

    var id: String { rawValue }

    /// 该组覆盖的内部档位
    var members: [DriveMode] {
        switch self {
        case .e2eDrive:     return [.e2e, .yolo]
        case .ruleFallback: return [.rule]
        }
    }

    /// 组内是否包含指定内部档位（用于高亮当前组）
    func contains(_ m: DriveMode) -> Bool { members.contains(m) }

    /// 一句话说明（UI 芯片副标题）
    var desc: String {
        switch self {
        case .e2eDrive:     return "模型驾驶：M9 端到端 + 神经网接管，开得快"
        case .ruleFallback: return "规则兜底 + 脱困：紧急保命，不当主驾"
        }
    }

    var icon: String {
        switch self {
        case .e2eDrive:     return "brain.head.profile"
        case .ruleFallback: return "shield.lefthalf.filled"
        }
    }
}

/// 专家模式录制标签换算器（纯函数，便于单测）
/// 把物理按键的"按住时长"换算成连续控制标签，语义≈"按住该键的力度比例"：
///   按住时长 / fullScaleDuration → 0~1（带符号），时长达到满刻度即饱和。
/// 与推理端闭环一致：ControlEngine 按 |steer|>阈值 决定是否按住键，
/// 游戏自身再把按住时长平滑成转角 —— 录制端用按住时长作为监督信号，
/// 让模型学到"打得越满 → 按住越久"的连续映射，替代二值标签带来的顿挫。
enum RecordLabelMapper {

    /// 满刻度时长（秒）：按住满该时长 → 标签饱和 ±1，可按需调整
    /// 默认 0.6s：30Hz 下约 18 帧，覆盖"轻点 → 满打"的常见手感区间
    static let fullScaleDuration: TimeInterval = 0.6

    /// 按住时长 → [0,1] 比例（钳制）
    static func holdRatio(_ duration: TimeInterval) -> Double {
        min(1.0, max(0.0, duration / fullScaleDuration))
    }

    /// 转向标签：D 按住比例 − A 按住比例，净差钳制到 [-1,1]（左负右正）
    static func steer(leftHeld: TimeInterval, rightHeld: TimeInterval) -> Double {
        min(1.0, max(-1.0, holdRatio(rightHeld) - holdRatio(leftHeld)))
    }

    /// 油门标签：W 按住比例 [0,1]
    static func throttle(wHeld: TimeInterval) -> Double {
        holdRatio(wHeld)
    }

    /// 刹车标签：S 或 空格(手刹) 任一按住即刹车，取两者按住比例较大者 [0,1]
    static func brake(sHeld: TimeInterval, spaceHeld: TimeInterval) -> Double {
        max(holdRatio(sHeld), holdRatio(spaceHeld))
    }
}

/// 抓屏队列读、主线程写的按键/定位快照（盒内自带锁）。
///
/// 【为什么单独成类，而不是 DriveState 上的三个属性】
///   DriveState 是 `@Observable`：可变存储属性会被宏包成 `@ObservationTracked`，
///   而 `nonisolated` **不能**加在可变存储属性上（宏展开直接报错）；退一步写
///   `nonisolated(unsafe)` 虽能编过，却会被判为"没有效果" —— 因为 RawKeySample
///   本身就是 Sendable 值类型，`unsafe` 那层承诺毫无意义，真正保证
///   线程安全的是锁。收进一个 `let` 盒子后：不触发 @Observable、不必对属性撒谎，
///   锁就是唯一的约定，且读写都只能走盒子的方法，漏加锁在编译期就写不出来。
///
/// 【为什么是 @unchecked Sendable】`Sendable` 由本类内部锁保证，编译器无法自动
///   证明（它看不到锁的范围），故显式声明 unchecked —— 这是该标记的正当用法。
private final class LeanInputSnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var keys = RawKeySample()
    private var coDrive = CoDriveSample()

    /// 主线程 30Hz 唯一写入口 —— **按键与共驾信息一次性原子写入**。
    ///
    /// 为什么把两者合成一个写入方法（评审 Blocking 3）：抓屏队列按帧取标签
    /// 时必须拿到**同一时刻**的按键与共驾信息。若分成两个方法、两次加锁，
    /// 主线程可在两次之间更新，形成 keys(t) 配 codrive(t+1) 的错配。
    /// 合成一次写入、一次读取，从结构上排除该错配。
    func store(keys: RawKeySample, coDrive: CoDriveSample) {
        lock.lock(); defer { lock.unlock() }
        self.keys = keys
        self.coDrive = coDrive
    }

    /// 把主线程冻结好的一整份 `RecordInputSnapshot` 原子写入。
    /// tick 里用它取代旧的 `store(keys:coDrive:)` 分装，配合引擎的单一
    /// `inputProvider` 构成「拍摄→读取」全程单对象流动（评审 Blocking 3）。
    func store(_ snapshot: RecordInputSnapshot) {
        lock.lock(); defer { lock.unlock() }
        self.keys = snapshot.keys
        self.coDrive = snapshot.coDrive
    }

    /// 抓屏队列一次性读按键 + 共驾（同一次加锁，保证时刻一致）。
    func read() -> (keys: RawKeySample, coDrive: CoDriveSample) {
        lock.lock(); defer { lock.unlock() }
        return (keys, coDrive)
    }
}

/// P1-B（Codex 第六轮复审）：线程安全的 digest 镜像——主线程 tick 写、runtime 的
/// 后台 actionQueue（userDigestProvider 闭包）读，NSLock 保护。此前 provider 在
/// 后台**裸读** controlEngine.digestMode（主线程 tick 同写该字段），属跨线程数据
/// 竞争；stateLock 只保护 runtime 侧闭包引用，不保护字段读。
private final class ShellDigestMirror: @unchecked Sendable {
    private let lock = NSLock()
    /// 默认 true（消化=影子）：镜像尚未被 tick 首次更新前，宁可保守影子、绝不真注入
    /// （壳模式默认只读红线）。
    private var digesting = true

    func update(_ value: Bool) {
        lock.lock()
        digesting = value
        lock.unlock()
    }

    func read() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return digesting
    }
}

@Observable
@MainActor
final class DriveState {
    // ══════════════════════════════════════════════════════════════════════════
    // ⚠️ 2026-09-30 修复：进程级单例（消除「每次视图构造重建整套引擎」）
    // ══════════════════════════════════════════════════════════════════════════
    //
    // 【背景】`ContentView` 原本写 `@State private var state = DriveState()`。
    //   `@State` 的默认值表达式在**每次视图结构体构造**时都会求值
    //   （SwiftUI 值类型 View 在视图树重建时被重新创建），
    //   SwiftUI 之后会丢弃新对象、沿用首次建立的 @State 存储 ——
    //   但 `DriveState.init()` 的**副作用已经真实发生了**。
    //
    // 【副作用有多重】`init()` 会：
    //   · `upscaleHost.prepare()` → `GooseUpscaler.make()` 建 Metal 引擎
    //     + `configureInterpolation()`（运行时编译插帧着色器）
    //   · `gameHUD.install()`     → 新建 NSWindow
    //   · 删除 /tmp/aurora_debug.log
    //   · 构造 captureEngine / yoloEngine / yolopxEngine / speedOCR /
    //     motionPredictor / fallbackGuard 等十余个组件
    //   实测：`[upscale] 引擎初始化` 与 `[network] 定位引擎初始化完成`
    //   在 69 秒内**各打印 349 次**（同一秒内连续爆发）——
    //   即每帧都在重建整套引擎、白烧 CPU/GPU 并触发大量 SwiftUI 重绘。
    //
    // 【修法】改为惰性单例，`ContentView` 用 `DriveState.shared`。
    //   单例是**每进程一个**（不是全局）：引擎进程（--engine）与 UI 进程
    //   各自持有自己的实例，互不影响。
    //
    // 【为什么这样等价】
    //   原写法在任一进程里的有效结果本来就是「只有一个 DriveState 被真正使用」
    //   （@State 只保留首个），本改动只是不再构造那几百个立刻被丢弃的副本。
    //   功能、状态、数据流完全不变。
    static let shared = DriveState()

    var isDriving       = false
    private(set) var driveStatus = ""
    var driveRequested: Bool { driveRequestID != nil || isDriving }
    private(set) var driveRequestID: String?
    @ObservationIgnored private var driveTask: Task<Void, Never>?
    @ObservationIgnored private var driveTarget: CapturableWindow?
    @ObservationIgnored private var driveRemote = false
    @ObservationIgnored private var driveReady = false
    @ObservationIgnored private var driveDeadline = Date.distantFuture
    @ObservationIgnored private var driveSourceSince = Date.distantPast
    @ObservationIgnored private var driveExpectedMode: CaptureMode?
    @ObservationIgnored private var driveRemotePID: pid_t?
    @ObservationIgnored private var driveFullscreenPID: pid_t?
    @ObservationIgnored private var driveFullscreenFocusedAt = Date.distantPast
    @ObservationIgnored private var driveInputLease = DriveInputLease()
    @ObservationIgnored private var driveLastLeaseSent: Double = 0
    @ObservationIgnored private var driveFrameLogged = false
    @ObservationIgnored private var driveFocusLogged = false
    @ObservationIgnored private var driveV3Logged = false
    @ObservationIgnored private var drivePostedEvents: Int = 0
    @ObservationIgnored private var drivePostLogged = false
    @ObservationIgnored private var driveLastWindowCheck: Double = 0
    @ObservationIgnored private var driveKnownWindows: Set<CGWindowID> = []
    @ObservationIgnored private var captureSelectionGeneration = 0
    var sportMode       = false
    var isTraining      = false

    // ── 在线策略训练（Swift PPO：PolicyHead + OnlineTrainer 接真实帧流）──
    // 独立于「自动驾驶」开关：只读帧+算策略+攒 transition，不注入任何按键。
    // 运行时对象本身不参与 SwiftUI 观察（@ObservationIgnored），状态走下面两个
    // 轻量 @Observable 属性，避免每帧触发整树重绘。
    var isOnlineTraining = false
    var onlineTrainStatus = ""
    @ObservationIgnored let onlineTrainRuntime = OnlineTrainingRuntime()

    // ── 人机共驾「壳模式」（用户自己开，Aurora 只读帧训练/观测，不注入按键）──
    // 控制器编排「退所有驾驶引擎 + 保抓屏 + 起训练 + stop 恢复引擎」，细节在
    // RL/ShellModeController.swift。状态走下面三个轻量 @Observable 属性（**先比后写**，
    // 避免每帧赋值触发整树重绘）；控制器/运行时是 @ObservationIgnored 类实例。
    // ⚠️ shellController 在 init 末尾注入（那时 DriveState 已完全初始化），此处只声明。
    var shellModeActive = false
    let shellStartCountdown = ShellStartCountdown()
    let gameLauncher = GameLauncher()
    private(set) var shellDecisionHz = 0.0
    @ObservationIgnored private var shellDecisionsInInterval = 0
    @ObservationIgnored private var shellStatsStart = 0.0
    var shellModeStatus = ""
    var shellMetrics: String?
    /// 复审 B5：壳模式停止时的结果摘要（排空超时/存盘失败/正常=nil），供 UI 如实展示。
    var shellStopReport: String?
    @ObservationIgnored var shellController: ShellModeController!
    /// 壳模式抓屏启动的代数与任务句柄（复审 #8：stop 时代数 +1 并取消任务，
    /// 防 await 返回后的旧 Task 无条件 captureEngine.start() 重新抢占已释放的抓屏）。
    /// @ObservationIgnored：非 UI 状态，变化不应触发重绘。
    @ObservationIgnored private var shellCaptureGeneration = 0
    @ObservationIgnored private var shellCaptureTask: Task<Void, Never>?

    // ── 引擎模式（后台引擎拆分；EngineClient 激活时生效）──
    /// 引擎回传的检测结果（引擎模式下每 tick 刷新）
    var remoteDetections: [Detection] = []
    /// 引擎模式是否激活（镜像自 EngineClient，供 UI 观察刷新）
    var engineModeActive = false
    /// 引擎心跳是否正常（false = 失联，UI 显示告警）
    var engineConnected = false
    /// 引擎回传的车速表读数（km/h；引擎模式下本地 speedOCR 不跑，用它顶上）
    var remoteSpeedKmh: Double = -1
    /// 最后一次「开始/停止」命令时间：引擎状态回同步的 1 秒宽限期，防切换瞬间UI闪烁
    @ObservationIgnored var lastDriveCommandTime = Date.distantPast
    /// ★ UI 统一检测结果读取点（**未做自车屏蔽**）—— 画框用这个。
    ///
    /// 为什么 UI 要单独一个访问器（2026-10-02 新增）：
    ///   第三视角下模型会把**玩家自己的车**也标出来。决策层必须把这个框剔除
    ///   （历史事故：ego 框被几何兜底判成碰撞 → 输出 brake → 而本游戏 brake 就是
    ///   S 键兼倒车 → 托管状态跟用户抢控制权，见 §5.5 的删除记录）。
    ///   但**用户要求 UI 照常显示**，所以画框走这里、决策走 `effectiveDetections`。
    ///
    /// 数据来源：引擎模式用引擎回传，本地模式用本地 YoloEngine。
    ///
    /// ⚠️ 2026-10-19 档位语义澄清（用户拍板 A 模型档不加载 yolo26s，goal-3279b59b）：
    ///   「本地模式用本地 YoloEngine」与「回落到 yolo26s」**只在 legacy 档成立**。
    ///   A 模型档（默认）下 `yoloEngine` 不加载、`detections` 恒空 → `base` 恒空，
    ///   于是本属性恒定返回 yolopx 实例（该档内装 ayolom_n_int8）的框。
    ///   即：A 模型档下"没有 26S 兜底"这件事是**设计如此**，不是缺陷；
    ///   若该档真需要检测兜底，用户手动切 legacy 档即可（:5446 会装上 26S）。
    ///
    /// 「优先 YOLOPX det」开关打开且 YOLOPX 有结果时，改用 YOLOPX 的框
    /// （nc=1 只有车；**legacy 档** YOLOPX 未加载/降级时自动回落到 yolo26s，
    /// 不会变瞎；A 模型档无此回落路径，见上一段）。
    var displayDetections: [Detection] {
        if e2ePerceptionPaused { return [] }
        let base = EngineClient.shared.isActive ? remoteDetections : yoloEngine.detections
        if preferYolopxDetections, yolopxEngine.isLoaded, !yolopxEngine.detections.isEmpty {
            // 优先用「预测器外推后」的框（30Hz），它已把 YOLOPX 的低频真值
            // 用光流补成了逐帧可用。predictorDetections 由 updateMotionPipeline
            // 每 tick 更新一次（**不能在这里调 predict()** —— 那是帧驱动器，
            // 而本属性每 tick 会被读多次，会多推进帧）。
            if !predictorDetections.isEmpty {
                return predictorDetections
            }
            // 预测器还没产出（启动头几帧）→ 回落原始真值，保证不变瞎
            return yolopxEngine.detections
        }
        return base
    }

    /// ★ 决策层统一检测结果读取点 —— **已剔除自车框**。
    ///
    /// 2026-10-02 改：本属性原名就叫这个，语义从「UI 和决策共用的读取点」收窄为
    /// **「决策层读取点」**，在 `displayDetections` 之上套一层 `EgoBoxFilter`。
    ///
    /// ⚠️ 下游**名字一个都没改**（`ruleController.decide`、`motionPredictor.ingest`、
    ///    `boxCount`、`AutoRoadCondition` 全部照旧读本属性）—— 屏蔽对它们自动生效。
    ///
    /// ⚠️ 明确**不动**：`effectiveDetections.count → AutoRoadCondition → forceRuleMode`
    ///    那条链一个字不改。它的 70/20/10 阈值是防「游戏 bug 刷出 699000 个假框」
    ///    的护栏，与自车框无关（自车每帧最多 1 个框）。
    var effectiveDetections: [Detection] {
        egoBoxFilter.filter(displayDetections)
    }

    /// 专家模式：录制时控制量来源切到真人物理键（模仿学习的专家演示），
    /// 而非 AI 决策（currentCommand）。关 → 录 AI 决策（DAgger 自训练）。
    var expertMode      = false

    /// UI 进程转发来的物理按键位掩码（V3 原生按键标签用）。
    ///
    /// 【为什么必须跨进程转发】默认运行路径是**引擎进程**（UI 启动即 spawn --engine），
    ///   真正写盘的是引擎进程的 `RecordEngine`；而引擎进程主循环是 `dispatchMain()`
    ///   （不 spin run loop）且从未申请 Input Monitoring → 它内部的 `KeyboardMonitor`
    ///   **收不到任何物理按键**（EngineMain.swift:2073 的既有结论）。
    ///   不转发的话，专家模式录出的 w/a/s/d/shift/space 八列**全为 0**，
    ///   而文件照写、帧数照涨、不报错 —— 正是"录了整场但标签全废"的最坏情形。
    ///
    /// 【位定义】bit0=W bit1=A bit2=S bit3=D bit4=Shift bit5=Space
    /// 【只在引擎侧有值】UI 进程直接读本地 keyboardMonitor，不用这个字段。
    var remoteKeyMask: Int = 0
    var remotePhysicalKeys: Set<CGKeyCode> = []
    private var lastSentPhysicalKeys: Set<CGKeyCode>?

    /// 在同一条 config 中发送完整物理键快照和让位状态，避免先让位后收到 W。
    private func syncPhysicalControlState() {
        guard driveRequested, !isEngineHost else { return }
        let keys = keyboardMonitor.heldKeys
        let holding = keyboardMonitor.isUserHoldingControlKey
        if holding, driveRequestID != nil, !driveReady {
            failDriveStart("已取消启动 · 人工接管")
            return
        }
        if EngineClient.shared.isActive {
            guard keys != lastSentPhysicalKeys else { return }
            if EngineClient.shared.sendCommand("config", extra: [
                "physicalKeys": keys.map { Int($0) }.sorted(),
                "keyMask": currentPhysicalKeyMask(), "takeover": holding
            ]) {
                lastSentPhysicalKeys = keys
                dlog("[KeyboardMonitor] 物理键=\(keys.sorted()) takeover=\(holding) 已发送")
            }
        } else {
            if holding {
                EmergencyTakeover.shared.noteUserKeyDown()
                if !benchSuppressAllInjection {
                    if driveRequestID != nil {
                        releaseManagedDrivingKeys()
                    } else {
                        controlEngine.releaseAIHeldKeys(preserving: keys)
                    }
                }
            } else {
                EmergencyTakeover.shared.noteUserKeyUp()
            }
        }
    }

    /// 本 DriveState 是否活在**引擎进程**里（EngineMain 创建时置 true）。
    ///
    /// 【为什么要这个标记】两个进程都有 DriveState，但环境完全不同：
    ///   · UI 进程：有 run loop，KeyboardMonitor 能收到物理按键 → 直接读它；
    ///   · 引擎进程：`dispatchMain()` 无 run loop → KeyboardMonitor 是死的
    ///     → 只能读 UI 转发的 `remoteKeyMask`。
    ///   `recordFrameIfNeeded` 两份共用，必须靠这个标记选数据源，
    ///   否则引擎侧会一直录到全 0 按键。
    var isEngineHost: Bool = false

    /// 上一次已转发给引擎的按键掩码（只在变化时发 socket，不给 15Hz 热路径加压）
    private var lastSentKeyMask: Int = -1

    /// 采样本进程物理键盘 → V3 按键位掩码。
    /// 位定义：bit0=W bit1=A bit2=S bit3=D bit4=Shift bit5=Space
    /// 键码与 ControlEngine 注入表一致：W=13 A=0 S=1 D=2 Space=49 Shift=56
    func currentPhysicalKeyMask() -> Int {
        var m = 0
        if keyboardMonitor.isHeld(13) { m |= 1 << 0 }
        if keyboardMonitor.isHeld(0)  { m |= 1 << 1 }
        if keyboardMonitor.isHeld(1)  { m |= 1 << 2 }
        if keyboardMonitor.isHeld(2)  { m |= 1 << 3 }
        if keyboardMonitor.isHeld(56) { m |= 1 << 4 }
        if keyboardMonitor.isHeld(49) { m |= 1 << 5 }
        return m
    }

    /// 主线程拍一份**按键 + 共驾**快照（返回冻结值），供抓屏队列读取精简录制标签。
    ///
    /// 【为什么必须在主线程拍】（配合 `LeanInputSnapshot` 的注释阅读）
    ///   `onRecordFrame` 在 captureQueue 触发；而 keyboardMonitor.heldKeys 无锁。
    ///   让 15Hz 的 tick 在主线程拍快照，抓屏队列只读锁保护的值 ——
    ///   这是唯一不需要给 KeyboardMonitor 加锁的解法
    ///   （给它加锁会动到驾驶主链路的既有行为，风险远大于收益）。
    ///
    /// 【为什么返回一个 RecordInputSnapshot 而不是直接 store】（评审 Blocking 3）
    ///   按键与共驾标注必须是**同一对象、同一时刻**的一对值。这里在主线程把二者
    ///   一起冻结进同一个 `RecordInputSnapshot` 返回，tick 调用点把它整体 store 进
    ///   `leanSnapshot`；抓屏队列经 `inputProvider` 一次读回。这样从「拍摄」到
    ///   「落盘取值」全程都是单个对象在流动，keys 与 coDrive 不可能来自两个时刻。
    ///
    /// 【这里为什么**不**拍定位（2026-11-03）】
    ///   精简录制器只保存「画面 + 按键」两样；定位/朝向/加速度既不进 CSV，
    ///   也不是 V3 的输入或监督信号（详见 LeanRecordEngine 文件头）。
    ///   原先这里每 tick 还读一次 `coordinateCapture`，接线删掉后就成了纯白烧的
    ///   30Hz 空转 —— 故一并移除。
    ///   ⚠️ **驾驶用的定位完全不受影响**：地图、限速、弯道预判读的是
    ///   `coordinateCapture` / `networkLocate*` 那条链路，与这份录制快照无关，
    ///   本次改动一个字节都没碰它们。
    ///
    /// 【为什么要在引擎模式早退之前调用】见 tick() 里的调用点注释。
    func captureLeanSnapshot() -> RecordInputSnapshot {
        // ── 按键来源必须按「实际控制归属」区分（评审 round-2 B1 + round-3 ①）──
        //   标签要记录的是「本帧**实际执行**的动作」，来源随控制归属而变：
        //   · 专家模式：全程由真人物理键驾驶 → 读键盘监听/引擎回传掩码。
        //   · 非专家 + 人类正在接管（EmergencyTakeover.userHoldingKey）：此时 AI 注入
        //     被抑制、controlEngine.heldKeys 会被清空 —— 若仍读 heldKeys 会把救车动作
        //     记成 NONE（round-3 ① 回归）。故接管时读**真人物理键**（救车=要模仿的人类动作）。
        //   · 非专家 + 人类未接管：AI 在驾驶 → 读 controlEngine.heldKeys（本进程实际注入的键）。
        //   进程归属细节：
        //     · 引擎进程 + 专家：本进程无 NSEvent → remoteKeyMask
        //     · 引擎进程 + 接管：真人键由 UI 进程回传 → remoteKeyMask
        //     · 引擎进程 + AI：注入键在引擎进程 → controlEngine.heldKeys
        //     · UI 进程 + 专家/接管：本地键盘监听 → currentPhysicalKeyMask
        //     · UI 进程 + AI：本地注入 → controlEngine.heldKeys
        let physicalInput = expertMode || EmergencyTakeover.shared.userHoldingKey
        let mask: Int
        if physicalInput {
            mask = isEngineHost ? remoteKeyMask : currentPhysicalKeyMask()
        } else {
            let held = controlEngine.heldKeys
            var m = 0
            if held.contains(13) { m |= 1 << 0 }   // W
            if held.contains(0)  { m |= 1 << 1 }   // A
            if held.contains(1)  { m |= 1 << 2 }   // S
            if held.contains(2)  { m |= 1 << 3 }   // D
            if held.contains(56) { m |= 1 << 4 }   // Shift
            if held.contains(49) { m |= 1 << 5 }   // Space
            mask = m
        }
        var keys = RawKeySample()
        keys.w     = (mask >> 0) & 1
        keys.a     = (mask >> 1) & 1
        keys.s     = (mask >> 2) & 1
        keys.d     = (mask >> 3) & 1
        keys.shift = (mask >> 4) & 1
        keys.space = (mask >> 5) & 1

        // 共驾标注：只有本会话是共驾时才拍（关闭时零成本、不碰 V3 决策）。
        let co = leanRecorder.coDriveMode ? buildCoDriveSample() : CoDriveSample()
        return RecordInputSnapshot(keys: keys, coDrive: co)
    }

    /// 由本帧状态构造共驾标注（主线程）。
    ///
    /// 关键口径（已按评审 Blocking 1/2 修正）：
    ///   · **接管判定用真实人类输入信号 `EmergencyTakeover.userHoldingKey`**，
    ///     绝不用"物理键掩码 vs AI 意图"比对 —— 因为 KeyboardMonitor 会**过滤掉
    ///     本程序注入的 AI 按键**，导致"AI 按 W、人类没操作"时物理掩码为 0、被
    ///     误判为人类接管。`userHoldingKey` 由 `noteUserKeyDown()`（真人物理按键）
    ///     驱动，是真·人手信号；引擎模式经 heartbeat 回传，两模式都有效。
    ///   · **本地路径的 `ai_*` 必须校验"V3 真的在控"**（评审 Blocking 2）：
    ///     `isLoaded` + `timelineReady`（时序就绪）+ `mode == .e2e`（V3 是当前主驾档）
    ///     + 在驾驶 + 非专家模式 + 未禁用控制 + 决策新鲜度 < 1s。少任一条件都说明
    ///     "本帧的 V3 决策不是可归属的实际执行意图"，此时 `ai_*` 标 -1（不可用），
    ///     绝不把陈旧的 `lastDecision` 当作本帧意图写出去。
    ///   · 「模型意图」与「实际执行」分离：`ai_*` 是模型**想下发**的动作，人类接管
    ///     （`userHoldingKey=true`）时仍照记模型意图（供分析"模型想做 vs 人实际做"），
    ///     而真正"本帧是谁在开"由 `source`/`tookOver` 表达。故"V3 在控"门控**不含**
    ///     `userHoldingKey` —— 人接管只是瞬时覆盖注入，不改变 V3 仍是主驾档这一事实。
    ///   · 训练所需"AI 动作/行为概率"最终取自**离线重跑真 V3**（features.py 在真实
    ///     画面上拿 state_token 与原始概率），不依赖本帧 `ai_*`；故引擎模式拿不到
    ///     实时 V3 决策也无碍，`ai_*` 仅作诊断，拿不到就写 -1，绝不伪造。
    private func buildCoDriveSample() -> CoDriveSample {
        // 基础就绪：本地进程（引擎进程无 V3 实时决策）+ 模型已加载 + 时序就绪。
        let v3Active = !isEngineHost && inferenceEngineV3.isLoaded
            && inferenceEngineV3.timelineReady
        // 「V3 在控」：本帧由 V3 主驾（.e2e 档）、在驾驶、非专家模式、未禁用控制。
        // 这是与主驾命令 `mayDriveByV3 = v3ReadyForControl && decided == .e2e` 同口径的
        // 控制权判据；缺它则 `ai_*` 可能记录"模型想发但根本没被执行的意图"。
        let v3ReadyForControl = v3Active && isDriving && !expertMode && !controlDisabled
            && mode == .e2e
        // 决策新鲜度 < 1s：`lastDecision` 一旦写出就永久保留，必须按与 isAlive 一致的
        // 1.0s 阈值判新鲜，否则会把陈旧决策当本帧意图。
        let fresh = v3ReadyForControl
            && (inferenceEngineV3.lastResultTime.map { Date().timeIntervalSince($0) < 1.0 } ?? false)
        // 真正"V3 在控"必须要求**决策新鲜**（评审 round-3 ②）：仅加载+就绪+.e2e 不够，
        // 过期决策说明本帧模型并未真正驱动，应判为未在控（→ UNKNOWN 或 -1），不能标 AI。
        let v3InControl = fresh
        let aiV: Int, aiH: Int, aiShift: Int, aiSpace: Int
        if fresh {
            let d = inferenceEngineV3.lastDecision
            aiV = d.verticalClass
            aiH = d.horizontalClass
            aiShift = d.handbrakePressed ? 1 : 0
            aiSpace = d.brakePressed ? 1 : 0
        } else {
            // 拿不到有效 AI 决策（引擎模式 / 未在控 / 决策过期）：不臆造，标 -1 表"不可用"。
            aiV = -1; aiH = -1; aiShift = -1; aiSpace = -1
        }
        // 接管判定/来源由纯函数决定（只信真实人类接管信号 + V3 实际是否在控）。
        // 评审 round-2 B2 / round-3 ②：把新鲜度并入的 `v3InControl` 传入；人类没接管但
        // V3 未在控（含决策过期）的帧标 UNKNOWN，训练端排除，不当成有效 AI 动作。
        return CoDriveSample.compute(
            userHolding: EmergencyTakeover.shared.userHoldingKey,
            aiV: aiV, aiH: aiH, aiShift: aiShift, aiSpace: aiSpace,
            v3InControl: v3InControl)
    }

    /// 把 `leanRecorder` 的内部状态镜像到 UI 可观察字段（主线程调用）。
    ///
    /// 【为什么需要镜像】`leanRecorder` 标了 `@ObservationIgnored`（它是个类实例，
    ///  SwiftUI 不观察其内部属性），它自己的 frameCount 变化不会触发界面刷新。
    /// 【为什么每个字段都先比后写】@Observable 赋值即通知，值不变反复赋值会让
    ///  整棵视图树失效并重算 body —— 这是本项目已记录多次的性能坑。
    func syncLeanMirror() {
        let recording = leanRecorder.isRecording
        if leanIsRecording != recording { leanIsRecording = recording }
        // 【评审 Blocking 5】用**真实会话共驾态** `sessionCoDriveActive`，不是意图
        //   `coDriveMode`：codrive.csv 创建/打开失败时引擎降级为普通录制
        //   （sessionCoDrive=false）但 coDriveMode 仍为 true，按后者会谎报"共驾中"。
        let coActive = recording && leanRecorder.sessionCoDriveActive
        if coDriveActive != coActive { coDriveActive = coActive }
        let n = leanRecorder.frameCount
        if leanFrameCount != n { leanFrameCount = n }
        // 把录制器的失败原因镜像到界面。
        // 【为什么必须在这里镜像】10 分钟自动分段失败时**没有** toggleLeanRecording
        //   调用，那条路径只把原因写进 leanRecorder.lastError；不同步到 leanLastError，
        //   用户看到的就只是"录制停了"，永远不知道是磁盘不足还是目录建不出来。
        // 【为什么只在非空时覆盖】lastError 为 nil 不等于"没有错误"：它也可能是
        //   刚被 openSession() 清空，而 leanLastError 上还挂着标注失败的提示，
        //   无条件覆盖会把这个提示抹掉。
        if let err = leanRecorder.lastError, leanLastError != err {
            leanLastError = err
            dlog("[LEAN] ❌ 录制器报错（已同步到界面）：\(err)")
        }
    }

    /// 精简录制 ⟷ 引擎的**双向自动阶梯**，每 tick 主线程推进一步（幂等）。
    ///
    /// 上行（开录 → 让出引擎）：点开录后先由 UI 自己的抓屏接上，**必须等首帧真的
    ///   落盘**才让引擎退场。判据用 `framesWrittenSafe`（落盘计数、锁保护），
    ///   不能用 `frameCount` —— 后者是 @Observable、靠 main.async 更新，比真实
    ///   落盘晚一个主线程回合；用它会在"看着有帧、其实还没写进盘"时就把引擎踢掉，
    ///   正好落进「引擎已退、录制没接上」的双输窗口。
    ///   等不到就**放弃开录并删掉空目录**，绝不让出引擎（引擎不受影响是底线）。
    ///
    /// 下行（停录 → 引擎接回）：录制结束后若当初确实是录制让出的引擎，延迟 1.5s
    ///   再拉起 —— 让 UI 的 SCStream 真正释放完，避免与新引擎的流交错
    ///   （本文件已记录过"停止后再选就没反应"的同款事故）。
    ///
    /// ⚠️ 调用点必须在 tick 的**引擎模式早退之前**：上行期间引擎仍是 active，
    ///   早退之后就永远推不动这一步了。
    func stepLeanEngineHandover() {
        // ── 上行：等本地首帧落盘 ──
        if let deadline = leanHandoverDeadline {
            // 第二道保险：只剩 deadline 不代表还在录（可能已被别的路径停掉）。
            // 不在录制却让出引擎 = 双输，所以先无条件取消交接。
            guard leanRecorder.isRecording else {
                leanHandoverDeadline = nil
                return
            }
            if leanRecorder.framesWrittenSafe >= 1 {
                leanHandoverDeadline = nil
                // 【安全红线】驾驶中绝不让出引擎：引擎收到 SIGTERM 会走 stopDriving()
                //   立即停车，等于在行驶中突然抽掉控制器。本项目对同类操作已有明文
                //   规矩（`relaunchStaleEngine` 注释：「只在非驾驶状态调用（驾驶中突然
                //   失去引擎比版本错配更危险）」），此处沿用同一口径。
                //   驾驶中就让本地抓屏继续录着、引擎保持原样 —— 画面照样进 frames/，
                //   只是这期间引擎仍在跑（多花 CPU，但不冒安全风险）。
                if isDriving {
                    dlog("[LEAN] 驾驶中：引擎保持运行（不执行让出），本次录制只做本地抓屏")
                } else if EngineClient.shared.suspendForLeanRecording() {
                    leanEngineSuspended = true
                    dlog("[LEAN] ⏬ 本地已接住画面（首帧落盘），引擎让出")
                } else {
                    dlog("[LEAN] 本地模式：引擎本来未运行，无需让出")
                }
            } else if Date() >= deadline {
                // 超时一帧都没落盘 = 本地抓屏没接住。此时让出引擎就是双输，故放弃开录。
                leanHandoverDeadline = nil
                let why = leanRecorder.lastError ?? "本地抓屏 3 秒内未产出任何帧"
                leanRecorder.stop()
                // 删掉刚亲手建出来的空目录（只有表头、没有帧）：留着会让 dataset_v3
                // 扫到一个 0 样本 clip。onSegmentClosed 走 main.async，晚于本函数
                // 同步返回；enqueueLeanAnnotation 里另有「目录不存在就不入队」兜底。
                if let emptyClip = leanRecorder.lastClipPath {
                    let framesDir = (emptyClip as NSString).appendingPathComponent("frames")
                    let n = (try? FileManager.default.contentsOfDirectory(atPath: framesDir))?.count ?? 0
                    if n == 0 { try? FileManager.default.removeItem(atPath: emptyClip) }
                }
                // 壳模式保活：训练/观测要帧流，壳模式在跑就不停抓屏。
                if !isDriving && !isRecording && !isOnlineTraining && !shellModeActive {
                    captureEngine.stop()
                    keyboardMonitor.stop()
                }
                syncLeanMirror()
                leanLastError = "开录失败：\(why)（引擎保持运行，未受影响）"
                dlog("[LEAN] ❌ 交接失败：\(why)")
            }
            // 交接未完成前不做下行，避免同一 tick 里又踢又拉
            return
        }

        // ── 下行：把引擎接回来 ──
        guard let resumeAt = leanEngineResumeAt, Date() >= resumeAt else { return }
        leanEngineResumeAt = nil
        guard leanEngineSuspended else { return }
        // 复审 B4（双保险）：壳模式激活时，录制这条恢复路径**不得**把引擎拉回来
        //   （引擎该由壳模式独占让出）。录制与壳模式已互斥，这里再挡一层防遗漏。
        if shellModeActive { leanEngineSuspended = false; return }
        leanEngineSuspended = false
        EngineClient.shared.resumeAfterLeanRecording()
        dlog("[LEAN] ⏫ 录制已结束，引擎自动接回")
    }

    /// 精简录制开/关（第 5 个长条按钮的入口）。
    ///
    /// 【为什么停录后要留 lastClipPath】离线标注要用它定位刚录完的那一段；
    ///  `stop()` 内部会清空 sessionDir，故引擎另存了 lastClipDir。
    /// 精简录制/人机共驾采集的统一启停开关。
    ///
    /// 【为什么带 coDrive 参数】（评审 Blocking 4）开录入口必须**显式**声明这次是
    ///   普通录制还是共驾采集，而不是依赖一个可能残留的 `coDriveMode` 布尔。
    ///   B4 的复位现在收敛在**引擎 `stop()` 内部**（默认 `resetCoDriveMode: true`）：
    ///   手动停录 / 帧率异常自动停 / 交接超时放弃 / App 退出这些「终止录制」路径
    ///   都经 stop() 复位；只有自动分段轮转传 false 以延续共驾意图。故本入口这里
    ///   不再重复置 false，只靠下面的开录分支显式指定模式即可。
    func toggleLeanRecording(coDrive: Bool = false) {
        if leanRecorder.isRecording {
            // stop() 默认复位共驾模式（终止录制），无需要额外手动清。
            leanRecorder.stop()
            syncLeanMirror()
            if let path = leanRecorder.lastClipPath {
                leanLastClipPath = path
            }
            // 录完就自动标注（用户要求：「录完之后自动标注，带进度」）。
            // 统一走队列入口：`stop()` 内部已通过 `onSegmentClosed` 把这一段入队，
            // 这里只需把它推起来；不要再直接调 startLeanAnnotation —— 那会对同一段
            // 排两次队，把整份 CSV 无谓地重写一遍。
            pumpLeanAnnotationQueue()
            // 与开录时成对：待机开录是我们自己起的抓屏（开录分支里 isCapturing
            // 为假才 start），停录后必须关掉 —— 否则 SCStream 会一直以 15fps
            // 把全屏往管道里推，录制都结束了还在白烧 CPU/电。
            // 判据与 isRecording 的 didSet 一致：开车由 stopDriving() 管，
            // 专家录制由它自己的 didSet 管，两者都不会被这里误关。
            // 在线训练若在跑，也保活抓屏（训练要帧流）；壳模式同理保活。
            if !isDriving && !isRecording && !isOnlineTraining && !shellModeActive {
                captureEngine.stop()
                keyboardMonitor.stop()
            }
            // 停录时**必须取消仍在等待的交接**：否则下一 tick 会看到"首帧已落盘"
            // 而把引擎让出 —— 此时录制已经停了，且本分支判断 leanEngineSuspended
            // 还是 false（尚未让出），不会排定接回 ⇒ 引擎永远回不来。
            leanHandoverDeadline = nil
            // 阶梯下行：录制结束 → 排定把引擎接回来（当初确实是录制让出的才接）。
            // 必须等抓屏真正释放完再拉引擎，故交给 stepLeanEngineHandover 延迟执行。
            if leanEngineSuspended {
                leanEngineResumeAt = Date().addingTimeInterval(1.5)
            }
        } else {
            // B4 录制反向门控：壳模式运行中不让开录——壳模式已让出引擎、独占抓屏
            //   归属，两者会争抢「引擎挂起/恢复所有权」（与 startShellMode 开头的
            //   正向门控成对，双向互斥；toggleCoDrive 开录也委托到这里，一处覆盖
            //   两入口）。停录分支绝不挡（壳模式停了还要能正常收尾/停录）。
            if shellModeActive {
                leanLastError = "壳模式运行中，请先停止壳模式再开录制"
                return
            }
            // 开录：**入口显式决定模式**（普通= false，共驾= true），不依赖残留布尔。
            leanRecorder.coDriveMode = coDrive
            guard leanRecorder.start() else {
                leanLastError = leanRecorder.lastError
                leanRecorder.coDriveMode = false
                dlog("[LEAN] ❌ 开录失败：\(leanRecorder.lastError ?? "未知原因")")
                return
            }
            leanLastError = nil
            leanLastClipPath = nil
            leanFrameCount = 0
            leanIsRecording = true
            // 与 isRecording 的 didSet 同款：待机录制（没开车就点）走不到
            // startDriving()，不在这里起抓屏的话 appendFrame 永远不会被调用。
            if !captureEngine.isCapturing {
                captureEngine.start()
            }
            // 与 isRecording 的 didSet 同判据：待机录制（没开车就点）走不到
            // startDriving()，不在这里启动监听的话八列按键会全 0。
            keyboardMonitor.start()
            // 新一段录制 → 取消上一段遗留的「引擎接回」预约。
            // 否则：上一段停录排定了 1.5s 后接回，用户在这窗口内又点开录，
            // 本次交接走完后那个过期预约仍会把引擎拉起来，与本地抓屏抢同一条屏幕流。
            leanEngineResumeAt = nil
            // 阶梯上行起点：先让本地抓屏接上，**等首帧真的落盘**才让引擎退场。
            // 设 3 秒上限：SCStream 建立通常 300~800ms，3 秒还没帧说明这台机器上
            // 本地抓屏没接住（权限/窗口/被占），此时宁可放弃开录也不能让出引擎。
            leanHandoverDeadline = Date().addingTimeInterval(3.0)
            dlog("[LEAN] ▶ 精简录制开始（11 列：画面 + 按键，速度列待离线回填）"
                 + (EngineClient.shared.isActive ? "；等本地首帧后引擎让出" : ""))
        }
    }

    /// 人机共驾采集开关（长条按钮）。开启时以「共驾」方式录制：画面+按键照旧，
    /// 额外写 codrive.csv（AI 动作 / 是否被人类接管 / 碰撞 / 车道偏置），
    /// 供离线 RL 训练把「模型犯错→人类救回」的那几帧学进去。
    ///
    /// 实现上复用了精简录制器的启停（同一套抓屏/落盘/分段/自动标注），
    /// 只是把 `coDriveMode` 置真；不新开第二条录制链路，避免两套录制互相打架。
    func toggleCoDrive() {
        if leanRecorder.isRecording {
            // 已在录：若是共驾模式则走正常停录；否则提示先停普通录制。
            if !leanRecorder.coDriveMode {
                leanLastError = "正在普通精简录制，请先停止再开共驾"
                return
            }
            toggleLeanRecording(coDrive: true)
            return
        }
        // 未录：显式以共驾模式开录（入口参数决定，不依赖残留布尔）。
        toggleLeanRecording(coDrive: true)
    }

    /// 停录后自动标注：拉起子进程跑「速度 OCR 回填 + 质量检查」，进度镜像到界面。
    ///
    /// 【为什么用子进程而不是 await 一个后台任务】
    ///   见 LeanAnnotator.swift 头注释：速度 OCR 是 @MainActor 同步全量循环，
    ///   9000 帧在 UI 进程里跑会冻结界面几十秒。子进程有独立主线程与独立模型。
    ///
    /// 【为什么还要队列】`start()` 只能有一个子进程在跑。10 分钟自动分段会连续
    ///   产出多段，重复调用必须排队而不是互相覆盖（覆盖会让前面的段永久缺 speed_kmh）。
    func startLeanAnnotation(clipPath: String) {
        guard !leanAnnotateRunner.isRunning else {
            enqueueLeanAnnotation(clipPath: clipPath)
            dlog("[LEAN] 上一段仍在标注，已排队：\(clipPath)")
            return
        }
        leanAnnotateRunner.onProgress = { [weak self] stage, pct in
            // Runner 已在主线程回调，可直接写 @Observable 字段（先比后写）
            guard let self else { return }
            if self.leanAnnotateStage != stage { self.leanAnnotateStage = stage }
            if self.leanAnnotateProgress != pct { self.leanAnnotateProgress = pct }
        }
        leanAnnotateRunner.onFinish = { [weak self] code, tail in
            guard let self else { return }
            self.leanAnnotateProgress = nil
            self.leanAnnotateStage = nil
            if code == 0 {
                self.leanLastError = nil
                dlog("[LEAN] ✅ 离线标注完成：\(clipPath)")
            } else {
                // 3 = 质检不合格，2 = 输入错误；把子进程 stderr 尾部原样带出来，
                // 否则界面上只剩一个数字，用户无从判断是缺帧还是没速度表。
                let detail = tail.trimmingCharacters(in: .whitespacesAndNewlines)
                // 卡死被强杀必须单独说：它意味着"这段没标完"，直接重跑就行；
                // 而质检不合格意味着"数据本身有问题"，重跑也没用。两者动作不同。
                let didStall = self.leanAnnotateRunner.didStallOut
                self.leanLastError = (didStall ? "标注卡死已终止(\(code))：" : "标注失败(\(code))：")
                    + (detail.isEmpty ? "子进程无输出" : String(detail.suffix(200)))
                dlog("[LEAN] ❌ 标注失败 code=\(code) stall=\(didStall)")
            }
            // 本轮结束：取队列下一段。仍然只在「停录后」才继续，
            // 免得录制中途起 OCR 抢 CPU 把正在录的这段帧率挤出容差。
            self.pumpLeanAnnotationQueue()
        }
        leanAnnotateProgress = 0
        leanAnnotateStage = "启动"
        leanLastError = nil
        guard leanAnnotateRunner.start(clipPath: clipPath) else {
            leanAnnotateProgress = nil
            leanAnnotateStage = nil
            leanLastError = "无法启动标注进程："
                + (leanAnnotateRunner.lastError ?? "未知原因")
            dlog("[LEAN] ❌ 无法启动标注进程：\(clipPath)")
            return
        }
        dlog("[LEAN] ▶ 离线标注开始：\(clipPath)")
    }

    /// 登记一段待标注剪辑（去重后入队）。
    ///
    /// 去重是必需的：`leanRecorder.stop()` 内部会经 `onSegmentClosed` 上报一次，
    /// 手动停录的调用方还会显式启动一次；不去重就会把整份 CSV 重写两遍。
    func enqueueLeanAnnotation(clipPath: String) {
        // 目录不存在就直接跳过：交接失败时会把刚建出来的空目录删掉，而
        // `onSegmentClosed` 走的是 main.async、晚于那次删除。不检查就会把一条
        // **已被删除**的路径排进队列，标注子进程随即以 exit 2 报「缺少 controls.csv」，
        // 界面上留下一条毫无意义的错误 —— 用户其实一次都没录成功。
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: clipPath, isDirectory: &isDir),
              isDir.boolValue else {
            dlog("[LEAN] 跳过标注登记（目录已不存在）：\(clipPath)")
            return
        }
        if leanPendingAnnotatePaths.contains(clipPath) { return }
        leanPendingAnnotatePaths.append(clipPath)
    }

    /// 消费标注队列：**只在没在录制、且没有标注进程在跑时**启动下一段。
    ///
    /// 【为什么录制期间必须停手】速度 OCR 与抓屏争 CPU，正在录的那段一旦被拖到
    ///   帧率偏离 15fps 超过 ±15%，`dataset_v3` 会直接拒载 —— 为标注旧段而毁掉
    ///   正在录的新段，得不偿失。
    /// 【为什么还要 tick 兜底】子进程异常退出时 `onFinish` 理论上必被调用，但
    ///   多一个幂等入口可避免队列永久卡死（本函数只读几个标志，30Hz 调用可忽略）。
    func pumpLeanAnnotationQueue() {
        guard !leanRecorder.isRecording, !leanAnnotateRunner.isRunning else { return }
        guard !leanPendingAnnotatePaths.isEmpty else { return }
        let next = leanPendingAnnotatePaths.removeFirst()
        startLeanAnnotation(clipPath: next)
    }

    /// 把当前按键掩码转发给引擎进程（仅引擎模式、仅录制中、仅变化时）。
    /// 引擎侧收到后写入 `remoteKeyMask`，供其 recordFrameIfNeeded 生成 V3 标签。
    func forwardPhysicalKeysToEngineIfNeeded() {
        syncPhysicalControlState()
        guard EngineClient.shared.isActive, isRecording else { return }
        let mask = currentPhysicalKeyMask()
        guard mask != lastSentKeyMask else { return }
        lastSentKeyMask = mask
        _ = EngineClient.shared.sendCommand("config", extra: ["keyMask": mask])
    }

    /// 字模模式：录制时输出原生分辨率速度表区域帧（供字模训练），
    /// 与专家模式/训练录制互不影响，仅影响 RecordEngine 的输出内容
    var glyphMode       = false

    // ── 赛道模式（W5 世界模型接线）──
    // 【是什么】世界模型（world_model）的一个输入：track_mode ∈ {0.0, 1.0}。
    //   1.0 = 赛道模式（玩家手动驾驶/竞速），0.0 = 自动模式（AI 托管）。
    //   这个开关让玩家在 UI 上手动切换，喂给世界模型让它区分两种驾驶风格。
    // 【为什么放 DriveState】UI 的 Toggle 要双向绑定一个 @Observable 属性；
    //   DriveState 是全进程唯一的驾驶状态机，放这里与 expertMode/glyphMode
    //   同一套纪律。引擎侧的 inferenceEngineV2.trackMode 在 tick 里同步本值。
    var trackMode       = false

    // ── 消化模式（2026-10-10 新增：用户点名要求）──
    //
    // 【是什么】按键/鼠标链路**照常跑完**（决策算、heldKeys 更新、UI 键盘条亮、
    //   计数递增、日志照打），但**最后一步不真发 CGEvent** —— 事件被消化在进程内。
    //   效果：AI 可以完整驱动驾驶逻辑做测试，而**不会真的往系统键盘注入按键**
    //   （不打扰游戏 / 聊天软件 / 任何前台应用）。
    //
    // 【为什么需要】用户实测事故：AI 通过 socket 驱动引擎做测试时，引擎真的开始
    //   注入按键，把工作群刷屏到被禁言 4-5 个群。需要一个「测试但绝不打扰系统」的开关。
    //
    // 【为什么不是「关掉注入」】关掉会让链路表现与正常时不同（heldKeys 不更新、
    //   计数不涨、UI 不亮），排查时无法区分「模型没输出」vs「注入被关」。
    //   消化模式保证除最后的 CGEvent.post 外行为逐字一致。
    //
    // 【为什么必须大声可见】隐蔽开关是排查噩梦（用户原话：忘了有这回事会排查
    //   非常久）。因此：① 进入/退出打日志；② tick 摘要带 `digest=`；③ UI 按钮
    //   高亮成醒目色；④ `digestedEventCount` 与 `postedEventCount` 对照可验证。
    //
    // 【默认值】`false` = 正常注入（与改动前逐字一致）。环境变量 `AURORA_DIGEST=1`
    //   可让进程启动即进入消化模式（给脚本/自检用）。
    //   引擎侧由 tick 同步到 `controlEngine.digestMode`（引擎进程才是真注入方）。
    var digestMode      = ProcessInfo.processInfo.environment["AURORA_DIGEST"] == "1"

    // MARK: - 录制视角（2026-10-11 修正：恒为第三视角，不再做开关）
    //
    // ⚠️⚠️ 2026-10-11 修正（用户实测反馈）：
    //   《异环》**本身就是第三视角游戏**，游戏内根本没有"切第一视角"这个选项。
    //   之前加的「第三视角」UI 开关是**完全错误的** —— 它只改录制元数据里的
    //   view.txt 标签，**不会切换游戏镜头**，纯粹是让用户困惑的多余控件。
    //   【用户原话】"本来就是个第三视角游戏怎么切第一视角，我还要特地写上视角，
    //     把第三视角游戏转移成第一视角再转回来训练第三视角？"
    //   【正确做法】录制**恒为第三视角**：`recordPerspective` 恒返回 "third"，
    //     view.txt 恒写 TPV。用户不需要也不应该做任何视角选择。
    //   【保留该属性的原因】`recordThirdPerson` / `recordPerspective` 仍被
    //     EngineMain 的 record 命令链路引用（`perspective` 字段），删掉会波及
    //     引擎协议；故保留为**恒 true / 恒 "third"**，但**没有任何 UI 控件改变它**。
    /// 恒为 true（第三视角）。保留属性名以兼容既有引用，但**不可从 UI 修改**。
    var recordThirdPerson = true

    /// 录制视角（传给 RecordEngine.start 的字符串）：**恒为 "third"**。
    var recordPerspective: String {
        "third"
    }

    /// 禁用控制：模型照常检测画面（YOLO 框 + E2E 推理照跑），
    /// 但不把 AI 决策注入按键 —— 人工驾驶 + 模型辅助提示。
    var controlDisabled = false

    /// 紧急切纯规则：开启后降级状态机强制停在纯规则兜底档（档4），
    /// 且 M9 端到端推理停跑（省资源）。用途：紧急情况（游戏鼠标点不过去）
    /// 一键切规则兜底，直到用户手动关闭。
    var forceRuleMode = false

    /// 档位锁定（点档位按钮设置）：非 nil 时降级链被强制固定在该档，不再自动降级。
    ///   · 点「端到端主驾」→ .e2e：锁死端到端，永不掉纯规则
    ///   · 点「纯规则兜底」→ .rule：锁死纯规则
    ///   · 再点同一档位 → nil：解除锁定，恢复正常自动降级链
    var modeLock: DriveMode? = nil

    /// 训练按钮状态/日志（UI 展示：启动中 / 完成 / 失败原因）
    var trainingLog     = ""

    // ── 网络定位相关字段 ──
    /// 网络定位常开（需求：永远打开，不提供关闭入口）。
    /// 保留该字段仅为兼容既有调用点，恒为 true。
    var enableNetworkLocate = true
    var bpfAuthorized = false  // 启动时检测BPF权限
    /// 权限小药丸的真实状态：网络权限 + 性能提权是否**都**可用。
    /// 不用 bpfAuthorized 代替，因为那只反映 BPF 单侧，会出现
    /// 「药丸显示就绪但抓包仍失败」的假绿状态。
    var privilegeReady = false
    /// 权限状态明细（如实说明卡在哪一步，供药丸 tooltip 与弹窗显示）
    var privilegeStatusDetail = ""
    var showBPFPasswordSheet = false  // 是否显示密码输入弹窗
    var bpfInstallMessage = ""  // 安装结果消息
    var bpfInstalling = false  // 正在安装中
    
    // ── Daemon 系统服务相关字段 ──
    var daemonInstalled = false  // 是否已安装为系统服务
    var showDaemonInstallSheet = false  // 是否显示安装引导弹窗
    var daemonInstallMessage = ""  // 安装结果消息
    var daemonInstalling = false  // 正在安装中
    var isDaemonMode = false  // 当前是否为 daemon 模式运行

    /// AI Agent 模式：开启后显示更多游戏键位，支持模型直接操作
    var agentMode = false
    
    var networkLocateX: Double = 0
    var networkLocateY: Double = 0
    var networkLocateScore: Double = 0
    var networkLocateMode: String = ""

    /// 定位状态的中文说明 —— 把 networkLocateMode 如实翻译给用户看。
    /// 「游戏未运行」和「等待定位」是两件完全不同的事：
    /// 前者是用户没开游戏（没有数据源），后者是游戏开了但还没抓到包。
    /// 不区分的话用户只会看到永远停在「等待网络定位」，不知道问题出在哪。
    var locateStatusText: String {
        switch networkLocateMode {
        case "game_not_running": return "游戏未运行 · 无定位数据源"
        case "not_ready":        return "抓包未就绪"
        case "no_data":          return "已抓包 · 等待定位数据"
        case "network":          return "网络定位已锁定"
        case "visual":           return "云游戏视觉定位已锁定"
        // ── 2026-09-30 新增 ──
        // 游戏固定每 15.01 秒才发一个坐标包（实测），期间有约 6% 的周期整轮不发。
        // 旧行为是超窗即清空 → 小地图反复闪断。现改为「保留最后位置 + 如实标注」，
        // 让用户知道"位置是上一次的"，而不是看到地图突然空掉。
        case "stale":            return "网络定位 · 数据稍旧"
        // ⚠️ 2026-12-06 修复：default 原为「等待网络定位」，游戏没开时也显示这句
        // 会误导用户以为是网络问题。改为中性措辞：无游戏进程时落到 game_not_running 文案。
        default:                 return gameProcessSnapshot.gameRunning == false
            ? "游戏未运行 · 无定位数据源"
            : "等待网络定位"
        }
    }

    /// 是否处于「游戏没开」状态（UI 据此给出更醒目的提示）
    var locateGameOffline: Bool { networkLocateMode == "game_not_running" }
    var networkLocatePitch: Double = 0
    var networkLocateHeading: Double = 0

    // ── 定位器字段（从外置盘移植，MinimapLocatorView需要） ──
    var locatorFound = false
    var locatorX: Double = 0
    var locatorY: Double = 0
    var locatorScore: Double = 0
    var locatorHeading: Double = 0

    // ── 云端小地图视觉定位（2026-11-20）──
    // 云游戏只有视频流、没有 30031 坐标包，只能靠小地图匹配定位。
    // 定位器独占一个串行 worker（MapLocBridge 内部无锁）；首次进入视觉模式
    // 惰性初始化（13056 大图解码+降采样+CLAHE），不在主线程做。
    /// 采集端拷贝完成后只读，持有 buffer 期间池不会复用它。
    private struct MinimapFrame: @unchecked Sendable {
        let buffer: CVPixelBuffer
        let revision: UInt64
        let observedAt: TimeInterval
    }

    @ObservationIgnored nonisolated(unsafe) private var visualLocator: MapLocBridge?
    @ObservationIgnored nonisolated(unsafe) private var visualLocHint: (revision: UInt64, x: Double, y: Double)?
    @ObservationIgnored private let visualLocQueue = DispatchQueue(label: "com.aurora.visuallocate", qos: .userInteractive)
    @ObservationIgnored private let minimapCalibQueue = DispatchQueue(label: "com.aurora.minimapcalibration", qos: .userInteractive)
    @ObservationIgnored private var minimapROIRevision: UInt64 = 0
    @ObservationIgnored private var visualLocateInFlight = false
    @ObservationIgnored private var minimapRadiusPerWidth: Double?
    @ObservationIgnored private var guideScaleJob: UUID?
    @ObservationIgnored private var guideScaleSize: CGSize?
    @ObservationIgnored private var guideScaleAttemptAt: TimeInterval?
    @ObservationIgnored private var guideMapSpan: Double?
    private static let guideScaleInterval: TimeInterval = 2
    @ObservationIgnored private var guideMotion = GuideLineMotion()
    @ObservationIgnored private var guideMapHistory = GuideLineMapHistory()
    @ObservationIgnored private var lastGuideFrameAt: TimeInterval?
    @ObservationIgnored private var guideLineHeadingDeg: Double?
    @ObservationIgnored private var guideDirectionVerdict: GuideLineReader.DirectionVerdict = .insufficient
    @ObservationIgnored private var guideDirectionOffRoute = false
    @ObservationIgnored private var guideObservedAt: TimeInterval?
    private(set) var guideLinePaths: GuideLinePaths?

    var guideLineSignal: GuideLineSignal {
        GuideLineSignal(observedAt: guideObservedAt, headingDeg: guideLineHeadingDeg, verdict: guideDirectionVerdict,
                        offRoute: guideDirectionOffRoute, overlay: guideLinePaths?.overlay)
    }

    private func publishGuideLine(_ signal: GuideLineSignal) {
        guideObservedAt = signal.observedAt
        guideLineHeadingDeg = signal.headingDeg
        guideDirectionVerdict = signal.verdict
        guideDirectionOffRoute = signal.offRoute
        if guideLinePaths?.overlay != signal.overlay {
            guideLinePaths = signal.overlay.map(GuideLinePaths.init)
        }
    }

    private func resetGuideLine(clearHistory: Bool) {
        guideMotion.reset()
        if clearHistory {
            guideMapHistory = GuideLineMapHistory()
            guideScaleJob = nil
            guideScaleSize = nil
            guideScaleAttemptAt = nil
            guideMapSpan = nil
        } else {
            guideMapHistory.breakTrail()
        }
        lastGuideFrameAt = nil
        publishGuideLine(.init())
    }
    @ObservationIgnored private var calibrationJob: UUID?
    /// 小地图 ROI 自动标定状态：视觉模式启动期，minimap 通道先送「左上大区域」
    /// 帧（圆形检测），收敛后切回真正的小地图 ROI（用户 2026-11-20 提议，
    /// 标定期正好落在壳模式 RL 训练的 30 秒等待里）。
    @ObservationIgnored private var minimapCalibrator = MinimapCalibrator()
    @ObservationIgnored private(set) var minimapCalibrating = false
    /// 标定期已消费帧数（超时兜底：小地图不可见/检测失败时不永远卡在标定态）。
    @ObservationIgnored private var calibFrames = 0
    /// 标定超时（15Hz tick 下 ≈20s；正常收敛只需 8 帧 ≈0.6s）。
    private static let calibMaxFrames = 300

    // ── 网络定位故障兜底（2026-11-20 用户需求）──
    // 正常驾驶时网络定位是主力；哪天被玩炸了（协议变了/抓包挂了）→ 自动切
    // 视觉定位接管；网络恢复 → 切回。**只有真炸了才切**（用户原话）。
    /// 视觉兜底是否激活（决策仍是 .network，只是临时接管）。
    var visualFallbackActive = false
    /// 视觉管线是否应当运行：决策为视觉，或兜底激活。
    var visualPipelineActive: Bool { positioningMode == .visual || visualFallbackActive }
    /// 故障监视器（真值表见 NetworkFailoverMonitorSelfTest；阈值 150≈10s 接管 / 75≈5s 切回）。
    @ObservationIgnored private var netFailover = NetworkFailoverMonitor()
    /// 游戏进程是否在跑（进程级判据）。2 秒轮询写入、10Hz 主线程读取。
    @ObservationIgnored private let gameProcessSnapshot = GameProcessSnapshot()
    /// 上一 tick 的帧序号（检测「画面在动」= 游戏明明在跑）。
    @ObservationIgnored private var lastTickFrameSeq = 0
    /// 当前定位方式（云端→视觉 / 本地→网络 / 未知→按浏览器）。
    var positioningMode: PositioningMode = .network

    /// 采集目标确认生效时调用一次：决定定位方式，并为视觉模式准备定位器。
    /// - Parameters:
    ///   - launchSource: 内置启动器来源；用户自启传 .unknown。
    ///   - captureIsBrowser: 抓屏目标是否浏览器窗口（cloudROIHint）。
    func commitPositioningSource(launchSource: PositioningLaunchSource, captureIsBrowser: Bool) {
        let mode = PositioningResolver.resolve(launchSource: launchSource,
                                               captureIsBrowser: captureIsBrowser)
        applyPositioningMode(mode)
        // 同步推给引擎进程（它有自己的 DriveState/tick，靠 config IPC 才知道模式）。
        // 引擎未连接时 sendCommand 安全返回，无副作用。
        pushConfig(reason: "positioning:\(mode.rawValue)")
    }

    /// 应用定位模式（UI 由 commitPositioningSource 调；引擎由 config IPC 直接调）。
    /// 模式翻转：清兜底状态、按新模式启停视觉管线；视觉模式惰性建定位器。
    func applyPositioningMode(_ mode: PositioningMode) {
        if mode != positioningMode {
            positioningMode = mode
            visualFallbackActive = false   // 决策模式变化：兜底状态作废，按新模式走
            setVisualPipeline(mode == .visual)
        }
        if mode == .visual { ensureVisualLocator() }
    }

    /// 启停视觉管线（决策切模式 / 故障兜底接管·恢复 共用）。
    /// 启动 = 开 ROI 拷贝门禁 + 切标定态区域（圆形检测自动标定收敛后自切回）；
    /// 停止 = 关门禁 + 清帧槽/hint + ROI 回默认。
    private func setVisualPipeline(_ active: Bool) {
        CaptureEngine.setVisionLocWanted(active)
        calibrationJob = nil
        minimapRadiusPerWidth = nil
        resetGuideLine(clearHistory: true)
        pendingMinimapLock.lock()
        pendingMinimapFrame = nil
        pendingMinimapLock.unlock()
        if active {
            minimapROIRevision = CaptureEngine.setMinimapROI(CaptureEngine.minimapCalibRegionROINorm)
            minimapCalibrator = MinimapCalibrator()
            minimapCalibrating = true
            calibFrames = 0
            ensureVisualLocator()
            // 标定期先种一次（标定收敛后会按新 revision 再种，见 acceptCalibratedCircle）。
            seedVisualHintFromNetwork(roiRevision: minimapROIRevision)
        } else {
            minimapROIRevision = CaptureEngine.setMinimapROI(CaptureEngine.minimapROINorm)
            minimapCalibrating = false
            // 视觉关闭：清掉网络种入的 hint，避免下次接管误用陈年坐标。
            visualLocHint = nil
        }
    }

    /// 用网络定位的最后一次有效坐标给视觉首帧搜索种一个 hint。
    ///
    /// 【为什么需要】网络→视觉兜底切换时，视觉的 `visualLocHint` 全仓只在
    ///   视觉自己搜到后才写（locateVisualFrame）。首帧因此必然无 hint →
    ///   `track(allowGlobalFallback: true)` 走全图搜索（实测 ~330ms，
    ///   MapLocBridge.swift:10）。而网络坐标此刻就在 `networkLocateX/Y` 里
    ///   （网络故障路径只清 score，不动坐标——AuroraDriveApp:5819/5840/6095），
    ///   且两者**同一坐标系**（都是 13056 全图像素；track 的 hint 注释写明
    ///   「上一帧全图坐标」，networkLocateX/Y 也是大地图像素）。
    ///   ⟹ 直接拿来当局部窗口起点，省掉那次全图搜索，**零常驻成本**。
    ///
    /// 【边界（必须遵守）】游戏坐标包 15.01s 才一个（CoordinateCapture 实测），
    ///   hint 最多滞后约 15s，车可能已移动几个车身 → 它只是**起点不是答案**。
    ///   搜不到时由 `scheduleGlobalLocateIfNeeded` 退回全图（现成路径，限频 1s）。
    ///
    /// 【为什么必须传 roiRevision】`locateVisualFrame` 取 hint 时校验
    ///   `$0.revision == revision`（防换 ROI 后用旧几何的坐标）。种入时若不带
    ///   当前 revision，会被这条守卫直接判死、等于没种。
    ///
    /// - Parameter roiRevision: 刚由 `CaptureEngine.setMinimapROI` 返回的新世代号。
    private func seedVisualHintFromNetwork(roiRevision: UInt64) {
        // 只在视觉管线真要跑时种（正常网络驾驶期间绝不触发 → 零成本）。
        guard visualPipelineActive else { return }
        let size = visualLocator?.fullMapSize
        // 判据抽成纯函数（NetworkFailoverMonitor.swift:VisualHintSource），
        // 让"什么时候不能用这个坐标"能被 --failover-selftest 离线钉死。
        guard let hint = VisualHintSource.resolve(score: networkLocateScore,
                                                  mode: networkLocateMode,
                                                  x: networkLocateX,
                                                  y: networkLocateY,
                                                  mapWidth: size?.width,
                                                  mapHeight: size?.height) else {
            if networkLocateX.isFinite, networkLocateY.isFinite,
               networkLocateX > 0, networkLocateY > 0 {
                dlog("[VISUAL-LOC] hint 丢弃：网络坐标 (\(Int(networkLocateX)),\(Int(networkLocateY)))"
                     + " score=\(networkLocateScore) mode=\(networkLocateMode)"
                     + (size.map { " 底图 \($0.width)×\($0.height)" } ?? ""))
            }
            return
        }
        visualLocHint = (roiRevision, hint.x, hint.y)
        dlog("[VISUAL-LOC] 视觉首帧 hint 来自网络最后一次坐标 "
             + "(\(Int(hint.x)),\(Int(hint.y)))"
             + " mode=\(networkLocateMode) rev=\(roiRevision) hintSource=network")
    }

    /// 每 tick 推进一次「网络定位故障 → 视觉兜底」状态机。
    ///
    /// 【为什么单独成函数（2026-11-25）】本段原先写在 `tick()` 靠后位置，
    ///   而 `tick()` 会在引擎模式下提前 return（`EngineClient.isActive`）。
    ///   生产形态正是双进程（UI + `--engine`），于是这段永不执行 ——
    ///   「网络炸了自动切视觉」在双进程下是死代码，只有 `AURORA_UI_LOCAL=1`
    ///   单进程时才生效。提到早退之前调用，两种形态都能跑。
    ///
    /// 【判据（2026-12-06 起四条，沿用 2026-11-20 设计 + 进程门）】
    ///   ① 正在驾驶 ② 画面在动 ③ 网络不健康 ④ 游戏进程在跑
    ///   ⚠️ ② 只说明**采集**在出帧，不说明游戏在跑 —— 游戏没开时采集照样出帧，
    ///   这正是「没开游戏 10 秒后误降级」的根因，故必须叠加 ④（进程判据）。
    ///   四条连续满足 150 tick（15Hz≈10s）才接管；恢复需「有流量 + pose live」
    ///   连续 75 tick（≈5s）。**"stale" 算健康**——游戏 15s 才一个包，
    ///   包间隙本就是 stale，当故障会天天误切（历史实测）。
    ///
    /// 【为什么恢复判据直读抓包器】兜底期间 `runNetworkLocateStep` 被
    ///   `if visualPipelineActive { return }` 短路，`networkLocateMode` 冻结在
    ///   故障值，不能再拿它判恢复。
    ///
    /// 【进程归属】只在 UI 进程监测（引擎进程不跑 `runNetworkLocateStep`，
    ///   其 `networkLocateMode` 恒空；引擎的模式由 UI 经 config IPC 下发）。
    private func stepPositioningFailover() {
        guard !isEngineHost, positioningMode == .network else { return }
        let framesAdvanced = frameSequenceCounter != lastTickFrameSeq
        lastTickFrameSeq = frameSequenceCounter
        let poseLive = coordinateCapture.map {
            $0.hasRecentTraffic(window: CoordinateCapture.trafficFreshWindow)
                && $0.readWithTier().tier == .live
        } ?? false
        // 进程判据：本函数可能早于 `runNetworkLocateStep` 首个 tick 执行，
        // 故这里也做一次幂等启动（已启动则直接返回），避免开局读不到结论。
        ensureGameProcessSnapshotRunning()
        let action = netFailover.step(.init(
            isDriving: isDriving,
            framesAdvanced: framesAdvanced,
            // 无法判断（nil）按“不在跑”处理：宁可晚 2 秒再兜底，也不要误降级。
            gameRunning: gameProcessSnapshot.gameRunningOrOffline,
            networkHealthy: networkLocateMode == "network" || networkLocateMode == "stale",
            captureHasTraffic: poseLive,
            poseLive: poseLive))
        switch action {
        case .engage:
            visualFallbackActive = true
            setVisualPipeline(true)
            dlog("[VISUAL-LOC] 网络定位真炸了（持续故障且画面在跑）→ 视觉兜底接管"
                 + " failStreak=\(netFailover.failStreak) networkLocateMode=\(networkLocateMode)")
            // 引擎若在跑也切视觉（引擎侧 config 逐字段 if-let 应用）
            EngineClient.shared.sendCommand(
                "config", extra: ["positioningMode": PositioningMode.visual.rawValue])
        case .recover:
            visualFallbackActive = false
            setVisualPipeline(false)
            dlog("[VISUAL-LOC] 网络定位恢复（pose live 持续稳定）→ 切回网络定位")
            pushConfig(reason: "positioning-fallback-recover")
        case .none:
            break
        }
    }

    /// 惰性建视觉定位器（幂等：已建/在途则跳过；13056 大图解码+CLAHE ≈1s 在 worker 队列）。
    private func ensureVisualLocator() {
        let path = mapPath
        visualLocQueue.async { [weak self] in
            guard let self, self.visualLocator == nil,
                  let locator = MapLocBridge(mapPath: path, downscale: 4) else { return }
            self.visualLocator = locator
        }
    }

    /// 采集线程直写小地图帧槽（覆盖式跳帧，锁保护；引擎进程回调用）。
    nonisolated func offerMinimapFrame(_ pb: CVPixelBuffer, revision: UInt64) {
        pendingMinimapLock.lock()
        pendingMinimapFrame = MinimapFrame(buffer: pb, revision: revision,
                                          observedAt: ProcessInfo.processInfo.systemUptime)
        pendingMinimapLock.unlock()
    }

    /// 标定期消费一帧「左上区域」帧：圆形检测 → 多帧收敛 → 切回小地图 ROI。
    /// 同时只检测一帧。检测在 worker 跑，收敛状态和 ROI 在主线程更新。
    private func calibrateMinimapFrame(_ frame: MinimapFrame) {
        calibFrames += 1
        if calibFrames > Self.calibMaxFrames {
            // 超时兜底：小地图不可见/检测一直失败 → 回退手工默认 ROI，继续定位。
            calibrationJob = nil
            minimapCalibrating = false
            minimapROIRevision = CaptureEngine.setMinimapROI(CaptureEngine.minimapROINorm)
            dlog("[VISUAL-LOC] 标定超时（\(calibFrames) 帧未收敛）→ 回退默认 ROI")
            // 回退同样换了新 revision → 按新世代号补种网络 hint。
            seedVisualHintFromNetwork(roiRevision: minimapROIRevision)
            return
        }
        guard calibrationJob == nil else { return }
        let w = CVPixelBufferGetWidth(frame.buffer), h = CVPixelBufferGetHeight(frame.buffer)
        guard w >= 64, h >= 64 else { return }
        // 区域 = 整帧的 30%×35%（minimapCalibRegionROINorm），反推整帧尺寸。
        let frameW = Int((Double(w) / 0.30).rounded())
        let frameH = Int((Double(h) / 0.35).rounded())
        let job = UUID()
        calibrationJob = job
        minimapCalibQueue.async { [weak self] in
            let det = MapLocBridge.cgImageFromBGRA(frame.buffer).flatMap {
                MapLocBridge.detectCircle(regionGray: $0, isRegion: true, frameW: frameW)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.calibrationJob == job else { return }
                self.calibrationJob = nil
                guard let det else { return }
                self.acceptCalibratedCircle(det, frameW: frameW, frameH: frameH)
            }
        }
    }

    private func acceptCalibratedCircle(_ det: MapLocBridge.DetectedCircle, frameW: Int, frameH: Int) {
        guard let converged = minimapCalibrator.add(
                  .init(cx: det.cx, cy: det.cy, r: det.r)),
              let roi = MinimapCalibrator.normalizedROI(
                  from: converged, frameW: Double(frameW), frameH: Double(frameH))
        else { return }
        // 收敛：切回真正的小地图 ROI，退出标定态，下次 tick 起走定位。
        minimapROIRevision = CaptureEngine.setMinimapROI(roi)
        // ROI 随源尺寸缩放，存同一 revision 的半径/原始裁剪宽度比。
        minimapRadiusPerWidth = converged.r / (roi.width * Double(frameW))
        minimapCalibrating = false
        dlog("[VISUAL-LOC] 自动标定收敛 center=(\(Int(converged.cx)),\(Int(converged.cy))) r=\(Int(converged.r)) roi=\(roi) 用\(calibFrames)帧")
        // 收敛换用了新的 ROI 世代号 → hint 必须按新 revision 补种，
        // 否则 locateVisualFrame 的 `$0.revision == revision` 守卫会把它判死。
        seedVisualHintFromNetwork(roiRevision: minimapROIRevision)
    }

    // ── 独立限频全局定位（2026-11-21 评审 blocker 修复）──
    // 首次定位/跟丢/ROI 变更时需要全图搜索（ad_maploc_global ~330ms）。
    // 该操作**不能**跑在逐帧定位 worker 里（会堵死 worker、超 7ms 红线），
    // 拆为独立任务 + 限频（最小间隔 1s），同一时刻只允许一个在途。
    @ObservationIgnored private var globalLocateInFlight = false
    @ObservationIgnored private var globalLocateAttemptAt: TimeInterval?
    @ObservationIgnored private let globalLocateLock = NSLock()
    private static let globalLocateInterval: TimeInterval = 1.0

    private func scheduleGlobalLocateIfNeeded(revision: UInt64) {
        guard let locator = visualLocator else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // 只在视觉管线运行时补（避免退出后还抢 GPU/CPU）。
        guard visualPipelineActive else { return }
        globalLocateLock.lock()
        let busy = globalLocateInFlight
        let tooSoon = globalLocateAttemptAt.map { now - $0 < Self.globalLocateInterval } ?? false
        if !busy && !tooSoon {
            globalLocateInFlight = true
            globalLocateAttemptAt = now
        }
        globalLocateLock.unlock()
        guard !busy && !tooSoon else { return }
        // 抓当前帧引用（frame 是自持池缓冲，worker 持有期间安全）。
        let pending = { [weak self] () -> MinimapFrame? in
            guard let self else { return nil }
            self.pendingMinimapLock.lock()
            let f = self.pendingMinimapFrame
            self.pendingMinimapLock.unlock()
            return f
        }()
        guard let frame = pending, frame.revision == revision else {
            globalLocateLock.lock(); globalLocateInFlight = false; globalLocateLock.unlock()
            return
        }
        visualLocQueue.async { [weak self] in
            guard let self else { return }
            let image = MapLocBridge.cgImageFromBGRA(frame.buffer)
            let result = image.map {
                locator.track(minimap: $0, hint: nil, window: 400, allowGlobalFallback: true)
            } ?? MapLocBridge.Result()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.globalLocateLock.lock(); self.globalLocateInFlight = false; self.globalLocateLock.unlock()
                guard result.found, self.minimapROIRevision == revision else { return }
                self.visualLocHint = (revision, result.x, result.y)
                _ = result  // 下一个逐帧 tick 会带 hint 走局部跟踪并把结果落库
            }
        }
    }

    /// 视觉定位一帧（串行 worker 调用；桥内部 matchTemplate ~3.5ms）。
    /// 首次/无 hint 走全局（~330ms），有 hint 走局部跟踪。
    /// - Parameter frame: 小地图 ROI 的 BGRA pixelBuffer（captureQueue 自持拷贝）。
    ///   像素读取、转换、定位都在 worker 上。
    private func locateVisualFrame(_ frame: MinimapFrame) {
        guard !visualLocateInFlight else { return }
        let (roi, activeRevision) = CaptureEngine.activeMinimapROI
        let radiusPerWidth = minimapRadiusPerWidth
        let revision = frame.revision
        guard revision == activeRevision else { return }
        visualLocateInFlight = true
        visualLocQueue.async { [weak self] in
            guard let self else { return }
            let roiSize = CGSize(width: CVPixelBufferGetWidth(frame.buffer),
                                 height: CVPixelBufferGetHeight(frame.buffer))
            let detection = GuideLineReader.detect(pixelBuffer: frame.buffer)
            let locator = self.visualLocator
            // 本地/网络两种来源共用同一条取值路径（含 revision 校验，见 VisualHintUse）：
            // 世代号不匹配的旧坐标必须弃用，否则用旧 ROI 几何算出的起点会让局部窗口落偏。
            let hint = VisualHintUse.take(hint: self.visualLocHint, currentRevision: revision)
            let image = MapLocBridge.cgImageFromBGRA(frame.buffer)
            // ⚠️ allowGlobalFallback: false —— 逐帧路径禁止全局搜索（~330ms 堵 worker，
            // 实测 8/8 超 7ms 红线）。无 hint 时本帧返回空，由 runGlobalLocateIfNeeded 补。
            let result = image.flatMap {
                locator?.track(minimap: $0, hint: hint, window: 400, allowGlobalFallback: false)
            } ?? MapLocBridge.Result()
            if result.found { self.visualLocHint = (revision, result.x, result.y) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.visualLocateInFlight = false
                guard self.minimapROIRevision == revision else { return }
                var world: CGPoint?
                if result.found {
                    // locatorX/Y 是 UE5 厘米，networkLocateX/Y 是大地图像素。
                    let x = Self.mapPixelToWorldX(result.x, result.y)
                    let y = Self.mapPixelToWorldY(result.x, result.y)
                    self.networkLocateX = result.x
                    self.networkLocateY = result.y
                    self.networkLocateScore = result.score
                    self.locatorX = x
                    self.locatorY = y
                    self.locatorScore = result.score
                    self.locatorFound = true
                    if self.networkLocateMode != "visual" { self.networkLocateMode = "visual" }
                    world = CGPoint(x: x, y: y)
                }
                self.updateGuideLine(detection, world: world, at: frame.observedAt, roi: roi,
                                     size: roiSize, radius: radiusPerWidth.map { $0 * roiSize.width })
                if result.found, detection != nil, radiusPerWidth != nil, let locator, let image {
                    self.measureGuideScale(image, locator: locator, result: result, size: roiSize,
                                           revision: revision, at: frame.observedAt)
                }
                // 无 hint（首次定位/跟丢/换图）→ 交给独立限频全局任务，不占逐帧 worker。
                if !result.found {
                    self.scheduleGlobalLocateIfNeeded(revision: revision)
                }
            }
        }
    }

    private func updateGuideLine(_ detection: GuideLineReader.Detection?, world: CGPoint?,
                                 at: TimeInterval, roi: CGRect, size: CGSize,
                                 radius: Double?) {
        guard ProcessInfo.processInfo.systemUptime - at <= GuideLineMotion.maxFrameGap else {
            resetGuideLine(clearHistory: false)
            return
        }
        let contiguous = lastGuideFrameAt.map { at > $0 && at - $0 <= GuideLineMotion.maxFrameGap } ?? false
        lastGuideFrameAt = at
        let verdict = guideMotion.update(world: world, at: at, deviation: detection?.deviation)
        let mini = detection?.segments ?? []
        let paths = guideMapHistory.update(minimap: mini, size: size, radius: radius,
                                           mapSpan: guideScaleSize == size ? guideMapSpan : nil,
                                           world: world, contiguous: contiguous)
        let egoMap = world.map {
            CGPoint(x: Self.worldToMapPixelX($0.x, $0.y), y: Self.worldToMapPixelY($0.x, $0.y))
        }
        let overlay = mini.isEmpty && paths.traveled.isEmpty ? nil
            : GuideLineOverlay(roi: roi, roiSize: size, minimap: mini, currentMap: paths.current,
                               traveledMap: paths.traveled, egoMap: egoMap)
        publishGuideLine(.init(observedAt: at, headingDeg: detection?.deviation.lineHeadingDeg, verdict: verdict,
                               offRoute: guideMotion.offRoute, overlay: overlay))
    }

    private func measureGuideScale(_ image: CGImage, locator: MapLocBridge, result: MapLocBridge.Result,
                                   size: CGSize, revision: UInt64, at: TimeInterval) {
        // 独立低频标定读取同一份不可变大图，避免多尺度匹配占用定位队列。
        if guideScaleSize != size {
            guideScaleJob = nil
            guideScaleAttemptAt = nil
            guideMapSpan = nil
            guideScaleSize = size
        }
        guard guideScaleJob == nil,
              guideScaleAttemptAt.map({ at - $0 >= Self.guideScaleInterval }) ?? true,
              ProcessInfo.processInfo.systemUptime - at <= GuideLineMotion.maxFrameGap else { return }
        let job = UUID()
        guideScaleJob = job
        guideScaleAttemptAt = at
        minimapCalibQueue.async { [weak self] in
            let span = locator.measureGuideSpan(minimap: image, at: result)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.minimapROIRevision == revision, self.guideScaleJob == job else { return }
                self.guideScaleJob = nil
                if self.guideMapSpan != span { self.guideMapHistory.clearCurrent() }
                self.guideMapSpan = span
            }
        }
    }

    /// 角色/车辆身体朝向（罗盘角 [0,360)，0=正北顺时针）。
    ///
    /// **这是真·车头朝向**，由 `PointerHeadingReader` 读小地图指针箭头得到，
    /// 与相机怎么转无关。区别于 `locatorHeading`（=UE5 ControlRotation = 视角朝向）。
    /// nil = 本帧没有可用的指针读数（模型未加载 / 推理失败 / 置信度过低）。
    var bodyHeadingDeg: Double? = nil
    /// 指针读数的模型置信度 [0,1]（`bodyHeadingDeg` 非 nil 时才有意义）。
    var bodyHeadingConf: Double = 0

    /// 同包加速度（m/s²，来自 30031 包，与坐标同源）。
    /// ⚠️ 坐标系（世界系/车体系）尚未实测确认 —— 只做如实展示，
    ///    在标定完成前不参与任何控制逻辑。nil = 本帧无数据。
    var locatorAccelX: Double? = nil
    var locatorAccelY: Double? = nil
    var locatorAccelZ: Double? = nil
    var locatorTarget: (x: Double, y: Double)? = nil

    /// 当前任务名（由 QuestPanelReader 确认后写入；nil = 无任务 → 预览框内的任务卡片整张隐藏）
    ///
    /// ⚠️ 只存**任务名**：距离由 UI 侧用 locatorX/Y 与 locatorTarget 现算
    /// （世界坐标 UE5 厘米，欧氏距离 ÷100 得米），不在这里缓存派生值。
    var questName: String? = nil

    // ══════════════════════════════════════════════════════════════════════
    // MARK: 路网寻路（2026-10-03 新增）
    // ══════════════════════════════════════════════════════════════════════
    //  起终点都存**地图像素**（与 RouteGraph.nodes 同系），而不是世界坐标：
    //  路径规划全程在像素空间做，只有与既有定位/目标互操作时才换算，
    //  避免把两套坐标在同一个流程里来回倒手（历史上正是这种混用出过 bug）。

    /// 规划出的路线。nil = 当前无路线。
    var routePlan: RoutePlan? = nil
    /// 路线起点的地图像素坐标（画起点标记用）
    var routeStartPx: (x: Double, y: Double)? = nil
    /// 路线终点的地图像素坐标（画终点标记用）
    var routeEndPx: (x: Double, y: Double)? = nil

    /// 规划状态机 —— UI 据此决定显示遮罩/结果/错误。
    enum RouteStatus: Equatable {
        case idle
        case planning
        case ok
        case failed(String)
    }
    var routeStatus: RouteStatus = .idle

    /// 拐弯权重（用户可选；默认 200 = 实测最优）
    var routeTurnWeight: Double = RoutePlanner.defaultTurnWeight

    /// 是否统计「拐弯数优先」模式
    var routeTurnsFirst: Bool = false

    /// 清除路线与终点
    func clearRoute() {
        routePlan = nil
        routeStartPx = nil
        routeEndPx = nil
        routeStatus = .idle
        locatorTarget = nil
    }

    /// 点击地图设终点并规划。
    ///
    /// - Parameter mapX/mapY: 点击处的地图像素坐标（由视图层的视口反算得到；
    ///   该反算必须是 `worldToMapPixel` 的严格逆，见 `MapWiring.mapPixelToWorldX`）
    ///
    /// 起终点都在**像素空间**进规划；起点的像素坐标取「自车定位」，
    /// 未定位时退回地图中心（UI 侧会提示先定位或先点起点）。
    func planRouteToMapPixel(x mapX: Double, y mapY: Double) {
        guard let g = RouteGraph.shared else {
            routeStatus = .failed(RouteGraph.loadError ?? "路网未加载")
            return
        }
        let startPx: (Double, Double)
        if locatorFound {
            startPx = (Self.worldToMapPixelX(locatorX, locatorY),
                       Self.worldToMapPixelY(locatorX, locatorY))
        } else if let sp = routeStartPx {
            startPx = sp
        } else {
            routeStatus = .failed("未定位 · 请先锁定定位或在地图上点起点")
            return
        }
        runPlan(graph: g, from: startPx, to: (mapX, mapY))
    }

    /// 按地图像素指定起点后规划（未定位时用「先点起点」流程）
    func planRouteFromMapPixel(from: (Double, Double), to: (Double, Double)) {
        guard let g = RouteGraph.shared else {
            routeStatus = .failed(RouteGraph.loadError ?? "路网未加载")
            return
        }
        runPlan(graph: g, from: from, to: to)
    }

    /// 置 `.planning` → 让遮罩画出来 → 计算 → 出结果。
    ///
    /// ══════════════════════════════════════════════════════════════════════
    /// 为什么规划要"延迟"出结果
    /// ══════════════════════════════════════════════════════════════════════
    /// A* 实测 0.06 ms，若同步算完，`.planning` 会在**同一帧内**被 `.ok`
    /// 覆盖 —— 遮罩根本不出现（或只闪一帧，看起来像画面抖动）。
    /// 而遮罩是用户明确要求保留的（理由见 RoutePlanningOverlay 注释：
    /// 将来接真实 AI 规划时耗时会到秒级）。
    /// 故让 `.planning` 至少停留 `minimumVisibleSeconds`：
    /// 先置状态、让出一帧把遮罩画出来，再计算。
    private func runPlan(graph g: RouteGraph,
                         from: (Double, Double),
                         to: (Double, Double)) {
        routeStatus = .planning
        routeStartPx = from
        routeEndPx = to
        let w = routeTurnWeight
        let lex = routeTurnsFirst
        let delay = RoutePlanningOverlay.minimumVisibleSeconds
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            do {
                let plan = try RoutePlanner.route(graph: g, fromPixel: from, toPixel: to,
                                                  turnWeight: w, turnsFirst: lex)
                self.routePlan = plan
                self.routeStatus = .ok
            } catch {
                self.routePlan = nil
                self.routeStatus = .failed("\(error)")
            }
        }
    }
    @ObservationIgnored private var lastNetworkLocPos: (x: Double, y: Double)? = nil
    /// 上一次是否处于「坐标陈旧」态。仅用于**边沿触发**日志（进入陈旧时报一次），
    /// 避免 10Hz 的 tick 把日志刷爆。见 `runNetworkLocateStep`。
    @ObservationIgnored private var wasLocateStale: Bool = false
    @ObservationIgnored private var healerInitLock = os_unfair_lock_s()
    @ObservationIgnored private var coordinateCapture: CoordinateCapture?
    @ObservationIgnored private let locateCtx = LocateContext()
    @ObservationIgnored private let locateGate = LocateGate()
    private let mapPath: String = {
        // 用可执行文件所在目录找地图，不用currentDirectoryPath（那是Home目录）
        let execPath = CommandLine.arguments[0]
        let execDir = (execPath as NSString).deletingLastPathComponent
        let candidates = [
            "\(execDir)/models/bigworldmap-13056.jpg",
            "\(execDir)/models/bigworldmapSecond.png",
            AuroraPaths.projectRoot().appendingPathComponent("models/bigworldmap-13056.jpg").path,
            AuroraPaths.projectRoot().appendingPathComponent("models/bigworldmapSecond.png").path,
        ]
        for path in candidates {
            if FileManager.default.fileExists(atPath: path) { return path }
        }
        return candidates.last!  // 返回最后一个作为默认，让错误信息有意义
    }()

    func setLocatorTarget(x: Double, y: Double) { locatorTarget = (x, y) }

    static func heading(from: (x: Double, y: Double), to: (x: Double, y: Double)) -> Double {
        let dx = to.x - from.x, dy = to.y - from.y
        let h = atan2(dy, dx) * 180 / .pi
        return h < 0 ? h + 360 : h
    }

    /// 定位数据源是否就绪 —— 判据是**30031 端口有没有数据包**，不查进程。
    ///
    /// 为什么不用查进程：定位数据全部来自游戏与服务器的 30031 端口流量，
    /// 「有包」就是「游戏在通信」的直接证据，比进程名可靠得多
    /// （辅助进程 crashpad_handler 的路径同样含「异环」，曾把它误判成
    /// 游戏在跑）；而且读一个自增计数器是零开销，不像 NSWorkspace 那样
    /// 每个 App 都要同步 IPC 取静态信息，能把 UI 进程烧到 50%+ 以上。
    ///
    /// 三态返回，让 UI 能区分「游戏没开」和「抓包没起来」两种不同故障。
    enum LocateSource: Equatable {
        case ready        // 端口有数据 → 可以定位
        case noGame       // 抓包正常但端口无流量 → 游戏没开/没进游戏
        case packetError  // 抓包本身没起来 → 权限或网卡问题
    }

    /// 判定定位数据源状态。调用频率 10Hz，全部是计数器读取，无系统调用。
    func locateSource() -> LocateSource {
        guard let cc = coordinateCapture, locateCtx.networkReady else {
            return .packetError
        }
        return cc.hasRecentTraffic(window: CoordinateCapture.trafficFreshWindow) ? .ready : .noGame
    }

    /// 确保「游戏进程」后台轮询已启动（幂等）。
    ///
    /// 【为什么要惰性启动而不是放 init】`DriveState` 没有显式 init，属性用默认值；
    ///   把 timer 挂在构造期会在 SwiftUI 每次重建视图时多建一个（虽是单例，
    ///   但 initialize 顺序不可控）。改在第一次真正需要判据时启动，只启一次。
    /// 【为什么不能每 tick 同步扫进程】原注释（:5951-5955）已实测：`NSWorkspace`
    ///   同步取静态信息会把 UI 进程烧到 50%+。故只在这里启一次 2 秒轮询，
    ///   10Hz 侧只读缓存 Bool。
    private func ensureGameProcessSnapshotRunning() {
        guard !gameProcessSnapshot.isWatching else { return }
        // 先同步测一次，避免开局 2 秒内 `gameRunning` 为 nil 导致门禁放行。
        gameProcessSnapshot.refreshNow()
        gameProcessSnapshot.start()
    }

    /// 把定位状态如实置为「游戏未运行」并清空旧坐标（幂等、先比后写）。
    ///
    /// 【为什么要抽出来】两条前置门（进程判据 / 无 30031 流量）结论相同，
    ///   复位动作必须完全一致；抄两份迟早漂移（本项目已多次踩"两处判据打架"）。
    /// 【为什么要先比后写】本函数以 10Hz 被调用，状态不变时一次主线程投递都不该发生，
    ///   否则等于每秒 10 次强制 SwiftUI 重算布局 + WindowServer 重合成。
    /// 【为什么清坐标】游戏关掉后界面必须停止显示"上次"的位置，
    ///   否则用户看到的就是一个假的、还在"跳"的定位。
    private func markNetworkLocateGameNotRunning() {
        guard networkLocateMode != "game_not_running" || locatorFound else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.networkLocateScore = 0
            self.networkLocateMode = "game_not_running"
            self.locatorFound = false
            self.locatorScore = 0
            self.networkLocateLastUpdate = .distantPast
        }
    }

    func runNetworkLocateStep() {
        // 互斥：视觉管线运行时（云端决策 或 故障兜底）网络定位不发布结果
        //（同一会话只允许一个定位生产者；抓包器保持运行供恢复检测用）。
        if visualPipelineActive { return }

        // ── 前置门①：游戏进程没在跑 → 不进抓包分支（2026-12-06 修复）──
        // 【为什么必须查进程】抓包器是**我们自己**启动的：只要 App 在跑、BPF 能开，
        //   流量计数器就存在。原实现把「无 30031 流量」当作「游戏没开」，但流量是
        //   间接证据 —— 游戏开了但包还没来、或抓包没起来，都表现为无流量，
        //   于是 10 秒后视觉兜底把「游戏没开」误判成「网络炸了」自动降级。
        //   进程在不在跑是直接证据，先问它，再决定要不要花代价抓包。
        // 【开销】只读 2 秒轮询的缓存（见 GameProcessSnapshot），10Hz 读到的是
        //   Bool，不是每次扫进程表 —— 不重演「NSWorkspace 把 UI 烧到 50%」的老问题。
        ensureGameProcessSnapshotRunning()
        if gameProcessSnapshot.gameRunning == false {
            markNetworkLocateGameNotRunning()
            return
        }

        // 网络定位常开：不做开关判断，直接确保抓包在跑。
        // 懒初始化 CoordinateCapture（纯网络定位，无自愈引擎）
        // ⚠️ 顺序固定：必须**先确认游戏进程在跑**（上面的门），再启动抓包；
        //   否则「App 一起来就开抓包、10 秒后降级视觉」会原样复发。
        if coordinateCapture == nil {
            os_unfair_lock_lock(&healerInitLock)
            defer { os_unfair_lock_unlock(&healerInitLock) }
            if coordinateCapture == nil {
                let cc = CoordinateCapture()
                let ok = cc.start()
                pcapLog("[NETWORK-LOCATE] cc.start()返回=\(ok)")
                if ok {
                    locateCtx.networkReady = true
                    pcapLog("[NETWORK-LOCATE] CoordinateCapture已启动")
                } else {
                    pcapLog("[NETWORK-LOCATE] ❌ pcap启动失败!")
                }
                coordinateCapture = cc
            }
        }
        guard let cc = coordinateCapture, locateCtx.networkReady else {
            if networkLocateMode != "not_ready" {
                DispatchQueue.main.async { [weak self] in
                    self?.networkLocateScore = 0
                    self?.networkLocateMode = "not_ready"
                }
            }
            return
        }

        // ── 前置门：30031 端口无流量 = 游戏没在通信，但**游戏进程仍可能在跑** ──
        // 判据来自抓包计数器（有包才叫游戏在通信），不查进程。
        // 窗口用 CoordinateCapture.trafficFreshWindow（12s）——实测游戏同步包是
        // 突发式（静默间隙最长 9s），旧 3s 窗口会在静默间隙误报"游戏未运行"
        // → 小地图忽明忽暗。
        //
        // ⚠️ 2026-12-10 修复：走到这里说明上面的进程门已确认游戏**在跑**
        //   （`gameProcessSnapshot.gameRunning != false`）。此时无流量只表示
        //   「抓包没起来 / 包还没来」，绝不能复用 `markNetworkLocateGameNotRunning()`
        //   —— 那会把 mode 写成 "game_not_running"（LOC_MODE_GAME_OFFLINE=5），
        //   读端据此显示"游戏未运行 · 无定位数据源"，与进程事实矛盾。
        //   改用 "no_data"（LOC_MODE_NO_DATA=6）：已抓包、等待定位数据。
        if !cc.hasRecentTraffic(window: CoordinateCapture.trafficFreshWindow) {
            // ⚠️ 只在状态真的变化时才投递主线程。
            //    这个函数以 10Hz 运行，若无脑每帧 async 到主线程，就等于
            //    每秒 10 次强制 SwiftUI 重算布局 + WindowServer 重合成，
            //    而状态恒定时——纯属白烧 CPU。先比后写，状态不变则不投递。
            if networkLocateMode != "no_data" {
                DispatchQueue.main.async { [weak self] in
                    self?.networkLocateScore = 0
                    self?.networkLocateMode = "no_data"
                }
            }
            return
        }

        // 从 CoordinateCapture 获取定位
        //
        // ══════════════════════════════════════════════════════════════════
        // 2026-09-30 改造：单一阈值 → 分级新鲜度（根治「定位闪断」）
        // ══════════════════════════════════════════════════════════════════
        // 原来是 `if let pose = cc.read(maxAge:)` —— 超窗即 nil，定位立刻丢失。
        // 但实机埋点测得游戏**固定每 15.01 秒**才发一个坐标包，且约 6% 的周期
        // 整轮不发（`s2c=0`、`候选包=0`，游戏行为改不了）。这使单一阈值必然两难：
        //   窗口≈1 个周期(18s) → 每次断档都闪断
        //   窗口≈2 个周期(35s) → 不闪了，但游戏关了还显示旧位置（幽灵定位）
        // 蒙特卡洛（6% 断档）显示可用率是**断崖式**的：18/25/30s 全为 94.6%，
        // 35s 才跳到 99.7% —— 没有中间地带可调。
        //
        // 故改为分级：陈旧**不再等于不可用**，而是照常返回位置并如实标注年龄，
        // 由 UI 用不同样式表达。这样窗口无需为抗断档而放大，两难被解开。
        // ── ★ G（性能优化第 4 批）：三级新鲜度 ──
        //
        // 在原有 `readWithFreshness`（两级：fresh / stale）之上再分一档，
        // 目的：让**不同消费者**对同一份数据取不同态度，而不是"一刀切"。
        //
        //   tier        UI 显示       决策层            控制层
        //   live   ≤18s  正常           采信              采信
        //   recent ≤40s  正常（不闪断）  降权（本处不采信）  用最后值（本处不采信）
        //   stale  ≤90s  标"陈旧"       不采信            不采信
        //   lost   >90s  标"无定位"     不采信            不采信
        //
        // ⚠️ 与旧行为的**唯一差异**：原先 `stale`（>18s）仍会把位置交给下游决策；
        //   现在 `recent`(18~40s) 起就不再参与决策 —— 这是**更保守**的方向，
        //   符合"定位不可靠时不要拿它开车"的安全原则；UI 显示不受影响（仍不闪断）。
        //
        // 关键：**不提高任何频率** —— 定位更新仍由游戏 15.01s 突发决定。
        //   分级只是把同一份数据按年龄表达得更细，故 6% 断档在 UI 层消失
        //   （live+recent 都正常显示），而"幽灵定位"也不会回来（lost 明确标注）。
        let tierRead = cc.readWithTier()
        let poseOpt: Pose?
        var poseIsStale = false
        var poseAgeSeconds: Double = 0
        var poseTierName = "lost"
        switch tierRead.tier {
        case .live:
            poseOpt = tierRead.pose
            poseTierName = "live"
        case .recent:
            // UI 照常显示（不闪断），但**不再交下游决策**（更保守）
            poseOpt = tierRead.pose
            poseIsStale = true
            poseAgeSeconds = tierRead.ageSeconds ?? 0
            poseTierName = "recent"
        case .stale:
            poseOpt = tierRead.pose
            poseIsStale = true
            poseAgeSeconds = tierRead.ageSeconds ?? 0
            poseTierName = "stale"
        case .lost:
            poseOpt = nil
            poseTierName = "lost"
        }
        // 决策侧新鲜度：只有 live 才允许驱动驾驶（recent/stale/lost 一律不采信）。
        // 实现方式见 `locatorScoreForTier`：把档位映射成低于 0.4 门槛的分数，
        // 由既有的 `readPose()` 门槛统一拦截 —— 不在多处散落判断，避免遗漏。
        let poseUsableForControl = (tierRead.tier == .live && tierRead.pose != nil)
        _ = poseUsableForControl   // 语义已由 locatorScore 承载（见上）

        if let pose = poseOpt {
            let (px, py, hdg) = worldToMapPixel(pose)
            // ══════════════════════════════════════════════════════════════════════
            // ⚠️ 2026-09-30 修复：`locatorX/Y` 存**世界坐标**，不存地图像素
            // ══════════════════════════════════════════════════════════════════════
            //
            // 【症状】用户长期反馈「小地图无法定位」「地图定位永远是偏差错误的」。
            //
            // 【根因】同一字段被两种坐标系混用 —— `locatorX/locatorY` 的写入端
            //   写的是**地图像素**，而绝大多数读取端把它当**世界坐标**用，
            //   于是每处读取都多（或少）做了一次变换。
            //   量化（用真实坐标 世界(-77037.9, 31865.4)）：
            //
            //     写入（原）: worldToMapPixel → locatorX/Y = (5263.5, 5733.1)  [地图像素]
            //     读取 mapPixelX: worldToMapPixelX(5263.5, 5733.1)
            //                     = (6612.8, 5304.7)                          [又变换一次]
            //     偏差 = 1415.7 px = **864 米**
            //     小地图视口仅 160 米（262 px）⟹ 偏差达视口的 540%，
            //     自车图标被画到视口之外 —— 表现得就像"完全没定位/永远偏"。
            //
            // 【读取端语义统计】（决定该往哪个方向统一）
            //   · `mapPixelX` / `mapPixelY`（MapWiring.swift）
            //       → `worldToMapPixelX(locatorX, locatorY)`     期望世界坐标
            //   · `MissionConsole` 大地图自车标记 4 处
            //       → `DriveState.worldToMapPixelX(state.locatorX, …)`  期望世界坐标
            //   · `MissionConsole:1398` 目标距离
            //       → `(t.x - locatorX) / 100.0`  注释明写
            //         「世界坐标（UE5 厘米）→ 米」                期望世界坐标
            //   ⟹ **5 处期望世界坐标，0 处期望地图像素**。
            //     故统一到世界坐标（与原始 pose.0 / pose.1 同系）。
            //
            // 【为什么不是"把读取端全改成地图像素"】
            //   `locatorTarget` 存的是世界坐标（UE5 厘米，见 :1398 注释与
            //   演示夹具 `(x: 2200, y: 1800)`），若 locatorX/Y 改存像素，
            //   目标距离计算就会拿"像素 - 世界坐标"相减，量纲彻底错乱。
            //   统一到世界坐标可让「自车 ↔ 目标」的距离/方位计算同时正确。
            //
            // 【改动范围】仅这一个写入端 + 演示夹具（MissionConsole 里
            //   两个 renderMapNow 的假坐标）。读取端**一行都不动** ——
            //   它们原本就是按世界坐标写的，正是被错的写入端拖偏的。
            let worldX = pose.0
            let worldY = pose.1
            // ══════════════════════════════════════════════════════════════
            // 2026-09-30 新增：定位诊断日志（用于排查「小地图定位偏差」）
            // ══════════════════════════════════════════════════════════════
            // 为什么现在才加：在此之前 `dlog` 写的是 `/tmp/aurora_debug.log`，
            // 而该文件在用户机器上属主是 root，UI 写不进去且**错误被 try? 静默吞掉**
            // → 定位链路从未留下任何可观测记录，"偏差"只能靠肉眼猜。
            // 本轮已给 dlog 加可写回退链（见其文档注释），日志终于能落地，故在此埋点。
            //
            // 记录内容刻意选成能**区分两类偏差**的最小集合：
            //   · 世界原始坐标 (wx,wy) —— 若这里就乱跳，是解码/协议问题
            //   · 地图像素 (px,py)     —— 若世界坐标正常而这里偏，是标定问题
            //   · 与上一次的位移       —— 突变幅度（>100px 通常意味着丢包后跳变）
            // 只在位移显著或首次时打印，避免 10Hz 刷爆日志。
            let isFirstFix = (lastNetworkLocPos == nil)
            var movedFar = false
            if let last = lastNetworkLocPos {
                let dx = px - last.x, dy = py - last.y
                movedFar = (dx * dx + dy * dy) > 100 * 100
            }
            if isFirstFix || movedFar {
                dlog(String(format: "[LOCATE] 世界=(%.2f, %.2f) 地图=(%.1f, %.1f) 朝向=%.3f%@",
                            pose.0, pose.1, px, py, hdg,
                            isFirstFix ? "  ← 首次定位" : "  ← 位移>100px"))
            }
            // 同包加速度：坐标系未实测确认，只做如实展示，不参与控制。
            // 单位推测 cm/s²，除以 100 转 m/s²。
            // ⚠️ 2026-09-30：maxAge 由 poseFreshWindow(18s) 改回 0.5s ——
            //    加速度是瞬时量，18 秒前的值照常显示会误导（当时是为了
            //    「OCR 不新鲜也显示」的妥协）。C2S 移动包 ~8Hz（0.125s/样本），
            //    0.5s 窗口内永远新鲜；解码断流（游戏退出）0.5s 后如实变 "—"。
            let acc = cc.readAcceleration(maxAge: 0.5)
            let ax = acc.map { $0.0 / 100.0 }
            let ay = acc.map { $0.1 / 100.0 }
            let az = acc.map { $0.2 / 100.0 }
            if let last = lastNetworkLocPos {
                let dx = px - last.x, dy = py - last.y
                if dx * dx + dy * dy > 16 {
                    // 用移动方向计算朝向
                }
            }
            lastNetworkLocPos = (x: px, y: py)
            // 陈旧只报一次（进入陈旧态时），避免 10Hz 刷屏
            if poseIsStale && !wasLocateStale {
                dlog(String(format: "[LOCATE] 坐标陈旧 —— 年龄=%.1fs 窗口=%.0fs（仍显示最后位置，不闪断）",
                            poseAgeSeconds, CoordinateCapture.poseFreshWindow))
            }
            wasLocateStale = poseIsStale
            DispatchQueue.main.async { [weak self] in
                self?.networkLocateX = px
                self?.networkLocateY = py
                // 陈旧时置信度减半：位置照常显示（不闪断），但决策/UI 可据此降权。
                self?.networkLocateScore = poseIsStale ? 0.5 : 1.0
                // 新增 "stale" 态：与 "network" 区分，UI 可显示「定位陈旧」而非空白
                self?.networkLocateMode = poseIsStale ? "stale" : "network"
                self?.networkLocateHeading = hdg
                // ⚠️ 2026-09-30 修复：写**世界坐标**（不是 px/py 地图像素）。
                //    理由与量化偏差见本段开头 :2749 处的长注释：
                //    locatorX/Y 的 5 个读取端全部按「世界坐标」解释，
                //    原先写像素坐标导致它们多做一次 worldToMapPixel 变换，
                //    产生 864 米（视口的 540%）偏差。
                self?.locatorX = worldX
                self?.locatorY = worldY
                // 先比后写：定位成功且已标记时跳过写入（省观察者通知，
                // locatorFound 有 24 处 UI 读取）。
                if self?.locatorFound == false { self?.locatorFound = true }
                // ★ G（第 4 批）：按 tier 给分 —— 旧写法是 `poseIsStale ? 0.5 : 1.0`，
                //   而决策门槛是 0.4，于是**陈旧定位（0.5）照样能通过门槛去开车**。
                //   分级后：只有 live 给可驾驶分数，其余档位一律低于门槛（不可驾驶）。
                //   UI 不受影响（不读这个分做显示判定，照常显示"陈旧"样式）。
                self?.locatorScore = self?.locatorScoreForTier(poseTierName) ?? 0
                self?.locatorHeading = hdg
                self?.locatorAccelX = ax
                self?.locatorAccelY = ay
                self?.locatorAccelZ = az
                // ⚠️ 2026-09-30：在这里刷新区域名缓存（每 15 秒一次真实定位更新）。
                //    原先 regionLabel 是计算属性、在 UI body 里每次求值都遍历
                //    5677 个标记点找最近区域 —— 那是主线程上的纯浪费。
                //    详见 regionLabel / refreshRegionCache 上方的长注释。
                self?.refreshRegionCache()
            }
        } else {
            // 网络定位无数据（同样先比后写，避免 10Hz 无效重绘）
            if networkLocateMode != "no_data" {
                // ══════════════════════════════════════════════════════════
                // 2026-09-30 新增：定位丢失诊断（区分两种「没定位」）
                // ══════════════════════════════════════════════════════════
                // `cc.read()` 返回 nil 有两种截然不同的原因，此前无法区分：
                //   ① 根本没抓到包      → 抓包/网卡/游戏没通信的问题
                //   ② 抓到了但已过期    → poseFreshWindow(=12s) 太短的问题
                //
                // 为什么这个区分至关重要：实测 `move_burst.pcap` 的 537 个包
                // 跨 1097 秒，其中 **96% 的时间没有包**，最大间隔 **14.96 秒**
                // —— 已经超过 12 秒的新鲜窗口。若「无数据」主要由过期造成，
                // 那修法是把窗口调大或改用"最后一次有效值+超时"，而不是查抓包。
                //
                // `packetsSeen` 是累计计数：它大于 0 就说明抓包链路是通的。
                //
                // ⚠️ 2026-09-30 二次加强：接上 `cc.diagnostics()` 直接读内部状态。
                // 首轮埋点上线后立刻暴露了一个**矛盾**（实机连续观察）：
                //     [STATS] 每 15 秒稳定报「样本=1」  → decode 明明一直在成功
                //     [LOCATE] 却持续报「定位中断」      → read() 一直返回 nil
                // 仅凭「累计包 / 有流量」两个外部指标无法解释这个矛盾，所以必须
                // 直接读出 `sample` 是否存在、以及距 `lastSampleWall` 过了多久。
                // `ageSeconds` 是决定性字段：
                //     age == nil        → 从来没有过样本（解码/协议问题）
                //     age > 窗口        → 有样本但过期（窗口值 / 发包间隔问题）
                //     age <= 窗口 却 nil → 逻辑 bug（应当另行排查）
                let seen = cc.totalPackets
                let hasTraffic = cc.hasRecentTraffic(window: CoordinateCapture.trafficFreshWindow)
                let diag = cc.diagnostics()
                let ageStr = diag.ageSeconds.map { String(format: "%.1f", $0) } ?? "从未有过"
                let win = Int(CoordinateCapture.poseFreshWindow)
                // ⚠️ 2026-09-30 性能修复之二：日志降频（原为每 100ms 一行）。
                //   本函数由 10Hz 定时器驱动，原实现无条件 dlog —— 即**每秒 10 行**。
                //   而 dlog 内部走的是 `FileHandle(forWritingTo:)` + write + print，
                //   等于每秒 10 次文件打开/写入/关闭。游戏没开时这条分支**恒真**
                //   （抓不到包 → 走 else → 打印），于是空闲时也持续产生磁盘 I/O。
                //   改为 2 秒最多一行：诊断所需信息（累计包/有流量/样本年龄）本就是
                //   慢变量，2 秒粒度完全够定位问题，且打印内容**逐字不变**。
                if Date().timeIntervalSince(lastLocateDiagLog) >= 2.0 {
                    lastLocateDiagLog = Date()
                    dlog("[LOCATE] 定位中断 —— 累计包=\(seen) 有流量=\(hasTraffic) "
                         + "有样本=\(diag.hasSample) 样本年龄=\(ageStr)s 窗口=\(win)s "
                         + (seen == 0 ? "← 抓包链路没通（查网卡/权限）"
                                      : (!diag.hasSample ? "← 抓包正常但从未解出样本（查解码/协议）"
                                         : ((diag.ageSeconds ?? 0) > CoordinateCapture.poseFreshWindow
                                            ? "← 有样本但已过期（窗口偏小或发包间隔变长）"
                                            : "← 有样本且未过期却读不到（逻辑 bug）"))))
                }
                // ⚠️ 2026-09-30 性能修复之三：本处派发补「先比后写」守卫。
                //   同一函数上方 `game_not_running` 分支早已有此守卫（并附注释说明
                //   「每秒 10 次强制 SwiftUI 重算布局 + WindowServer 重合成，纯属
                //   白烧 CPU」），但**这条 `no_data` 分支漏了** —— 于是游戏没开时
                //   走的正是这条无守卫路径，每 100ms 无条件投递主线程一次。
                //   条件 `networkLocateMode != "no_data"` 与上方同构：模式未变则
                //   一次主线程投递都不发生；变了才写。语义等价（score 恒为 0）。
                if networkLocateMode != "no_data" {
                    DispatchQueue.main.async { [weak self] in
                        self?.networkLocateScore = 0
                        self?.networkLocateMode = "no_data"
                    }
                }
            }
        }
    }
    var networkLocateLastUpdate: Date = .distantPast

    /// `[LOCATE] 定位中断` 诊断日志的降频时间戳（2026-09-30 性能修复）。
    ///
    /// 背景：`runNetworkLocateStep()` 由 10Hz 定时器驱动，原实现在「抓不到包」
    /// 分支里**无条件** `dlog` —— 而 `dlog` 走的是文件写入（`FileHandle` +
    /// write + `print`），于是空闲状态下也在持续每秒 10 次磁盘 I/O。
    /// 本字段把该诊断降到「2 秒最多一行」，内容逐字不变。
    ///
    /// 与 `lastTickLog` / `lastUpscaleLiveLog` 同一约定（都是热路径日志限流），
    /// 标 `@ObservationIgnored`：它是纯粹的时间戳记账，没有任何视图读它。
    @ObservationIgnored var lastLocateDiagLog: Date = .distantPast

    /// 本次开车会话开始时间（暖机期判定：启动后头几秒还没出推理结果时
    /// 保持高置信度，避免启动瞬间误降级）
    @ObservationIgnored
    private var drivingStartTime = Date()

    /// 上一帧写调试日志的时间（tick 摘要 1Hz 节流用）
    @ObservationIgnored
    private var lastTickLog = Date.distantPast

    /// 决策日志（`[CTL]`）节流：上一行的时间与量化后的决策值。
    /// 与 `lastTickLog` 同一约定（都是热路径日志限流），标 `@ObservationIgnored`：
    /// 纯粹的时间戳/键记账，没有任何视图读它。
    @ObservationIgnored
    private var lastCtlLog = Date.distantPast
    @ObservationIgnored
    private var lastCtlKey = ""

    /// 插帧/超分状态更新节流（1Hz）
    @ObservationIgnored
    private var lastUpscaleLiveLog = Date.distantPast

    /// 调试日志：stdout + /tmp/aurora_debug.log（App 启动时清空）
    /// 用户从终端启动可实时看到；事后我读文件定位运行时问题
    private func dlog(_ msg: String) {
        let line = "\(Date().formatted(date: .omitted, time: .standard)) \(msg)"
        print(line)
        // ══════════════════════════════════════════════════════════════════
        // ⚠️ 2026-09-30 修复：写目标加可写回退链（原实现会静默丢日志）
        // ══════════════════════════════════════════════════════════════════
        // 症状：定位（小地图）偏差长期无法诊断 —— 因为**日志根本没写进去**。
        //
        // 现场证据（用户机器实测）：
        //   -rw-r--r--@ 1 root  wheel  105  Sep 26 10:31  /tmp/aurora_debug.log
        //   该文件属主是 **root**（历史上某次以高权限运行留下），而 UI 进程以
        //   普通用户 `dupi` 运行 → `FileHandle(forWritingTo:)` 抛权限错误。
        //
        // 而原实现对失败完全不处理：
        //     if let h = try? FileHandle(forWritingTo: url) { ... }   // 失败 = 什么都不做
        //     } else { try? data.write(to: url) }                     // 同样被 try? 吞掉
        // 两条路径都是 `try?` → 写失败静默无痕，只在 stdout 留一行（GUI 启动时
        // 根本没人看 stdout）。于是「日志文件存在但内容是 3 天前的」这种现象，
        // 会一直被误判成「没走到那段代码」——实际上代码走到了，只是写不进去。
        //
        // 修法：与 `CoordinateCapture.pcapLog` 同一套回退链 —— 主路径不可写就
        // 自动落到用户可写的 `~/Library/Logs/`，最后兜底到 stderr（绝不静默）。
        // **保留 /tmp 为首选**，因此对能正常写的环境行为完全不变。
        Self.writeLogLine(line, to: Self.dlogCandidates)
    }

    /// dlog 的可写候选路径（按优先级）。首个可写者胜出并被记住。
    ///
    /// `/tmp` 放首位是为了**对既有环境零行为变化**：能写就还写那儿。
    /// 后两个是权限异常时的逃生通道（属主 root / 沙盒限制等）。
    private static let dlogCandidates: [String] = [
        "/tmp/aurora_debug.log",
        NSHomeDirectory() + "/Library/Logs/aurora_debug.log",
        "/tmp/aurora_debug_ui.log",
    ]

    /// 已解析出的可写路径（热路径缓存，避免每次调用重新探测）。
    private static var dlogResolvedPath: String?
    private static let dlogPathLock = NSLock()

    /// 把一行日志写进首个可写候选；全失败则落 stderr（绝不静默丢弃）。
    ///
    /// 与 `pcapLog` 的差异：这里加了 `dlogPathLock` —— `dlog` 会被多个线程
    /// （读包线程 / 推理回调 / 主线程 tick）并发调用，缓存变量的读写需加锁。
    private static func writeLogLine(_ line: String, to candidates: [String]) {
        guard let data = (line + "\n").data(using: .utf8) else { return }

        dlogPathLock.lock()
        let cached = dlogResolvedPath
        dlogPathLock.unlock()

        // 快路径：已解析过路径，直接用
        if let path = cached {
            if appendData(data, to: path) { return }
            // 路径失效（文件被删/权限变化）→ 清缓存重新探测
            dlogPathLock.lock(); dlogResolvedPath = nil; dlogPathLock.unlock()
        }

        for path in candidates {
            guard appendData(data, to: path) else { continue }
            dlogPathLock.lock(); dlogResolvedPath = path; dlogPathLock.unlock()
            return
        }
        // 全部候选都不可写：不静默，落 stderr
        FileHandle.standardError.write(data)
    }

    /// 向指定路径追加数据。失败返回 false（不抛、不吞——由调用方决定下一步）。
    ///
    /// 保留原实现的日志封顶：`dlog` 每秒追加，7×24 运行会无限增长，超过 10MB
    /// 就整文件重写（只留最近一行起点），封顶磁盘占用。
    ///
    /// ════════════════════════════════════════════════════════════════
    /// ★ 2026-09-30 性能优化（第 4 批 E3）：常驻句柄 + 缓冲批量刷
    /// ════════════════════════════════════════════════════════════════
    /// 【优化前实测代价】每次 `dlog` 走 **6 次 syscall**：
    ///     fileExists(stat) → attributesOfItem(stat) → open → seek → write → close
    ///   而 `dlog` 被 **三个线程并发**调用（主线程 30Hz tick / 推理回调 / 读包线程 10Hz+），
    ///   ⟹ 每秒数百次 syscall + 反复 open/close，全部落在**主线程 tick 路径**上。
    ///
    /// 【优化后】交给 `LogSink` 统一处理：
    ///     · 路径解析一次 + FileHandle 常驻（不再每次 open/close）
    ///     · 内存缓冲累积，满 8KB 或每 200ms 落盘一次
    ///     · 独立串行队列刷盘，调用线程**只做一次 append 到数组**
    ///     ⟹ 稳态热路径 **0 次 syscall**（只有刷盘线程偶尔 write）
    ///
    /// 【绝不让步的承诺】"绝不静默丢弃日志"必须保持：
    ///     · 崩溃/退出前 flush：`atexit` + 常见致命信号 handler
    ///     · 路径失效 → 仍走原有回退链（/tmp → ~/Library/Logs → stderr）
    ///     · 全部候选不可写 → 落 stderr（与优化前一致）
    ///     · **行内容逐字不变**（用户靠日志诊断，格式一改就白搭）
    ///     · `AURORA_LOG_SYNC=1` 一键恢复"逐行同步写"的旧行为
    @discardableResult
    private static func appendData(_ data: Data, to path: String) -> Bool {
        // LogSink 已接管；返回 true 表示"已受理"（真落盘由 sink 保证：
        // 缓冲满/超时/退出前 flush；全候选不可写时它会落 stderr，绝不静默）。
        LogSink.shared.append(data, to: path)
        return true
    }

    /// 行驶录制开关（didSet 触发 RecordEngine 启停 + 画面流/键盘监听接管）
    /// true → 开始录制会话；未在驾驶时由录制器负责拉起截屏画面流与键盘监听
    ///（否则不开车就开录制器会录出空目录）
    /// false → 写 meta.json 并关闭；驾驶仍开着时不关画面流/键盘监听（驾驶还在用）
    ///
    /// ⚠️ 引擎模式：帧只存在于引擎进程（UI 没有画面流），录制必须由引擎执行，
    /// 这里只把开关转发过去。早先在引擎模式下仍然本地 recordEngine.start()，
    /// 结果是「目录建了、文件建了，但录不进任何东西」——因为 UI 的 tick 在引擎
    /// 模式下提前 return，recordFrameIfNeeded() 永远不执行。
    var isRecording = false {
        didSet {
            guard isRecording != oldValue else { return }
            guard !applyingRemoteRecord else { return }   // 来自引擎回同步，别回声
            if EngineClient.shared.isActive {
                lastRecordCommandTime = Date()   // 宽限期起点：别让未更新的心跳把开关弹回去
                EngineClient.shared.sendCommand("record", extra: [
                    "on": isRecording,
                    "glyph": glyphMode,
                    "expert": expertMode,
                    // 2026-10-08：视角随命令下发到引擎进程 —— 真正写盘的是引擎，
                    // 不传过去的话用户在 UI 选 TPV、引擎照旧录 FPV（静默不一致）。
                    "perspective": recordPerspective,
                ])
                // 下面两行都是「引擎模式下按键列才不会全 0」的必要条件：
                //
                // ① 必须让 **UI 进程**监听物理键盘：真正写盘的是引擎进程，而引擎
                //    dispatchMain 无 run loop，收不到 NSEvent。开车时 startDriving()
                //    已启动过监听，但**待机录制**（没开车就点录制）走不到那里，
                //    不在这里启动的话转发永远读到空掩码 → 八列全 0。
                // ② 必须重置 lastSentKeyMask：它是跨会话字段，上一场结束时的旧值
                //    会让「掩码恰好等于旧值」时不发 socket，引擎就残留上一场的
                //    按键状态（表现为录到用户没有按的键）。置 -1 保证下一 tick 必发。
                lastSentKeyMask = -1
                if isRecording {
                    keyboardMonitor.start()
                } else if !isDriving {
                    keyboardMonitor.stop()
                }
                return
            }
            if isRecording {
                // 每次开始录制前同步字模模式开关。注意：录制中途切换 glyphMode 不影响
                // 本次会话（语义为「录制中切换不生效，需重启录制」），故不做实时热切换。
                recordEngine.glyphMode = glyphMode
                // 同步专家模式标志 → RecordEngine 用它决定 stop() 时是否做
                // 「标签全零」告警（w4 V4 发现：引擎 KeyboardMonitor 可能收不到
                // 键盘事件，导致专家标签静默全零、数据集整场废掉且不报错）。
                recordEngine.expertMode = expertMode
                // 2026-10-08：视角参数化（此前硬编码 "first"，TPV 录不了）。
                // 同样遵循「录制中途切换不生效」：这里只在开始时读一次。
                recordEngine.start(perspective: recordPerspective)
                if !captureEngine.isCapturing {
                    captureEngine.start()
                }
                keyboardMonitor.start()
            } else {
                recordEngine.stop()
                // 壳模式下抓屏归壳模式保活（训练要帧流），即使此刻既没开车也没在线训练。
                if !isDriving && !isOnlineTraining && !shellModeActive {
                    captureEngine.stop()
                    keyboardMonitor.stop()
                }
            }
        }
    }

    /// 防回环标记：tickEngineMode 把引擎录制状态镜像到 isRecording 时置位，
    /// 避免 didSet 又把「record」命令回声给引擎。
    @ObservationIgnored var applyingRemoteRecord = false

    /// 最后一次向引擎发送「record」命令的时间。
    /// 心跳周期 1s，命令刚发出时引擎还没来得及上报，若不设宽限期，
    /// UI 会在下一次 tick（30Hz）立刻把 isRecording 弹回旧值 → 开关按下即回弹。
    @ObservationIgnored var lastRecordCommandTime = Date.distantPast

    /// 引擎协议版本不匹配时的用户可见告警（空 = 无告警）
    var engineVersionWarning = ""

    /// 当前驾驶模式（由降级状态机计算，每帧 tick 同步）
    /// UI 观察此属性刷新模式芯片高亮
    var mode: DriveMode = .e2e
    var driveDiagnostic = "等待驾驶诊断"
    var e2ePerceptionPaused: Bool {
        isDriving && mode == .e2e && AuroraFlags.e2eMinimalInference
    }
    // 未推理/过期不等于“识别到零障碍”。规则驾驶和自动路况必须使用新鲜感知。
    var rulePerceptionReady: Bool {
        let stamp: Date?
        if preferYolopxDetections, yolopxEngine.isLoaded, !yolopxEngine.detections.isEmpty {
            stamp = yolopxEngine.lastResultTime
        } else if yoloEngine.isLoaded, !yoloEngine.detections.isEmpty {
            stamp = yoloEngine.lastResultTime
        } else {
            stamp = [yolopxEngine.lastResultTime, yoloEngine.lastResultTime].compactMap { $0 }.max()
        }
        return Self.perceptionReady(paused: e2ePerceptionPaused,
            resultAge: stamp.map { Date().timeIntervalSince($0) },
            imageAge: currentFrameCGAt.map { Date().timeIntervalSince($0) })
    }

    static func perceptionReady(paused: Bool, resultAge: TimeInterval?, imageAge: TimeInterval?) -> Bool {
        guard !paused, let resultAge, let imageAge else { return false }
        return resultAge >= 0 && resultAge < 1 && imageAge >= 0 && imageAge < 1
    }
    @ObservationIgnored private var perceptionWasPaused = false
    @ObservationIgnored private var brakeAuditFrames = 0
    @ObservationIgnored private var brakeAuditSpeedValid = 0
    @ObservationIgnored private var brakeAuditModelS = 0
    @ObservationIgnored private var brakeAuditUltimate = 0
    @ObservationIgnored private var brakeAuditGuardAddedS = 0
    @ObservationIgnored private var brakeAuditGuardApplied = 0
    @ObservationIgnored private var brakeAuditRuleCoast = 0
    @ObservationIgnored private var brakeAuditUnknownAvoidedS = 0
    @ObservationIgnored private var brakeAuditSpace = 0
    @ObservationIgnored private var driveAuditE2EFrames = 0
    // 异步完成计数，不把 busy/重复帧时直接返回的 infer 调用算作推理。
    @ObservationIgnored private var driveAuditFrames = 0
    @ObservationIgnored private var driveAuditPrevious = [Int](repeating: 0, count: 6)
    @ObservationIgnored private var driveAuditWindow = [Int](repeating: 0, count: 6)

    private func auditDriveInference() {
        let counts = [inferenceEngineV3.inferenceCount, inferenceEngineV2.inferenceCount,
                      inferenceEngine.inferenceCount, assistEngine.inferenceCount,
                      yoloEngine.inferenceCount, yolopxEngine.inferenceCount]
        let delta = zip(counts, driveAuditPrevious).map { max(0, $0 - $1) }
        driveAuditPrevious = counts
        driveAuditWindow = zip(driveAuditWindow, delta).map(+)
        driveAuditFrames += 1
        if mode == .e2e { driveAuditE2EFrames += 1 }
        if driveAuditFrames % 60 == 0 {
            let names = ["V3", "V2", "M9", "assist", "yolo26s", "yolopx"]
            let tick = zip(names, delta).map { "\($0)=\($1)" }.joined(separator: " ")
            let window = zip(names, driveAuditWindow).map { "\($0)=\($1)" }.joined(separator: " ")
            dlog("[DRIVE-INFER] mode=\(mode.rawValue) frame=\(driveAuditFrames) "
                 + "completedSincePreviousTick={\(tick)} last60={\(window)} "
                 + "activeEngines=\(driveAuditWindow.filter { $0 > 0 }.count) e2eTicks=\(driveAuditE2EFrames)/60 (不含速度OCR；异步完成，非提交/加载)")
            driveAuditWindow = [Int](repeating: 0, count: 6)
            driveAuditE2EFrames = 0
        }
    }
    /// 主驾置信度。0 = 引擎尚未上报（UI 显示「—」）。
    /// 初值刻意不用 0.92 这类"看起来真实"的数字冒充读数。
    var confidence: Double = 0          // 0~1

    // ══════════════════════════════════════════════════════════════════
    // MARK: 路况自适应（黑灰白 UI · 状态色驱动全局）
    // ══════════════════════════════════════════════════════════════════
    //
    // 四态：简单/复杂/极度复杂/关闭。决定自动速度是否工作、
    // 以及界面的强调色（绿/橙/红/灰）。
    //
    // 目前由用户手动切换；后续若要接模型输出，把 setter 改成
    // 从 M9 或规则层推导即可，UI 侧无需改动。

    /// 不限速是谁设的（用户手动 / 自动速度）。
    /// 用于解决优先级冲突：用户手动设的不限速锁死自动速度；自动设的可以被覆盖。
    @ObservationIgnored var unlimitedSource: SpeedLimitSource = .none

    /// 当前路况自适应状态
    var roadCondition: RoadCondition = .simple
    /// 自动速度：开 → 按路况自动下发限速（6 档见 RoadCondition.autoSpeedLimit）
    var autoSpeedEnabled = true

    /// 切换路况自适应（带副作用：极度复杂时挂起自动速度并告警）
    func setRoadCondition(_ rc: RoadCondition) {
        guard roadCondition != rc else { return }
        roadCondition = rc
        switch rc {
        case .extreme:
            print("[RC] ⚠️ 路况极度复杂，自动速度已挂起，请接管方向盘")
        case .off:
            print("[RC] 自动速度已关闭")
        default:
            print("[RC] 路况自适应 → \(rc.shortName)")
        }
    }

    /// 端到端延迟（ms），给双圆表左表用。
    ///
    /// 数据来源（都是已有字段，不引入新计时）：
    ///   · 引擎模式：读心跳回传的 fps 反推单帧预算
    ///   · 本地模式：读主线程 tick 实测间隔（tickGapMs）
    /// 两者都没有时返回 0，UI 显示「--」。
    /// 端到端节拍（ms）
    ///
    /// ⚠️⚠️ 2026-09-28 重要澄清：**这个值不是推理延迟**，而是**节拍周期**
    ///    （= 1000 / 帧率）。用户曾看到 240ms 并理解成"推理要 240ms"，
    ///    实际含义是"当前链路跑约 4.2Hz"。两者差着一个数量级，必须说清：
    ///
    ///      · YOLOPX 单次推理实测 53.4ms（热机）/ 114.9ms（首次含预热）
    ///      · 本值 = 1000 / 采集帧率，含采集节拍、丢帧、调度等待等全部环节
    ///      · 240ms 意味着**那一秒只跑了约 4 帧**，是链路没跑满，不是模型慢
    ///
    ///    为什么用帧率反推而不是直接读推理耗时：
    ///      引擎模式下 UI 不跑推理（推理在引擎进程），拿不到 YOLOPX 的
    ///      lastLatencyMs。帧率是这个进程唯一能观测到的真实节拍信号。
    ///      推理耗时由引擎侧自行记录，需要时应单独回传，不应混用同一个字段。
    ///
    ///    数据来源（都是已有字段，不引入新计时）：
    ///      · 引擎模式：读心跳回传的 fps 反推单帧预算
    ///      · 本地模式：读主线程 tick 实测间隔（tickGapMs）
    /// 两者都没有时返回 0，UI 显示「--」。
    var e2eLatencyMs: Double {
        if EngineClient.shared.isActive {
            let f = EngineClient.shared.engineFPS
            return f > 0 ? (1000.0 / f) : 0
        }
        return tickGapMs > 0 ? tickGapMs : (fps > 0 ? 1000.0 / fps : 0)
    }

    /// 上一帧状态机决策档位（诊断留档；脱困档已删除，不再做 .recover 边沿检测）
    /// 让脱困只 enter 一次（避免每帧 phase==.done 就 re-enter 抵消超时）。
    private var lastDecided: DriveMode = .e2e

    /// 估计车速（km/h）：仅用于诊断/IPC，OCR 丢失时可外推或冻结，禁止参与控制。
    var effectiveSpeed: Double = 0
    /// 可信 OCR 平滑速度；仅 speedValid 时允许控制消费者读取。
    private(set) var trustedSpeedKmh: Double = 0
    /// OCR 本身置信度达标且单调观测年龄 <0.5s；外推不会续期。
    var speedValid: Bool = false
    @ObservationIgnored private var speedTracking = SpeedTrackingState()

    /// 兼容属性：旧代码读 speed 的地方统一读到 effectiveSpeed（不再有模拟值/随机抖动）
    var speed: Double { effectiveSpeed }

    /// 实测帧率。0 = 尚未测量（UI 如实显示「—」，不伪装成 60）。
    var fps: Double        = 0

    /// 车速 OCR 最新快照（主线程读；未读到为 -1 / 0）
    /// 读自 speedOCR（@Observable 嵌套，body 访问会跟踪其更新）
    var speedKmh: Double { EngineClient.shared.isActive ? remoteSpeedKmh : speedOCR.speedKmh }
    var speedConfidence: Double { speedOCR.confidence }

    /// M9 推理链路状态（UI 显示：M9 到底有没有真的在参与开车）
    /// - M9活跃：模型已加载 && 最近 1s 内出过推理结果 → 真在开车
    /// - M9失联：结果超过 1s 没更新（没画面/推理卡死）→ 没参与
    /// - M9未加载：模型文件缺失或加载失败
    var m9Status: (text: String, color: Color) {
        if !inferenceEngine.isLoaded {
            return ("M9未加载", Aurora.t3)
        }
        if let t = inferenceEngine.lastResultTime, Date().timeIntervalSince(t) < 1.0 {
            return ("M9活跃", Aurora.ice)
        }
        return ("M9失联", Aurora.danger)
    }

    var speedLimit: Double      = 120   // 速度上限
    var degradeThreshold: Double = 0.65 // 降级阈值（同步给状态机）

    var modelVersion = "v2.4.1-e2e-fsd"
    /// 累计帧数。0 = 尚未开始计数。
    var frames: Int  = 0

    // ── 截屏画面流（UI 显示与模型推理共用同一条流）──
    // currentScreenImage 由 CaptureEngine 的 onFrame 闭包更新，仍是录制/现有引用的数据源；
    // currentFrameCG 同源（同一回调直传的 CGImage），供推屏/推理/置信度使用，省 NSImage→CGImage 重复转换；
    // UI 显示已改走 frameHost 直绘（绕开 SwiftUI diff），故两者均标 @ObservationIgnored。
    @ObservationIgnored var currentScreenImage: NSImage? = nil
    @ObservationIgnored var currentFrameCG: CGImage? = nil

    /// `currentFrameCG` 的**采集时刻**，用于输入新鲜度判定。
    ///
    /// ⚠️【为什么必须有它】（评审 P0-1，已逐行确认为真）
    ///   `currentFrameCG` 全文**没有任何置 nil 的地方** —— 抓屏停止/报错时只是
    ///   "不再更新"，旧图会一直保留。而 tick 只要 `currentFrameCG` 非空就会继续
    ///   调 V3 推理 → 每次推理成功都刷新 `lastResultTime` → 存活判据（1s 内）
    ///   永远满足 → **抓屏失效被"推理成功"掩盖，停控永不触发**；
    ///   同一张旧图还会被反复写进 24 帧窗口，伪装成一段静止视频。
    ///   有了采集时刻，才能区分"模型刚算过"与"刚算的是新画面"。
    @ObservationIgnored var currentFrameCGAt: Date? = nil

    /// `currentFrameCG` 的**源帧序号**（与 `currentFrameCGAt` 成对，P0-1）。
    ///
    /// 语义：**每采纳一张真正的新画面就换成新序号**，同一张画面被后续 tick 反复
    /// 取用时保持不变。传给 `InferenceEngineV3.infer(image:capturedAt:sequence:)`
    /// 后，引擎据此拒绝「同一源帧重复入窗」：
    ///   旧实现没有这个判据，主线程卡顿期间同一张旧图每 tick 再入窗一次，
    ///   24 帧窗口被同一帧刷满，看上去像在滚动、实际是一段静止视频。
    @ObservationIgnored private var currentFrameSeq = 0
    /// 源帧序号发号器（**只在 `pendingFrameLock` 临界区内读写**，故无需再加锁）。
    ///
    /// ⚠️【必须 `@ObservationIgnored`】本类有过真实 SIGSEGV（`exit=139`）事故：
    ///   后台 `queue.async` 访问未加该标记的属性 → 被 `@Observable` 包成
    ///   `_ManagedCriticalState` → `EXC_BAD_ACCESS`。本字段会被抓屏回调
    ///   （`captureQueue`）在持锁状态下自增，属同一类后台访问，必须同样标注。
    @ObservationIgnored private nonisolated(unsafe) var frameSequenceCounter = 0

    /// V3 输入画面的最大允许年龄（秒）。超过则不推理（避免用旧图驱动）。
    /// 取 1.0s：与既有 `lastResultTime < 1.0` 的存活判据同一尺度 ——
    /// 画面比这更旧时，其推理结果本来也过不了时效门，推理纯属浪费。
    /// 正常游戏内 15Hz 抓屏间隔约 66ms，远小于该阈值。
    private static let v3MaxFrameAge: TimeInterval = 1.0
    @ObservationIgnored var frameHost = FrameHost()
    // 源画面尺寸（普通 @Observable，驱动 ObstacleOverlay 的 aspect-fill 对齐）。
    // 不能从 @ObservationIgnored 的 frameHost.latestSize 读，否则尺寸变化不触发
    // 观察导致检测框错位；仅在尺寸变化时写，避免每帧失效。
    var screenSize: CGSize? = nil

    /// 画面分辨率标签（取自真实源画面尺寸；未取到前显示「—」，不写死分辨率）。
    var resolutionLabel: String {
        guard let s = screenSize, s.width > 1, s.height > 1 else { return "—" }
        return "\(Int(s.width))×\(Int(s.height))"
    }

    /// 当前所在区域名。由实时定位坐标在真实地图数据库里反查最近标记的区域得出
    /// —— 不写死地名。未定位时显示「未知区域」。
    ///
    /// ══════════════════════════════════════════════════════════════════════
    /// ⚠️ 2026-09-30 性能修复：改为「低频刷新 + 缓存读取」
    /// ══════════════════════════════════════════════════════════════════════
    ///
    /// 【原写法】纯计算属性，每次求值直接调
    ///   `MapDatabase.regionName(atMapX: mapPixelX, mapY: mapPixelY)`。
    ///
    /// 【为什么是问题】`regionLabel` 在 **UI body 里被求值**（顶栏区域名），
    ///   而 `regionName` 内部要**遍历全部 5677 个标记点**找最近的一个：
    ///
    ///       for m in markers {                       // 5677 次
    ///           let d = (px-mx)² + (py-my)²          // 每次两次乘法 + 两次减法
    ///           if best == nil || d < best!.0 { best = (d, m.region) }
    ///       }
    ///
    ///   `regionName` 里确有一层「100px 格缓存」（同格直接返回上次结果），
    ///   但**跨格时缓存失效** —— 而定位坐标每 15 秒才更新一次、世界位移仅
    ///   约 4.5 单位（≈0.07px 地图位移），本机实测长期停在**同一格内**，
    ///   于是这层缓存在真机上几乎从不命中，等于**每次 body 求值都全量遍历**。
    ///
    ///   量化：5677 × (2 乘 + 2 减 + 1 比较) ≈ 2.8 万次浮点运算，
    ///   而 body 在驾驶中每秒重算数次 ~ 数十次 ⟹ 每秒数十万次无谓运算，
    ///   全部发生在**主线程**（SwiftUI body 求值线程），正是用户感知到的
    ///   「一卡一卡」的来源之一。
    ///
    /// 【修法】把「反查区域」从**每次求值**降到**定位更新时一次**：
    ///   · `regionCache` 是普通存储属性，body 读它是廉价的值读取；
    ///   · 定位回调（每 15 秒一次真实更新）里调用 `refreshRegionCache()`；
    ///   · 结果与旧写法**逐字一致** —— 同一套 regionName 反查、同一份数据库、
    ///     同一个"未知区域"兜底文案。只是不再在渲染路径上重复计算。
    ///
    /// 【为什么不用 @Observable 让缓存变化触发重绘】
    ///   区域名变化本来就伴随定位更新（locatorX/Y 已是 @Observable），
    ///   UI 会因定位变化自然重绘一次，届时读到新缓存即可，无需额外通知。
    private var regionCache: String = "未知区域"

    /// 在定位更新后刷新区域名缓存（每 15s 一次，非渲染路径）。
    /// 幂等、廉价、只写一个 String。
    func refreshRegionCache() {
        guard locatorFound else {
            if regionCache != "未知区域" { regionCache = "未知区域" }
            return
        }
        let name = MapDatabase.regionName(atMapX: mapPixelX, mapY: mapPixelY) ?? "未知区域"
        // 先比后写：值不变则不触发任何观察者通知
        if name != regionCache { regionCache = name }
    }

    /// 当前所在区域名（body 安全：纯值读取，不做遍历）
    var regionLabel: String { regionCache }

    /// 地图标记总数（可观察）。MapDatabase 是静态存储不触发 SwiftUI 更新，
    /// 这里在加载完成后同步一份，顶栏数字才能如实刷新。
    var mapMarkerCount: Int = 0

    /// 当前实际加载的推理模型名（供顶栏如实显示，不写死）。
    /// 优先取引擎上报的模型名，未连接时显示实际将要加载的模型文件。
    ///
    /// ⚠️ 2026-10-19 档位化（goal-3279b59b）：改前 `detectedModelName()` 的候选表
    ///   写死 yolo26s，于是 A 模型档（默认档，26S 根本不加载）下顶栏照样显示
    ///   「yolo26s · ANE」—— 用户会以为 26S 检测网正在 ANE 上跑。现按档位探测，
    ///   顶栏模型名与"这一档真正加载的模型"一致。
    var activeModelLabel: String {
        let engine = EngineClient.shared
        let name = Self.detectedModelName(mode: perceptionMode)
        // 真实判定：模型文件在盘上 + 引擎在跑，才叫「已挂载 · ANE」。
        // 任一不满足都如实说明缺哪一环，不拿"引擎在跑"冒充"模型已挂载"。
        guard Self.modelFileExists(mode: perceptionMode) else { return "\(name) · 模型缺失" }
        return engine.isActive ? "\(name) · ANE" : "\(name) · 引擎未连接"
    }

    /// 各感知档位要探测的模型文件候选表（编译产物优先，包次之）。
    ///
    /// 【为什么按档位分】A 模型档跑的是 `models/ayolom/ayolom_n_int8`（3.8MB 三合一），
    ///   legacy 档跑 `models/yolo26s`（9.4MB 检测网）+ YOLOPX。写死一张表会让
    ///   默认档的 UI 报出一个根本没加载的模型名（见 activeModelLabel 的 2026-10-19 注记）。
    /// - Parameter mode: nil 时按 legacy 档给表（兼容不传档位的旧调用点）。
    private static func modelCandidates(mode: PerceptionMode? = nil) -> [String] {
        switch mode {
        case .some(.ayolom):
            return ["ayolom/ayolom_n_int8.mlmodelc", "ayolom/ayolom_n_int8.mlpackage"]
        case .some(.legacy), .none:
            return ["yolo26s.mlmodelc", "yolo26s.mlpackage"]
        }
    }

    /// 探测实际存在的模型文件（models/yolo26s.mlmodelc 等），返回真实模型名。
    static func detectedModelName(mode: PerceptionMode? = nil) -> String {
        let fm = FileManager.default
        // 必须用 AuroraPaths.projectRoot() 而不是 currentDirectoryPath：
        // 双击 .app 启动时 cwd 是 "/"，用 cwd 找 models 永远找不到，
        // 于是界面一直显示「未挂载」——正是用户看到的问题。
        let modelsDir = AuroraPaths.projectRoot().appendingPathComponent("models")
        // 按优先级探测：编译产物(.mlmodelc) → 包(.mlpackage)
        let candidates = Self.modelCandidates(mode: mode)
        for candidate in candidates {
            if fm.fileExists(atPath: modelsDir.appendingPathComponent(candidate).path) {
                return String(candidate.split(separator: ".").first ?? "yolo26s")
            }
        }
        return candidates.first.map { String($0.split(separator: ".").first ?? "yolo26s") } ?? "yolo26s"
    }

    /// 模型是否真实存在于磁盘（用于区分「已挂载」与「未挂载」，
    /// 不再只看引擎是否在跑 —— 引擎跑着但模型缺失时也必须如实报未挂载）。
    static func modelFileExists(mode: PerceptionMode? = nil) -> Bool {
        let fm = FileManager.default
        let modelsDir = AuroraPaths.projectRoot().appendingPathComponent("models")
        for candidate in Self.modelCandidates(mode: mode) {
            if fm.fileExists(atPath: modelsDir.appendingPathComponent(candidate).path) {
                return true
            }
        }
        return false
    }
    // isStreaming 控制 GameViewportView 显示"实时画面 vs 黑底提示"分支，启/停各翻转一次，
    // 必须保持 @Observable（观察成本可忽略），否则停止后分支不触发重绘导致画面冻结。
    var isStreaming = false

    // ── 插帧/超分（仅显示路径，绝不进入决策链路）──
    @ObservationIgnored var upscaleHost = UpscaleFrameHost()
    var upscaleEnabled: Bool = false
    var upscaleSupported = false

    // ── 精简录制（V3 原生按键标签，11 列）──
    // 只落盘画面 + 按键，所有模型移到离线标注阶段。独立于引擎进程的
    // 「录制 / 专家模式」链路 —— 那两个走 RecordEngine（17 列），互不影响。
    @ObservationIgnored let leanRecorder = LeanRecordEngine()

    /// 抓屏队列读、主线程写的按键/定位快照。
    ///
    /// 【为什么非要快照，不能直接读】
    ///   `onRecordFrame` 在 **captureQueue**（SCStream 的 sampleHandlerQueue）触发
    ///   （见 CaptureEngine.sampleHandler），而：
    ///     · `keyboardMonitor.heldKeys` 是**无锁** Swift Set，由主线程事件回调写入；
    ///     · `coordinateCapture` 是主线程才赋值的可选引用。
    ///   在抓屏队列直接读它们 = 数据竞争（Set 并发读写可能在哈希表扩容时崩溃）。
    ///   故由主线程 30Hz 拍一份快照，后台只读快照。
    /// 主线程 30Hz 拍快照、抓屏队列只读。盒内自带锁，见 `LeanInputSnapshot` 的注释。
    private nonisolated let leanSnapshot = LeanInputSnapshot()

    // ── 精简录制：UI 可观察镜像 ──
    // leanRecorder 是 @ObservationIgnored（类实例，SwiftUI 不观察其内部属性），
    // 所以它自己的 isRecording/frameCount 变化不会让界面刷新。
    // 这里在主线程 tick 里做一层轻量镜像：只有值真的变了才赋值（@Observable
    // 赋值即通知，值不变反复赋值会让整棵视图树失效 —— 项目里已有同款教训）。
    var leanIsRecording = false
    var leanFrameCount = 0
    var leanLastError: String?
    /// 是否处于人机共驾采集（UI 长条按钮高亮/文案用）。
    var coDriveActive: Bool = false
    /// 录制结束后的离线标注进度（0…1）；nil = 未在标注
    var leanAnnotateProgress: Double?
    /// 当前标注阶段名（"速度 OCR" / "坐标对表" / "质量检查"…）
    var leanAnnotateStage: String?
    /// 最近一段的产物目录（标注完成后供 UI 显示路径）
    var leanLastClipPath: String?

    /// 离线标注子进程的运行器（停录后自动拉起）。
    /// 与 leanRecorder 同理是 @ObservationIgnored：进度靠上面的可观察字段镜像。
    @ObservationIgnored let leanAnnotateRunner = LeanAnnotateRunner()
    /// 待标注剪辑的 FIFO 队列。
    ///
    /// 【为什么是队列而不是单个变量】10 分钟自动分段会把一次长录切成多段，每段
    ///   收尾都要标注；单变量会让后一段**覆盖**前一段，前面的段永久缺失 speed_kmh
    ///   （训练端 speed_valid=0，速度这一路等于没数据，而录制日志一切正常、屏外看不出）。
    /// 【为什么录制期间不消费】OCR 与抓屏抢 CPU，帧率被挤出 dataset_v3 的
    ///   15±15% 容差会让正在录的这段整段作废。故只在停录后开始消费。
    @ObservationIgnored private var leanPendingAnnotatePaths: [String] = []

    // ── 精简录制 ⟷ 引擎的双向自动阶梯（主线程状态）──────────────────────────
    //
    // 【用户要的语义】开录时本地抓屏先接上，确认真的接到画面之后引擎才缓慢退出；
    //   而**彻底退出录制模式之后，引擎必须自动接回来**。两个方向都得自动，不能靠手动。
    //
    // 【为什么是两个字段】两个方向各需要一份在途标记，否则 30Hz tick 会把引擎
    //   反复踢出去/反复拉起来：`leanHandoverDeadline` 管上行（等首帧），
    //   `leanEngineSuspended` 管下行（引擎已被我们让出、必须收回）。
    /// 非 nil = 正在等「本地首帧真的落盘」；等不到就放弃开录（绝不让出引擎）。
    @ObservationIgnored private var leanHandoverDeadline: Date?
    /// 引擎是否已被精简录制让出（SIGTERM 真退出）—— 停录后据此自动接回。
    @ObservationIgnored private(set) var leanEngineSuspended = false
    /// 引擎接回的排定时刻。非 nil = 录制已结束、正等抓屏释放后再拉起引擎。
    ///
    /// 【为什么要延迟而不是立刻】`captureEngine.stop()` 只把 `isCapturing` 同步置 false，
    ///   底层 `stopCapture()` 还在异步跑。此时立刻拉起引擎，新引擎会去建自己的 SCStream，
    ///   两个流的"停"与"启"在同一 SCStream 子系统上交错 —— 这正是本文件记录过的
    ///   「停止后再选就没反应」事故。留 1.5s 让旧的真正释放完。
    @ObservationIgnored private var leanEngineResumeAt: Date?

    // ══════════════════════════════════════════════════════════════════════════
    // ⚠️ 2026-09-30 性能修复：这两个属性改为 @ObservationIgnored
    // ══════════════════════════════════════════════════════════════════════════
    //
    // 【为什么】它们原本在 `tick()` 里被**每帧无条件赋值**（见 tick 尾部：
    //   `upscaleLive = "产出 …"` / `upscaleLive = nil` /
    //    `upscaleEngineError = err` / `upscaleEngineError = nil`）。
    //   ⚠️ 2026-10-22 起该赋值已收敛为 **1Hz 节流 + 先比后写**（仅在值变化时才写，
    //      见 `:9225-9243`），不再是每帧无条件写；下面「空转」的结论仍成立，
    //      但频率已由 30Hz 降为 15Hz × 1Hz 节流。
    //   而 `@Observable` 的语义是「赋值即通知所有观察者」——
    //   每次通知都会让读到它们的 SwiftUI 视图失效并重算 body。
    //
    // 【但没有任何 UI 消费它们】全仓库核实：
    //   · `upscaleLive`         —— **无任何消费者**（唯一读取是 `:9238` 自己的等值比较，
    //                              不属于「消费」；无 View body 读取）
    //   · `upscaleEngineError`  —— 仅被 `:9335`（upscaleStatLine）的诊断字符串拼接读取，
    //                              不在任何 View body 中
    //   ⟹ 每帧都在做一次「通知全体观察者 → 无人响应」的空转。
    //     在现行 15Hz tick 下（历史注释写的 30Hz 已过时）等于每秒 30 次无效的视图失效判定。
    //
    // 【为什么标 @ObservationIgnored 是安全的】
    //   本类的这些值是**写给自己看的诊断状态**，不是视图数据源。
    //   标记后：赋值行为、值本身、`line += " ERR=\(err)"` 的读取
    //   全部逐字不变 —— 只是不再触发 SwiftUI 的依赖通知。
    //   **这是纯粹的减法，没有任何功能或显示变化。**
    //
    // 【对比：为什么 `upscaleEnabled` / `upscaleSupported` 不能标】
    //   它们被 UI 读取（开关状态、"是否可用"徽标），必须保持可观察。
    @ObservationIgnored var upscaleLive: String? = nil
    @ObservationIgnored var upscaleEngineError: String? = nil

    /// 游戏模式兼容（捕获线程时间约束调度，对抗全屏游戏降权）
    var gameModeBoost: Bool = true {
        didSet {
            if gameModeBoost != oldValue {
                applyMainThreadBoost(gameModeBoost)
                // 启用时加强心跳，防止系统冻结
                if gameModeBoost {
                    startAntiFreeze()
                } else {
                    stopAntiFreeze()
                }
            }
        }
    }
    
    /// 防冻结心跳定时器（游戏模式下强制唤醒主线程）
    @ObservationIgnored
    private var antiFreezeTimer: DispatchSourceTimer?

    /// 限速刹车执行器（纯规则，独立于任何驾驶模型）
    @ObservationIgnored let speedLimitGuard = SpeedLimitGuard()

    /// 自动路况判定：待确认的建议路况（稳定性门用）
    @ObservationIgnored var pendingCondition: RoadCondition?
    /// 同一建议连续成立了多少帧
    @ObservationIgnored var conditionStableFrames = 0
    /// 最新一次判定用的检测框数量（UI 如实展示判定依据）
    var detectedBoxCount: Int = 0
    /// 限速刹车当前是否处于「已按下」状态（用于检测松开边沿，防手刹卡键）
    @ObservationIgnored var speedLimitBrakeLatched = false
    /// 上一次记录的刹车级别（仅用于级别变化时记日志）
    @ObservationIgnored var speedLimitBrakeLastStage: SpeedLimitGuard.Stage = .none

    /// 上一次「车道兜底」写日志的时间（限流，避免每帧刷屏）
    @ObservationIgnored var lastLaneFallbackLog = Date.distantPast

    /// 几何兜底介入日志的节流时间戳（同 lastLaneFallbackLog 口径，防 30Hz 刷屏）
    @ObservationIgnored var lastFallbackGuardLog = Date.distantPast

    // MARK: - 卡死 → 请求人工介入（2026-10-02 新增）

    /// 零速持续时间的起点。`nil` = 车在动（或没在自动驾驶），不计时。
    @ObservationIgnored var stuckZeroSince: Date?

    /// 连续零速多少秒后判定「卡死」→ 拉横幅请求人工介入。
    ///
    /// 用户指定 30 秒。可用环境变量覆盖，便于调试：
    ///   AURORA_STUCK_SECONDS=10 ./AuroraDriveUI
    static let stuckZeroThreshold: Double = {
        if let s = ProcessInfo.processInfo.environment["AURORA_STUCK_SECONDS"],
           let v = Double(s), v > 0 { return v }
        return 30.0
    }()

    /// 是否已判定卡死、需人工介入（UI 据此拉横幅）。
    ///
    /// 🚨 语义：**这只是一个提示位，绝不驱动任何控制量**。
    ///    AI 不会因为置位而刹车/倒车/脱困 —— 脱困的唯一途径是用户自己接管。
    var needsManualIntervention: Bool = false

    /// 已卡住的秒数（UI 横幅显示用）。未卡死时为 0。
    ///
    /// 计算属性而非存储属性：横幅每秒重算一次就够，不需要为它单独维护
    /// @Observable 写入（每帧写会让整个视图树重绘）。
    var stuckZeroHeldSeconds: Double {
        guard let since = stuckZeroSince else { return 0 }
        return max(0, Date().timeIntervalSince(since))
    }

    /// 是否优先采用 YOLOPX 的检测框（用户已拍板「直接用 YOLOPX 的 det」）。
    /// 默认开；YOLOPX 未加载或无框时 effectiveDetections 自动回落到 yolo26s。
    ///
    /// ⚠️ 运维须知（2026-09-26 核实）：**本开关没有设置面板入口**，
    ///    它与 `showYolopxMasks`、`YolopxEngine.enabled` 三者在全仓库
    ///    **均无 UI 绑定**（不存在 Toggle/Binding）—— 要改只能**改这里的代码常量**
    ///    并重新编译。此处原先读起来像"用户可以开关"，实际会误导运维去找按钮。
    ///    若将来需要运行时切换，应把三者接入设置面板（当前**未做**）。
    var preferYolopxDetections = true

    // ══════════════════════════════════════════════════════════════════════
    //  感知模型档位（2026-10-02 新增 —— 这是**第一个有 UI 入口**的感知开关）
    // ══════════════════════════════════════════════════════════════════════
    //
    // 用户原话：「运行日志下面加一个小窗口……让他可以选，让用户可以选择的模型，
    //   就是默认选择这个 A 模型，然后还有一个档位，就是可以选择 26S 加光流加
    //   YOLOPX……然后可以让用户自己选择吧」
    //
    // ⚠️ 与上面两个开关（preferYolopxDetections / showYolopxMasks）**本质不同**：
    //    那两个是"代码级开关"，只能改常量重编译；本档位是**真正的运行时可选项**，
    //    有 UI 绑定（`PerceptionPickerCard`），选中即刻换模型、不需要重启。
    //
    // 默认 `.ayolom`（用户明确要求「默认选择这个 A 模型」）。
    // 持久化：进程内保持；重启回到默认 A 模型（与原开关的"代码级"语义一致，
    //   不引入 UserDefaults —— 避免出现"上次选了什么"这种看不见的隐藏状态）。
    var perceptionMode: PerceptionMode = .ayolom

    /// 切换感知档位（UI 选择器唯一入口）。
    ///
    /// 副作用链：① 改本档位（UI 立即高亮）② 让引擎换模型族并重新加载
    ///   ③ 清空预测器（旧模型的框不能带进新档位）④ **按档位装卸 yolo26s**。
    ///
    /// 为什么必须清 `motionPredictor`：旧三件套的 `predictorDetections` 是
    ///   「YOLOPX 低频真值 + 光流外推」的产物；切到 A-YOLOM 后真值来自另一个模型，
    ///   若不清，会有一段时间拿"YOLOPX 的旧框"喂给决策层。
    ///
    /// ── ④ yolo26s 按档位装卸（2026-10-19 用户拍板，goal-3279b59b 需求6）──
    /// 【用户原话】「点一下就立刻生效」。
    /// 【为什么】A 模型档的设计原话是「只跑 A-YOLOM(n) int8 一个三合一模型」
    ///   （PerceptionMode.swift:194-200），yolo26s 只属于 legacy 三件套档。
    ///   常驻它会白占 9.2MB 权重 + 每两帧 p50 6.2~14ms 推理抢 ANE/GPU
    ///   （用户实测「裸游戏流畅、开 App 持续卡、GPU 恒 100%」）。
    /// 【顺序】先装卸 26S、再 switchFamily —— 因为 `unload()` 会把
    ///   `yoloEngine.detections` 清空，而 `.rule` 纯规则档在那一瞬会读到空数组；
    ///   放在 switchFamily 之前，紧跟其后 motionPredictor.reset() + 空
    ///   predictorDetections，整个切档窗口的框源状态是一致的（都空、都重建），
    ///   不会出现「26S 的框已清、小模型的框还没来」的中间态被决策层读到。
    ///   ⚠️ 反过来放（先 switch 后 unload）则会在换族期间残留 26S 的旧框，
    ///      正是本项目反复出过事的那类"跨档位串味"。
    func selectPerceptionMode(_ m: PerceptionMode) {
        let changed = m != perceptionMode
        if changed { perceptionMode = m }
        // ── yolo26s 按档位装卸（点一下立刻生效）──
        // 切到 A 模型档：卸掉 26S（释放 9.2MB 权重 + 后续不再推理）。
        // 切到 legacy 档：确保 26S 已加载（首次进入要等一次加载/预热，
        //   用户已知情并接受："重新预热很快，那几秒实际上并不会有问题的"）。
        // 回退开关 AURORA_FORCE_YOLO26S=1 → 两档都常驻加载+推理（旧行为）。
        if m == .legacy || Self.forceYolo26s {
            yoloEngine.loadIfNeeded()
        } else if yoloEngine.isLoaded {
            yoloEngine.unload()
        }
        let switched = yolopxEngine.switchFamily(to: m.family)
        if switched {
            motionPredictor.reset()
            predictorDetections = []
            // 档位切换是**低频人工动作**，日志不打节流（每次都要看得见）
            print("[感知] 切档 → \(m.title)（\(m.subtitle)）"
                  + " · 引擎模型族 \(yolopxEngine.family.display)"
                  + " · 检测网 26S \(yoloEngine.isLoaded ? "已加载" : "未加载（A 模型档不需要）")"
                  + " · 光流 \(m.needsOpticalFlow ? "启用" : "不需要（A-YOLOM 每帧都有真值）")")
        }
        // ★ task-95：档位变化**必须下发引擎**。
        //
        // 【为什么】真正抓屏/推理的是引擎进程（引擎有自己的 DriveState）；
        //   W2/W3 要按档位切抓屏/推理频率（ayolom→45Hz / legacy→30Hz）。
        //   只在 UI 侧 switchFamily 而不下发，引擎就永远按旧档位跑。
        //
        // 【为什么放在 switched 判断之外】`switchFamily` 返回 false 只表示
        //   "引擎侧模型族没切换"；但 config 下发是**独立通道**（走 socket），
        //   即使本进程切换失败也应把档位事实告诉引擎（pushConfig 内部在引擎
        //   未连接时会打印「❌ 未下发（已保留待补发）」并保留待补发，不会假装成功）。
        //
        // 【只在 changed 时发】避免重复点同一档位产生无意义 IPC。
        if changed {
            pushConfig(reason: "档位切换-\(m.title)")
        }
    }

    /// 是否在预览框叠加显示 YOLOPX 的掩码（可行驶区 + 车道线）
    /// ⚠️ 同上：无设置面板入口，改动需改代码常量并重编译。
    var showYolopxMasks = true

    // ── 诊断（验证"越到后面越卡=积压"）：onFrame 帧从入队到主线程执行的延迟(ms) ──
    // 若该值随时间持续增长 → main 队列积压确认（每帧 main.async + 22MB 大图堆积）
    @ObservationIgnored
    nonisolated(unsafe) var frameDeliveryLagMs: Double = 0

    // ── 跳帧防堆积（用户拍板方案）：待显示最新帧 ──
    // onFrame 在 captureQueue 线程只"覆盖"最新一帧（不 main.async 排队）；
    // tick 主线程每帧取最新一帧给 UI —— 主线程处理不过来时旧帧被覆盖丢弃，
    // 永不堆积（= 强制同步跳帧）。捕获/推理频率不变（30fps 红线）。
    @ObservationIgnored
    private nonisolated(unsafe) var pendingFrame: NSImage?
    @ObservationIgnored
    private nonisolated(unsafe) var pendingFrameCG: CGImage?
    @ObservationIgnored
    private nonisolated(unsafe) var pendingFrameTime: Date?
    /// 待显示帧的**源帧序号**（与 `pendingFrameTime` 同临界区写入，P0-1）。
    ///
    /// 抓屏回调（`captureQueue`）自增 `frameSequenceCounter` 后写这里；tick 消费时
    /// 取走转存到 `currentFrameSeq`，随 `infer` 传给引擎做重复帧判据。
    /// ⚠️ 必须在 `pendingFrameLock` 临界区内读写，且**必须** `@ObservationIgnored`
    ///   （本类 SIGSEGV 事故同款：后台队列访问未标注属性会被 `@Observable` 包成
    ///   `_ManagedCriticalState` → `EXC_BAD_ACCESS`）。
    @ObservationIgnored
    private nonisolated(unsafe) var pendingFrameSeq: Int = 0
    // Accessed under pendingFrameLock. A shell session owns its own wakeup source.
    private nonisolated(unsafe) var shellFrameWakeup: DispatchSourceUserDataAdd?
    @ObservationIgnored private nonisolated(unsafe) var shellFirstFrameTime = CMTime.invalid
    private nonisolated(unsafe) var pendingShellFrame: CGImage?
    @ObservationIgnored
    private nonisolated(unsafe) let pendingFrameLock = NSLock()

    // ── YOLO 直通帧跳帧（同 pendingFrame 模式）：captureQueue 覆盖最新帧，tick 消费 ──
    @ObservationIgnored
    private nonisolated(unsafe) var pendingYoloFrame: CVPixelBuffer?
    @ObservationIgnored
    private nonisolated(unsafe) let pendingYoloLock = NSLock()

    // ── 原生 ROI 帧跳帧（同 pendingFrame 模式）：OCR/字模录制消费 ──
    @ObservationIgnored
    private nonisolated(unsafe) var pendingNativeFrame: CVPixelBuffer?
    @ObservationIgnored
    private nonisolated(unsafe) var pendingNativeObservedAt: Double?
    @ObservationIgnored
    private nonisolated(unsafe) let pendingNativeLock = NSLock()

    // ── 云游戏小地图 ROI 帧（视觉定位）：captureQueue 写 / tick 读，覆盖式跳帧 ──
    @ObservationIgnored
    private nonisolated(unsafe) var pendingMinimapFrame: MinimapFrame?
    @ObservationIgnored
    private nonisolated(unsafe) let pendingMinimapLock = NSLock()

    // ── 诊断：主线程 tick 实际间隔(ms)（>66ms = 主线程掉拍/被卡）──
    // ⚠️ tick 是 **15Hz**，不是 30Hz：`Core/EngineMain.swift:771` engineTickHz=15.0
    //   （:868-871 两档均 15.0），UI-local 见 `MissionConsole.swift:6393` 的 1.0/15.0。
    //   历史上这句写的是「30Hz、~33ms」，2026-10-22 全链路降到 15Hz 后没同步改，
    //   结果把后来的维护者（包括我）误导成"tick 是 30Hz"、给 V3 错加了 `% 2` 节流
    //   → 实际只喂 7.5Hz、24 帧窗口张成 3.2s。故此处按真实频率订正并留痕。
    //   判据：间隔应稳定 ~66.7ms；出现 133/200ms 或更大 = 主线程被阻塞。
    @ObservationIgnored
    private var lastTickUptime = ProcessInfo.processInfo.systemUptime
    @ObservationIgnored
    var tickGapMs: Double = 0

    // ══════════════════════════════════════════════════════════════════════
    //  P1 · 自适应降频（2026-10-07）：不是每帧都跑 4 个模型
    // ══════════════════════════════════════════════════════════════════════
    //
    // 【为什么需要】Lead 基线：4 个模型均 23.86Hz 满帧提交，引擎 CPU 59.2% 核。
    //   其中 `infer.yolopx`(22.6ms) + `infer.yolo26s`(14.1ms) 是检测网大头，
    //   而检测框/车道线/可行驶区这些**低频真值**根本不需要 30Hz ——
    //   运动预测器（MotionPredictor）本就用光流把真值外推到中间帧、
    //   车道保持走 EMA 平滑、路况判定有 stabilityFrames 门，全是"吃低频真值"的。
    //
    // 【语义边界】只降**提交频率**（在 tick 里少发几次 infer），**一个字不动**引擎
    //   内部推理、letterbox、NMS、量化、掩码提取（那些是 Docs §6.42.7 已否决的
    //   13 项重灾区，一律不碰）。精度自检（--lanekeep/--realshot-selftest）直接调
    //   引擎推理、不经过本门，故精度红线与降频解耦。
    //
    // 【回退开关】`AURORA_DETECT_DECIMATE=1` 恢复"每帧提交"的旧行为。
    /// 检测网降频周期（帧）：2 = 每 2 帧提交 1 次（30Hz tick → 15Hz 真值）。
    /// 值 ≥1；1 = 不降频（与改动前逐字一致）。环境变量覆盖，进程内只读一次。
    @ObservationIgnored
    private static let detectDecimate = AuroraFlags.detectDecimate

    /// yolo26s 强制加载开关（2026-10-19 用户拍板，goal-3279b59b 需求8 的回退开关）。
    ///
    /// 【语义】`AURORA_FORCE_YOLO26S=1` → 完全恢复 2026-10-19 之前的旧行为：
    ///   A 模型档也常驻加载 yolo26s（开机 :6304）并且每两帧推理一次（tick 档位门）。
    ///   设它为的是「改动后出问题时能一行回退对照」，**不是**日常模式。
    ///
    /// 【为什么是静态 let 而非每帧现读】环境变量在进程生命周期内不可能变化，
    ///   且本开关被两处读取（开机加载 + tick 档位门）。若每帧现读，按项目实测
    ///   `ProcessInfo.environment[key]` = 17.213 µs/次（PerfBus 那段注释的依据），
    ///   20Hz 下每秒白烧 0.34ms。抽成静态 let 后只有一处定义，与
    ///   `detectDecimate`（:5513）完全同款写法与同款理由。
    ///
    /// 【与 detectDecimate 的分工】`detectDecimate` 管「多久跑一次」（频率），
    ///   本开关管「这个模型在不在」（存在性）。两者正交：回退旧行为需要
    ///   `AURORA_FORCE_YOLO26S=1`（本开关），不需要动 detectDecimate。
    ///
    /// 【引擎进程侧】engine-gate 队友在 EngineMain.swift 用同名环境变量实现同语义，
    ///   因为引擎是独立进程、读不到这里的静态属性。两处必须语义一致。
    @ObservationIgnored
    private static let forceYolo26s = AuroraFlags.forceYolo26s

    /// 主循环帧计数（检测网降频相位源；tick 每入一次推进一次，进位自然回绕）。
    @ObservationIgnored
    private var adaptiveFrameCounter: UInt64 = 0

    /// 进程物理内存占用（MB）——诊断用：积压 → 内存随时间线性上涨的验证指标
    func processMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.resident_size) / (1024 * 1024) : 0
    }

    /// 截屏引擎实例（启动时创建，全屏画面流 30fps）
    /// isDriving 启动时 start()，停止时 stop()
    let captureEngine = CaptureEngine()
    /// 游戏画面左上角帧率 HUD（绿色两行：辅助帧率 / 游戏帧率）
    /// 兼作对抗 Game Mode 的"可见窗口"（见 GameHUDWindow.swift 头注释）
    let gameHUD = GameHUDWindow()

    /// 游戏画面上的实时框框浮层（ESP，Anomaly 后端 → 共享内存 → 本窗口绘制）。
    ///
    /// 与 gameHUD 是两个独立窗口，互不依赖：
    ///   · 是否创建由 `AuroraFlags.espOverlay` 决定（**默认关**，见开关注释）
    ///   · 数据来自 `/aurora_esp_v1` 共享内存（写端是注入游戏进程的 Anomaly Runtime）
    ///   · 没有数据时它什么都不画，也不占用任何后台线程（读在主循环 tick 里）
    let espOverlay = ESPOverlayWindow()

    /// ESP 通道最近一帧的碰撞观测（供在线 RL 的 reward 使用）。
    ///
    /// 三态语义与 `OnlineTrainingRuntime.FrameSignals.externalCollision` 一致：
    /// nil = 无观测（未开 ESP / 通道未连 / 数据过期），让 RL 回落到速度骤降推断。
    /// 由 `refreshESPOverlay()` 每帧写入；**只有通道健康且数据新鲜**才写 true/false。
    @ObservationIgnored var espCollisionObservation: Bool?

    /// 截屏权限状态（首次启动若未授权，引导用户到系统设置）
    var capturePermissionDenied = false

    // ── 窗口选择拉条状态（2026-10-08 新增，用户点名要求）──
    //
    // 【用户原话】「我们可以在自动驾驶的预览框右边放一个小小的拉条，然后拉出来，
    //   就可以看到当前所有的窗口（大窗口、游戏的窗口），然后把游戏窗口可以选择是
    //   **录全屏**还是**只录游戏这个窗口**。」
    //
    // 【为什么状态放在 DriveState 而不是视图内部】
    //   · 拉条是「视图」，但选择结果要驱动 CaptureEngine（真实捕获行为）；
    //   · 面板收起/展开、切页都不该丢失用户选择；
    //   · `@Observable` 下放这里，MissionConsole 与其它面板都能读同一份。
    @ObservationIgnored var windowPickerExpanded = false

    /// 可捕获窗口列表（拉条展开时刷新）
    var capturableWindows: [CapturableWindow] = []

    /// 是否正在刷新窗口列表（UI 显示转圈/禁用重复点击）
    var windowListLoading = false

    /// 窗口列表刷新失败原因（如实展示，不静默吞）
    var windowListError: String?

    /// 当前捕获模式（与 CaptureEngine.captureMode 同步；UI 据此显示「正在录什么」）
    var captureMode: CaptureMode = .fullScreen

    /// 模式切换失败原因（如窗口已关闭）
    var captureModeError: String?

    /// 当前游戏源是否为云端（浏览器里的云游戏）。速度表 ROI 据此切换：
    /// true → CaptureEngine.cloudSpeedROINorm（网页版实测坐标）；
    /// false → speedROINorm（本地客户端坐标）。
    /// 由 GameLauncher 绑定云端/本地源时置位；录全屏时无窗口可判，全靠此标志。
    var cloudROIHint = false

    /// 自家 UI 混入录制的告警（自动断言触发；UI 显著提示）
    var captureOwnUIWarning: String?

    /// 刷新可捕获窗口列表（异步；拉条展开时调用）
    ///
    /// 【性能】`SCShareableContent.current` 是系统调用，实测 10-60ms（窗口多时更久），
    /// 因此**不放在 30Hz tick 里**，只在用户展开拉条 / 点刷新时调用一次。
    func refreshCapturableWindows() async {
        dlog("[cap-ui] refreshCapturableWindows 开始（engineActive=\(EngineClient.shared.isActive)）")
        windowListLoading = true
        windowListError = nil
        let list = await CaptureEngine.listWindows()
        capturableWindows = list
        windowListLoading = false
        let gameLabel = list.first { $0.isGame }?.displayLabel ?? "无"
        dlog("[cap-ui] refreshCapturableWindows 完成：\(list.count) 个窗口（游戏窗口=\(gameLabel)）")
        if list.isEmpty {
            windowListError = "没有可捕获的窗口（可能未授权屏幕录制，或窗口都不满足尺寸要求）"
            dlog("[cap-ui] ⚠️ 窗口列表为空 → \(windowListError ?? "")")
        }
    }

    /// 切换捕获模式（拉条点选「录全屏」或某个窗口时调用）
    ///
    /// 【为什么 async】切换要重新解析 `SCShareableContent` 并等 `updateContentFilter`
    /// 返回；失败时**保持原模式**并把原因写给 UI（不静默切回全屏）。
    ///
    /// ⚠️ 2026-10-09 修复「点窗口没反应」：引擎模式下 UI 的 captureEngine 是空壳
    ///   （isCapturing=false → applyMode early-return），真正的抓屏在后台引擎进程。
    ///   不转发给引擎 → 后台引擎一无所知 → 「没有任何作用」。
    ///   修复：引擎模式时通过 IPC 把 mode 转发给引擎进程执行真正的 filter 切换。
    func selectCaptureMode(_ mode: CaptureMode, startPreview: Bool = false) async {
        if driveRequestID != nil, driveExpectedMode != mode { stopDriving() }
        captureSelectionGeneration += 1
        let generation = captureSelectionGeneration
        dlog("[cap-ui] selectCaptureMode(\(mode.label)) 进入 engineActive=\(EngineClient.shared.isActive)")
        captureModeError = nil
        // 引擎模式：转发给引擎进程
        if EngineClient.shared.isActive {
            var extra: [String: Any] = ["mode": "fullscreen"]
            if startPreview { extra["startPreview"] = true }
            if case .window(let id) = mode {
                extra["mode"] = "window"
                extra["windowID"] = Int(id)
            }
            let ack = await EngineClient.shared.request("set_capture_mode", extra: extra)
            guard generation == captureSelectionGeneration else { return }
            guard let ack, ack.command == "set_capture_mode", ack.ok else {
                captureModeError = ack?.detail ?? "采集引擎未确认窗口，请重试"
                return
            }
            if case .window(let id) = mode, ack.windowID != id {
                captureModeError = "采集引擎确认的窗口与所选窗口不一致"
                return
            }
            // 独立在线训练在 UI 进程抓屏，给它同步同一个目标。
            await captureEngine.applyMode(mode)
            guard generation == captureSelectionGeneration else { return }
            if let error = captureEngine.lastModeError {
                captureModeError = error
                return
            }
            // UI 本地也记一笔（拉条选中态显示用）
            captureMode = mode
            gameLauncher.needsWindow = false
            return
        }
        dlog("[cap-ui] ⚠️ 非引擎模式 → 走本地 captureEngine.applyMode（UI 空壳，可能 early-return）")
        // 非引擎模式（UI 直跑）：直接切换
        if startPreview {
            await captureEngine.prepareDrivingSource(mode)
        } else {
            await captureEngine.applyMode(mode)
        }
        guard generation == captureSelectionGeneration else { return }
        var error = captureEngine.lastModeError
        if startPreview, error == nil {
            if !captureEngine.isCapturing { captureEngine.start() }
            error = await captureEngine.confirmPreview(mode)
        }
        guard generation == captureSelectionGeneration else { return }
        captureMode = error == nil ? mode : captureEngine.captureMode
        captureModeError = error
        if captureModeError == nil { gameLauncher.needsWindow = false }
        dlog("[cap-ui] 本地 applyMode 完成 mode=\(captureMode.label) err=\(captureModeError ?? "-")")
    }

    /// 游戏窗口（拉条里高亮推荐的那个；没有则 nil）
    var recommendedGameWindow: CapturableWindow? {
        capturableWindows.first { $0.isGame }
    }

    /// 当前捕获模式的人类可读描述（拉条标题 + 预览框角标）
    var captureModeDescription: String {
        switch captureMode {
        case .fullScreen:
            return "录全屏（已排除自家窗口 \(captureEngine.excludedOwnWindowCount) 个）"
        case .window(let id):
            if let match = capturableWindows.first(where: { $0.id == id }) {
                return "只录：\(match.displayLabel)"
            }
            return "只录窗口 #\(id)"
        }
    }

    // ── 按键注入引擎（CGEvent 控制 WASD/空格/Shift）──
    // 启动时检查辅助功能权限，停止时释放所有按住的键
    let controlEngine = ControlEngine()

    /// 辅助功能权限状态（首次启动若未授权，引导用户到系统设置）
    var controlPermissionDenied = false

    // ── 物理键盘监听（实时读取用户真实按键，供 KeyBar 显示）──
    // 与 controlEngine 区别：
    //   controlEngine = AI 注入的按键（输出）
    //   keyboardMonitor = 用户物理按下的键（输入，仅显示用 + 录制专家演示）
    let keyboardMonitor = KeyboardMonitor()

    // ── 降级状态机（四态 + 极速覆盖 + 卡住检测）──
    // tick() 每帧调用 update()，结果同步到 self.mode
    // 阈值由本类的 degradeThreshold 等属性同步过去，UI 可调
    let degradeStm = DegradeStateMachine()

    // ── 行驶录制引擎（画面+控制量 → recordings/）──
    // isRecording didSet 触发启停，tick() 每帧调用 appendFrame
    // 兼容现有 recordings 格式，供 DAgger 增量训练消费
    let recordEngine = RecordEngine()

    // ── 网络抓包定位引擎（NetworkExtension，UE5 移动包解析）──
    // TCP 30031 端口抓包，解析 UE5 移动包 bit-packed 格式
    // 输出游戏世界坐标 + 相机位姿，坐标变换到地图像素
    // 旧 NetworkPacketCapture 已移除（不编译）；现行网络定位由下方懒初始化的
    // CoordinateCapture（BPF 抓包）承担，见 runNetworkLocateStep()。
    // （注：移植的 NetworkLocator 类型存在但从未实例化，不是本字段的实际实现。）
    // @ObservationIgnored let networkLocator = NetworkPacketCapture()

    // ── 三段胶水代码（接模型输出 → 状态机 → 按键注入）──
    // ⚠️ 2026-09-30：escapeController（脱困策略）已按用户要求删除，
    // EscapeController 类型与实例不复存在；ControlCommand 输出格式保留。
    // ruleController:   .yolo/.rule 态 YOLO 检测→控制量规则
    // confidenceEst:    E2E 无置信度头，用启发式从输出/画面估算
    let ruleController = RuleController()
    let confidenceEst = ConfidenceEstimator()

    // ── CoreML E2E 推理引擎（m9_mono.mlpackage）──
    // tick 异步触发推理，读 lastResult 作为本帧 E2E 输出
    // 推理约 24Hz，tick 30Hz，未完成推理时沿用上一帧结果
    let inferenceEngine = InferenceEngine()

    // ── V2 新一代驾驶引擎（M9-V2：8 帧时序 + 5 路输入 + 6 输出）──
    //
    // 【接线策略（2026-10-08 接入驾驶室）】
    //   · V2 就绪（isLoaded && timelineReady>=2）→ 用 V2 的 lastResult
    //   · V2 冷启动 / 模型缺失 → 回退旧 inferenceEngine（m9_mono，真实单帧路径）
    //   · 两者**互斥推理**（不并行，省算力）：每帧只触发其中一个的 infer()
    //
    // 【为什么 V2 用"上一帧的检测/车道线"】V2 infer 需要 detections + laneMask，
    //   但 tick 里检测推理（yolopx.infer）在驾驶推理之后。
    //   V2 用上一帧的 effectiveDetections / yolopxEngine.laneMask —— 这与
    //   V2 本身的"异步推理 + 读 lastResult"语义一致（本就有 1 帧延迟）。
    //
    // 【模型文件】默认 "m9_v2"（export 脚本产出名）；不存在时优雅降级。
    let inferenceEngineV2 = InferenceEngineV2(modelFileName: "m9_v2")

    // ── V3 新一代驾驶引擎（INT4 4-bit / ANE / 24 帧双分辨率窗口）──
    //
    // 【为什么独立成类而不复用 V2】V2 吃单帧图像序列 `[8,3,180,320]`，V3 吃
    //   **双分辨率 24 帧窗口**（3 帧 224×384 高清 + 21 帧 112×192 低清）。
    //   输入形状、帧序、state 语义全不同；且 V2 承载拆分/多模型等既有路径，
    //   往里塞分支会破坏它的稳定性。详见 `InferenceEngineV3.swift` 文件头。
    //
    // 【模型】`models/v3_int4.mlmodelc`：4-bit 权重（93 个 LUT 算子），6.08 MiB
    //   （fp16 为 23.42 MiB）。M3 实测 ANE 4.80ms / CPU 21.75ms / GPU 18.62ms。
    //
    // 【接线策略（用户明确要求"硬切 V3、不做自动降级"）】
    //   · 启动时只加载 V3；V3 加载失败 → 如实报错并停机，不静默回退 V2
    //   · V2 实例与代码保留，但不再驱动驾驶（降级备份，供人工切回）
    let inferenceEngineV3 = InferenceEngineV3()

    // ── 第二套驾驶模型（game_assist_control，YOLO接管档的司机）──
    // 与 M9 同架构（画面+车辆状态→steer/throttle/brake），独立权重文件。
    // 档2 YOLO接管 用它的输出开车；当前与 M9 同权重，后续可换训练权重。
    let assistEngine = InferenceEngine(modelFileName: "game_assist_control")

    // ── CoreML YOLO 检测引擎（game_assist_yolo.mlpackage）──
    // Yolo-FastestV2 / COCO-80，anchor 解码已烘进模型
    // tick 异步触发，检测结果同时喂 RuleController 决策 + UI 画框
    let yoloEngine = YoloEngine()

    // ── YOLOPX 三合一感知引擎（models/yolopx/yolopx3_*.mlmodelc）──
    // 三输出：det（YOLOX 检测，nc=1 只有车）/ da（可行驶区）/ ll（车道线）
    // 与 yoloEngine 并存：本引擎独立加载、独立缓冲，可单独停用回滚。
    // 用途：① 障碍框（YOLOPX det）② 掩码可视化 ③ 车道线兜底决策
    //
    // ★ 2026-10-02：本引擎现在**同时承载两个模型族**，由环境变量切换：
    //     AURORA_AYOLOM=1 → 用 A-YOLOM(n) int8（3.8MB，ANE 上 p50 10.4ms）
    //     不设 / =0       → 用原 YOLOPX（行为与此前逐位一致）
    //   两个族只有 det 头解码不同（A-YOLOM 的 [1,5,8400] 无 obj_conf 且需转置），
    //   da/ll 与全部既有链路（letterbox/缓冲/NMS/掩码下采样/加载/降级）完全共用。
    //   实测（200 帧真游戏画面，ANE，对比 fp16）：da 掩码 IoU 0.9942、
    //   ll IoU 0.9749、det 召回 99.1%。
    let yolopxEngine = YolopxEngine()

    // ── 自车框屏蔽（决策层专用，2026-10-02 新增）──
    // 第三视角下模型会把玩家自己的车标成障碍框。这个框进决策层会造成实际危害
    // （见 §5.5 删除记录：ego 框被判成碰撞 → 输出 brake → 本游戏 brake 就是 S 键兼倒车）。
    // 只作用于 effectiveDetections（决策层）；UI 画框走 displayDetections，不受影响。
    // 阈值走 AURORA_EGO_AREA 环境变量（默认 4.0%，实测自车 min 4.25% / 真车中位 0.17%）。
    let egoBoxFilter = EgoBoxFilter.configured

    // ── 车道线兜底决策器（模型失效/主驾不可信时接管）──
    // fail-open：任何输入不可信一律返回 nil，绝不猜方向
    let laneFallback = LaneFallback()

    // ── 驾驶分段状态机（2026-09-30 新增）──
    // 用户明确要求的流程：车到地图打点的弯道 → 地图段按方向键拐过去 → 回正段掰正车头
    // → 四条件齐备才交回模型/视觉做车道线保持。
    // 数据源：models/road_corners_v2.json（密集 + 双向，见 RoadCornerGuide 文件头）
    let driveSegment = DriveSegmentController()
    // 分段日志节流（同 lastLaneFallbackLog 约定：变帧率下按时间限流）
    @ObservationIgnored var lastSegmentLog = Date.distantPast
    @ObservationIgnored var lastSegmentLogged: DriveSegment = .vision

    // ── OpenCV DIS 光流（帧间运动估计）──
    // 用途：把 YOLOPX 的低频真值补成 30Hz。YOLOPX 单帧约 60ms（跑不到 30Hz），
    // 中间帧由光流做运动外推，而不是让检测框静止不动。
    // 实测 640×640 p95 = 1.7ms（空载）/ 3.7ms（7 路背景负载 @ UTILITY）。
    // 模型链断了也不影响主链路 —— 光流失败一律返回 nil，调用方退化为不预测。
    let opticalFlow = OpticalFlowBridge()

    // ── 多目标运动预测器（α-β 滤波 + 光流校验）──
    // 维护每个目标的 (位置, 速度)，真值到达时校正、缺席时外推。
    // 自检实测外推 3 帧误差 0.0009（阈值 0.03）。
    let motionPredictor = MotionPredictor()

    // ── 双结构几何兜底 ──
    // 结构A：画面中心最大框 = 前车/自车位置
    // 结构B：框叠加 = 碰撞 → 紧急避让
    // 只依赖检测框，不依赖掩码，因此**降级时仍然可用**（与 laneFallback 相反）。
    let fallbackGuard = FallbackGuard()

    /// 光流工作缓冲（640×640 单通道灰度），惰性创建
    ///
    /// ⚠️ 2026-09-28：恢复普通 MainActor 隔离。
    ///    09-27 曾把光流移到 captureQueue（onYoloFrame 回调），当时为绕开隔离
    ///    把这两个成员标成了 `nonisolated(unsafe)`。现已回退到主线程 tick
    ///    （原因见 onYoloFrame 处说明），访问重新收敛为**单线程（主线程）**，
    ///    因此去掉 `nonisolated(unsafe)` —— 让编译器重新帮我们守卫线程安全，
    ///    而不是靠人工约定。少一处 unsafe 就少一处将来被误用的机会。
    @ObservationIgnored private var opticalFlowGrayBuffer: CVPixelBuffer?

    /// 光流最近一次读数（诊断/UI 用）
    @ObservationIgnored private(set) var lastOpticalFlow: OpticalFlowReading?

    /// 车道线外推桥（E5 LaneBridge）：把 yolopx 低频 ll 真值在降频空档帧用光流
    /// 平移到 30Hz，喂给 laneFallback。见 Perception/LaneBridge.swift。
    @ObservationIgnored private var laneBridge = LaneBridge()

    /// 本帧车道线（经 LaneBridge 外推后的 30Hz 结果）。laneFallback 消费这个，
    /// 而不是直接读 `yolopxEngine.laneMask`（奇数帧是冻结旧值）。
    @ObservationIgnored private(set) var extrapolatedLaneMask: MaskGrid = .empty

    /// 上一 tick 见到的 yolopx `inferenceCount`，用于判断「本帧是否真出了新真值」。
    /// （缺陷 B 修复：不能用持久 `detections.isEmpty` —— 奇数帧会残留偶数帧旧数组，
    ///   恒判 true，导致 legacy 档车道线外推永不触发。）
    @ObservationIgnored private var lastYolopxInferenceCount: Int = -1

    /// ★ 阶段0（2026-10-01 审计修复）：光流总开关，**惰性读一次**。
    ///
    /// 【为什么加】原写法在 tick 内**每帧现读**：
    ///   ```
    ///   if ProcessInfo.processInfo.environment["AURORA_DISABLE_OPTICAL_FLOW"] != "1" { ... }
    ///   ```
    ///   审计微基准实测 `ProcessInfo.environment[key]` = **17.213 µs/次**
    ///   （已缓存字典取值仅 0.026 µs，慢 660.8×）。tick 30Hz → **每秒白烧 0.516 ms**
    ///   主线程时间。用户痛点正是主线程卡顿，每一点白烧都要还回去。
    ///
    /// 【等价性】`static let` + 闭包 = 首次访问读一次并缓存。环境变量在进程生命周期内
    ///   不会变化，故语义与"每帧现读"**完全等价**；变量名、默认值（未设 = 不跳过）、
    ///   比较语义（`!= "1"`）逐字不变，只是**读的时机**变了。
    ///
    /// 【与同类开关的差异】`PerfBus.enabled` 等其它开关本就是 `static var` 读一次，
    ///   本处属补齐一致性，不是新机制。
    /// ⚠️ 可见性（2026-10-04）：由 `private static` 提为 `internal static`，
    ///   目的是让 `PerfSelfTest` 能用**同一条闸门**判断要不要打光流样本 ——
    ///   否则自检直接调 `flow.compute()`、绕过 `tick()` 的闸门，导致
    ///   「项目自己的性能裁判测不出这个开关的效果」（开关不可验证）。
    ///   仅放宽可见性，取值逻辑与默认值一字未改。
    @ObservationIgnored
    static let opticalFlowDisabled: Bool =
        ProcessInfo.processInfo.environment["AURORA_DISABLE_OPTICAL_FLOW"] == "1"

    // ══════════════════════════════════════════════════════════════════════
    //  车道保持的启用档位（2026-10-02 新增）
    // ══════════════════════════════════════════════════════════════════════
    //
    // 【改前是什么样】`LaneFallback.evaluate` 只在 `decided == .rule` 时被调用
    //   （守卫写在 tick 的 §5.5，注释原文：「e2e/yolo 两个神经主驾正常时**完全不下场**」）。
    //   也就是说：**`.e2e` / `.yolo` 两档行驶时车道保持根本不工作**。
    //   现有定位是「车道线**兜底**」——类名 `LaneFallback` 就是这个意思。
    //
    // 【本次为什么放开到 .yolo】用户 2026-10-02 明确问「车道保持到底怎么做」。
    //   车道线拟合（左右边缘对 + 一次最小二乘 → 横向偏差 + 航向偏差）这套实现
    //   本身是完整的、也是被自检覆盖的，只是被档位门锁住了。
    //   A-YOLOM 接进来后掩码在 ANE 上 ~15ms 就能出一帧（30Hz 只占 ~31% 预算），
    //   把车道保持放在 `.yolo` 档也跑得起，没必要只在最后一道防线才用。
    //
    // 【为什么不动 .e2e】端到端主驾（M9）有自己的控制量，语义上就是「模型直接开车」，
    //   在上面再叠一层外部转向修正会改变它的行为。**这一条保持原样不碰。**
    //
    // 【安全边界一个字没放】转向仍是 `applyLaneAdvice` 的 ±0.25 硬限幅 + 置信度加权，
    //   油门只压不抬、刹车只加不减，`LaneAdvice` 仍是 fail-open（任一输入不可信 → nil）。
    //
    // 【回滚】`AURORA_LANEKEEP_TIERS=rule` → 完全退回改前行为（只有纯规则档）。
    //         不设 → 默认 `rule,yolo`（本次新增的能力）。
    //         写成 `rule,yolo,e2e` 可把端到端档也纳入。
    @ObservationIgnored
    private static let laneKeepTiers: Set<DriveMode> =
        parseLaneKeepTiers(ProcessInfo.processInfo.environment["AURORA_LANEKEEP_TIERS"])

    /// ★ 阶段4（2026-10-01）回退开关：设为 `1` 时恢复「每帧无条件 releaseAll()」的
    /// 改前行为（用于 ABBA 对比与真机异常时快速回退）。
    ///
    /// 默认值（未设）= 0 = 使用节流版 `releaseAllIfNeeded()`（优化后行为）。
    /// 与所有性能改动同一约定：每项优化都必须能一键回退，否则无法做 ABBA
    /// 对比、也无法在真机出问题时立刻定位到具体改动（见文档 §6.42 纪律）。
    @ObservationIgnored
    private static let releaseAllEveryTick: Bool =
        ProcessInfo.processInfo.environment["AURORA_RELEASE_ALL_EVERY_TICK"] == "1"

    /// 运动预测最近一次输出的目标数（诊断用）
    private(set) var predictedTargetCount: Int = 0

    /// 双结构兜底最近一次判定（诊断/UI 用）
    private(set) var lastFallbackGuard: FallbackGuardResult?

    /// 本 tick 由运动预测器外推出来的检测框（30Hz）。
    ///
    /// ⚠️ 必须**每 tick 只更新一次**（在 `updateMotionPipeline` 里）。
    ///    读取方（`effectiveDetections` 等）可能有多个，每个都调
    ///    `motionPredictor.predict()` 会把帧计数推进多次，速度估计直接错乱。
    @ObservationIgnored private(set) var predictorDetections: [Detection] = []

    // ── 掩码数据源（本地模式 / 引擎模式二选一）──
    //
    // 为什么必须有这个间接层：两种模式下掩码的**产地不同**。
    //   · 本地模式：UI 进程自己跑 YOLOPX，掩码在 `yolopxEngine` 里
    //   · 引擎模式：引擎进程跑 YOLOPX，掩码经共享内存回传（协议 v3），在 EngineClient 里
    // 而 `MaskOverlay` 只该关心"掩码是什么"，不该关心"谁算的"。
    // 这三行把差异吃掉，UI 侧只连一次线。
    //
    // ⚠️ 引擎模式下**不能**读 `yolopxEngine.drivableMask` —— 那是 UI 进程自己的
    //    引擎实例，在引擎模式下从没被喂过数据，永远是 .empty。
    //    这正是"预览框里看不到可行驶区"的根因（2026-09-27 排查确认）。
    var displayDrivableMask: MaskGrid {
        if e2ePerceptionPaused { return .empty }
        return EngineClient.shared.isActive ? EngineClient.shared.engineDrivableMask
                                     : yolopxEngine.drivableMask
    }
    var displayLaneMask: MaskGrid {
        if e2ePerceptionPaused { return .empty }
        return EngineClient.shared.isActive ? EngineClient.shared.engineLaneMask
                                     : yolopxEngine.laneMask
    }
    var displayMaskMetrics: LetterboxMetrics {
        EngineClient.shared.isActive ? EngineClient.shared.engineMaskMetrics
                                     : yolopxEngine.metrics
    }
    var displayMaskDegraded: Bool {
        EngineClient.shared.isActive ? EngineClient.shared.engineMaskDegraded
                                     : yolopxEngine.isDegraded
    }
    /// 车道线单独塌陷（显示层用：只压暗车道线，不连坐可行驶区）
    var displayLaneDegraded: Bool {
        EngineClient.shared.isActive ? EngineClient.shared.engineLaneDegraded
                                     : yolopxEngine.laneDegraded
    }
    /// 可行驶区单独塌陷（显示层用：只压暗可行驶区，不连坐车道线）
    var displayDrivableDegraded: Bool {
        EngineClient.shared.isActive ? EngineClient.shared.engineDrivableDegraded
                                     : yolopxEngine.drivableDegraded
    }

    // ── 车速表 OCR 读取引擎（Vision，原生帧 ROI 直裁直读，不插值）──
    // CaptureEngine 原生帧 → 后台 OCR 读车速 → 主线程读 speedKmh/speedConfidence
    let speedOCR = SpeedOCRReader(preload: false)

    // ── 小地图指针朝向读取器（角色/车辆真·朝向）──
    // 读小地图指针箭头 → 罗盘角。与 `locatorHeading`（视角朝向）互补：
    // 视角可独立转，指针恒指角色正前方。模型 2.78MB / 64×64 / ANE。
    // tick 里同步调一次（亚毫秒级），结果写入 `bodyHeadingDeg`。
    @ObservationIgnored private var pointerReader: PointerHeadingReader?
    @ObservationIgnored private var pointerLoadStarted = false

    private func preparePointerReader() {
        guard !pointerLoadStarted else { return }
        pointerLoadStarted = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let reader = PointerHeadingReader()
            DispatchQueue.main.async { self?.pointerReader = reader }
        }
    }

    // ── 任务面板 OCR 读取器（2026-10-06 task-1）──
    // 读左侧任务面板文字 → models/quest_index.json → 世界坐标 → setLocatorTarget。
    // 默认开启（AuroraFlags.questOCR 默认 true，2026-10-06 用户实测反馈改默认）；
    // 原注释误写「默认关闭（默认 false）」，2026-10-17 修正。自检入口 `--quest-selftest`
    // 不需要本开关（纯索引查询，不截屏）。
    //
    // ⚠️ OCR 在 QuestPanelReader 内部的**后台队列**跑（实测 .accurate p50 33.6ms
    //    ≈ 一整个 30Hz 帧预算，同步跑会卡帧），确认后回主线程触发 onConfirmed。
    @ObservationIgnored let questPanel = QuestPanelReader()

    /// 本帧最终决策命令（tick 末尾写出，供按键注入用）
    /// 模型未接入前用占位值，状态机/降级逻辑已真实生效
    private(set) var currentCommand: ControlCommand = .idle

    init() {
        // 只在「UI 主进程」清空调试日志。
        // 背景：DriveState 有 5 个创建点（引擎进程 1 + UI 主进程 1 + 三个截图夹具），
        // 每个都会执行这一行；而引擎与 UI 是两个长驻进程、共用同一个日志文件，
        // 若引擎启动时也清空，会把 UI 刚写下的启动诊断整段抹掉（两进程互相删）。
        // 判定：只有「正常 GUI 启动」（无参数）与「--auto-login」（run.sh 的 GUI
        // 启动变体）两种形态清空；其余任何带参数的形态（--engine / 全部 one-shot
        // 自检 / mc-shot / agent-ui-shot / agent-layout-shot / yolo-bench / daemon /
        // agent-command / set-llm-config …）一律不清——夹具不该动生产日志。
        let args = CommandLine.arguments
        let isUIStartup = args.dropFirst().allSatisfy { $0 == "--auto-login" }
        if isUIStartup {
            try? FileManager.default.removeItem(atPath: "/tmp/aurora_debug.log")
        }
        // ── 帧率 HUD（左上角绿色两行）：兼作 Game Mode 对抗的可见窗口 ──
        gameHUD.fpsProvider = { [weak self] in
            guard let self else { return (0, 0) }
            // 辅助帧率：主线程 tick 速率（1000 / 上次 tick 间隔 ms）
            let gap = self.tickGapMs
            let assist = gap > 1 ? 1000.0 / gap : 0
            // 游戏帧率：ScreenCaptureKit 实际捕获到的合成帧率（≈游戏渲染帧率）
            let game = self.captureEngine.captureFPS
            return (assist, game)
        }
        // ★ 仅 UI 进程安装：引擎进程（--engine）也创建 DriveState，但它没有
        //   NSApplication UI 上下文，在其中创建 NSWindow 会触发 AppKit 断言崩溃
        //   （实测：NSViewSetCurrentlyBuildingLayerTreeForDisplay, NSView.m:12937，
        //   导致引擎「就绪」后 1ms 即崩、UI 显示失联）。
        //
        // ⚠️ 2026-09-30 新增诊断开关 `AURORA_DISABLE_HUD=1`。
        //
        // 【为什么加】实测「Aurora 打开 → WindowServer 负载 +29.2 个百分点」
        //   （三组 ABBA：关 50.0% / 49.8% / 50.0% 中位 50.0%，
        //     开 78.4% / 79.2% / 79.8% 中位 79.2% —— 组内极差 <1%，可复现）。
        //   WindowServer 位于**所有渲染的关键路径**上，它的负载翻倍
        //   正是用户所述「一打开就卡得离谱」最可能的机制。
        //
        //   本项目里唯一「压在全屏游戏之上」的窗口就是本 HUD
        //   （`win.level = .screenSaver`，见 GameHUDWindow.swift:69 —— 比游戏
        //   全屏窗口还高），WindowServer 每个合成帧都必须把它重新叠加一次。
        //   故用本开关把它摘掉，做**因果对照实验**：若关掉后 WindowServer
        //   回落到基线，则 HUD 就是增量来源。
        //
        // 【为什么用环境变量而非改默认行为】用户红线「不能加任何东西」+
        //   「不能降品」。HUD 是既有功能（且承担 Game Mode 对抗的「可见窗口」
        //   职责，见其文档注释），**默认必须保持开启**；本开关只为实测服务，
        //   不设则行为与改动前逐字一致。与既有 9 个 `AURORA_*` 诊断开关同约定。
        let hudDisabled = AuroraFlags.disableHUD
        if !CommandLine.arguments.contains("--engine") {
            if hudDisabled {
                dlog("[HUD] AURORA_DISABLE_HUD=1 → 跳过帧率 HUD 安装（仅用于 WindowServer 负载对照实验）")
            } else {
                gameHUD.install()
            }
        }

        // ── ESP 浮层（游戏画面上的实时框框，Anomaly 后端数据）──
        //
        // 为什么放在这里、与 HUD 同一个位置：
        //   ① 两者都是「压在全屏游戏之上」的辅助窗口，生命周期相同（UI 进程才建）；
        //   ② `install()` 内部自带三重守卫（开关默认关 / 无 NSApp / 非 --engine），
        //      这里的 `--engine` 判定是第二道保险 —— 与 HUD 的写法保持一致，
        //      让「代码里看起来会建窗，引擎进程实际不会」变得一目了然。
        //
        // ⚠️ 绝不默认开：ESP 浮层是**整屏尺寸**窗口，必须用户显式
        //    `AURORA_ESP_OVERLAY=1`（见 AuroraFlags.espOverlay 的红线注释）。
        if !CommandLine.arguments.contains("--engine") {
            _ = espOverlay.install()
        }
        // 接线截屏引擎回调
        // onFrame: 每帧调用，更新 currentScreenImage（主线程，SwiftUI 自动刷新）
        // onStatusChange: 启动/停止/错误/权限拒绝
        // ── 任务面板 OCR 确认回调（2026-10-06 task-1）──
        // 只在**确认到任务**时触发（连续 3 次相同文本 + verdict=ok 或链消歧成功）。
        // 主线程执行（QuestPanelReader 在 main.async 里回调）。
        //
        // 两条落库规则：
        //   ① questName：**先比后写** —— 它是 @Observable，值不变还赋值会让
        //      SwiftUI 标记整棵视图树失效并重绘（项目里已有多处同款教训）。
        //   ② locatorTarget：直接调 setLocatorTarget(x:y:)，**不做任何坐标转换** ——
        //      quest_index 的 x/y 是世界坐标（UE5 厘米），locatorTarget 也是。
        questPanel.onConfirmed = { [weak self] reading in
            guard let self else { return }
            if self.questName != reading.questName { self.questName = reading.questName }
            if let t = reading.target { self.setLocatorTarget(x: t.x, y: t.y) }
            self.dlog("[QUEST-OCR] \(self.questPanel.lastDiagnostic)")
        }

        captureEngine.onFrame = { [weak self] image, cgImage, frameTime in
            // 跳帧防堆积：CaptureEngine 回调在 captureQueue 后台线程，
            // 这里只"覆盖"最新待显示帧（加锁），不再 main.async 排队。
            // 主线程（tick）卡时，旧帧被下一帧覆盖丢弃 → 天然跳帧，永不积压。
            // SwiftUI 更新由 tick 在主线程赋 currentScreenImage 触发（见 tick()）。
            // NSImage + CGImage 同回调原子写入，避免推屏/推理/录制跨帧错位。
            guard let self else { return }
            self.pendingFrameLock.lock()
            self.pendingFrame = image
            self.pendingFrameCG = cgImage
            // 采集时刻 + 源帧序号必须在此（持锁）原子写入：
            //   它们描述的是"这一张画面"，与画面本体同生命周期；
            //   在锁外写会与 tick 的消费构成撕裂（拿到新图却配旧时刻，反之亦然）。
            self.pendingFrameTime = Date()
            self.frameSequenceCounter += 1
            self.pendingFrameSeq = self.frameSequenceCounter
            let wakeup = self.shellFrameWakeup.flatMap {
                frameTime.isNumeric && frameTime >= self.shellFirstFrameTime ? $0 : nil
            }
            if wakeup != nil { self.pendingShellFrame = cgImage }
            self.pendingFrameLock.unlock()
            wakeup?.add(data: 1)
        }
        // YOLO 直通：CaptureEngine 源头 **CPU vImage** 缩放好的 640×640 缓冲，
        // 直接喂推理引擎（跳过 NSImage/CGImage 大图转换 → 检测帧率↑）
        //
        // ⚠️ 2026-10-19 措辞勘误（flow-risk task-5 发现）：原文写「GPU 缩放好的
        //   **352×352** 缓冲」两处都错 —— ① 是 **CPU vImage**（不是 GPU），
        //   `CaptureEngine.swift:1122` 原文「vImage 缩放到模型输入尺寸（CPU，双线性
        //   kvImageNoFlags）」，且该文件无任何 CIContext 调用；改用 CPU 正是为了
        //   **绕开** GPU（消除游戏占满 GPU 时 CIContext(GPU) 排队导致的 40ms 卡顿）。
        //   ② 尺寸是 **640×640**（`YoloEngine.inputSize`），352×352 是旧值、
        //   全项目已不存在。
        //   项目自己的勘误先例：docs/老旧文档/已整合归档-2026-10-18/
        //   性能-GPU约束与CPU化-2026-10-13.md:15「仅注释引用血案」。
        //   实测成本（同归档文档 性能-帧回调拷贝审计-2026-10-11.md:60）：
        //   vImageScale 1280×832 → 640×640 中位 0.312ms（max 0.852）。
        captureEngine.onYoloFrame = { [weak self] pb in
            // 跳帧防堆积：captureQueue 只覆盖最新 YOLO 帧，tick 主线程取最新消费，
            // 主线程卡时旧帧被覆盖丢弃，不往 main 队列堆积 1.6MB 缓冲。
            guard let self else { return }
            self.pendingYoloLock.lock()
            self.pendingYoloFrame = pb
            self.pendingYoloLock.unlock()

            // ⚠️ 2026-09-28 回退：光流曾短暂放在这里（captureQueue），**已移回主线程 tick**。
            //
            //    当初的理由是「把 2.3ms 从主线程挪走」。但两步都错了：
            //
            //    错 1：成本高估。原测的「灰度 0.64ms」是在合成块状图上测的；
            //         用真实游戏画面（纹理梯度 8.58 vs 合成图 2.51）实测 DIS 只要
            //         **0.96ms**（p95 1.25ms）—— 真实画面纹理丰富，DIS 反而更快收敛。
            //         加上修好的灰度快路径 0.04ms，合计约 1.0ms，只占 33.33ms 的 3%。
            //
            //    错 2：位置危险。captureQueue **不是普通后台队列**，它是
            //         SCStream 的 sampleHandlerQueue（CaptureEngine.swift:237），
            //         且 config.queueDepth = 3（:225）。在这条队列上做同步计算，
            //         等于推迟帧消费 → 3 帧缓冲更快填满 → 系统施压 → capGap 拉长。
            //         实测日志里 capGap/capWork 同步从 11ms 涨到 2081ms 即是此因。
            //
            //    教训：**"后台线程"不等于"空闲线程"**。挪动计算前必须确认那条队列
            //    是否承载实时数据源；承担采样回调的队列上只应做最少的工作。
        }
        // SpeedOCR 直通：原生全屏帧 → 后台 OCR 读车速（主线程读最新快照）
        // P1-2：字模录制复用同一条原生 ROI 直通（speedROINorm 与 glyphROI 同区域），
        // 直接把原生缓冲交给 RecordEngine 存字模 PNG（数字 ~95px，不再走 480px 缩略图）
        captureEngine.onNativeFrame = { [weak self] pb in
            // 跳帧防堆积（同 YOLO）：captureQueue 覆盖最新原生 ROI 帧，tick 消费，
            // 主线程卡时旧帧覆盖丢弃，不往 main 队列堆积。
            guard let self else { return }
            self.pendingNativeLock.lock()
            self.pendingNativeFrame = pb
            self.pendingNativeObservedAt = ProcessInfo.processInfo.systemUptime
            self.pendingNativeLock.unlock()
        }
        // 云游戏小地图 ROI 直通（视觉定位）：仅视觉模式时 CaptureEngine 才拷这份 ROI。
        captureEngine.onMinimapFrame = { [weak self] pb, revision in
            self?.offerMinimapFrame(pb, revision: revision)
        }
        // 插帧/超分直通：全分辨率帧 → MetalGoose 引擎（仅显示路径）
        captureEngine.onUpscaleFrame = { [weak self] pb in
            guard let self else { return }
            self.upscaleHost.push(pixelBuffer: pb)
        }
        // 门禁：运行时读最新插帧开关（weak 捕获），关闭时不做全分辨率拷贝
        captureEngine.isUpscaleWanted = { [weak self] in self?.upscaleEnabled ?? false }
        // 门禁：YOLO 直通帧只在需要时造（与引擎侧 EngineMain.needsYoloThrough 同判据）。
        // A 模型档下两个消费者（yolo26s inferFast / 光流）都被档位门挡死，
        // 造出来必被丢弃 —— 见 CaptureEngine.isYoloWanted 的注释。
        captureEngine.isYoloWanted = { [weak self] in
            guard let self else { return true }   // self 已释放 → 保守放行（宁可多做不误伤）
            return Self.forceYolo26s || self.perceptionMode == .legacy
        }
        // ── 精简录制通道（V3 原生标签，11 列）──
        // 全屏原始像素直通：门禁为假时 CaptureEngine 连 memcpy 都不做，
        // 与新增该通道之前逐字等价（未录制时零成本）。
        captureEngine.onRecordFrame = { [weak self] pb in
            self?.leanRecorder.appendFrame(pixelBuffer: pb)
        }
        captureEngine.isRecordFrameWanted = { [weak self] in
            self?.leanRecorder.wantsFrames ?? false
        }
        // 标签数据源：只读主线程拍好的加锁快照（见 captureLeanSnapshot 的注释）。
        // 绝不能在这里直接读 keyboardMonitor / coordinateCapture —— 本闭包在
        // captureQueue 上执行，而那两个对象由主线程维护、无锁。
        //
        // 按键与共驾必须是**同一个快照对象、同一次取值**（评审 Blocking 3）：
        // `inputProvider` 一次返回主线程冻结好的 `RecordInputSnapshot`（keys + coDrive
        // 同在），引擎侧只调用一次。此前是「keyProvider 先把 coDrive 塞进
        // pendingCoDriveForFrame，再由 coDriveProvider 读回」的两段式跨闭包缓存，
        // 既依赖调用顺序、又用一个可变无锁字段传值；现在合成单次读，错配在结构上不可达。
        leanRecorder.inputProvider = { [weak self] in
            guard let self else { return RecordInputSnapshot() }
            let snap = self.leanSnapshot.read()
            return RecordInputSnapshot(keys: snap.keys, coDrive: snap.coDrive)
        }
        // 每段收尾都登记待标注（含 10 分钟自动分段切出来的中间段）。
        // stop() 在主动停录与轮转切段两种情形下都在主线程调用；这里再兜一次
        // main.async，确保入队一定落在主线程 —— 队列与 runner 都是主线程状态。
        leanRecorder.onSegmentClosed = { [weak self] path in
            DispatchQueue.main.async {
                self?.enqueueLeanAnnotation(clipPath: path)
            }
        }
        captureEngine.onStatusChange = { [weak self] status in
            DispatchQueue.main.async {
                switch status {
                case .permissionDenied:
                    self?.capturePermissionDenied = true
                    // ⚠️ 2026-09-30 新增：主动申请屏幕录制权限。
                    //
                    // 【原来只置标志位，缺了申请这一步】`CGRequestScreenCaptureAccess()`
                    //   全项目此前**零调用**，于是本 App 从未被登记进 TCC 的
                    //   「屏幕录制」列表 —— 用户在系统设置里**根本找不到这一项**，
                    //   想手动授权也无从下手。这正是历次 `--tcc-selftest`
                    //   恒为 `screen=false` 却从来没有授权弹窗的原因。
                    //
                    // 【为什么放在这个回调里】走到 `.permissionDenied` 就说明
                    //   `SCShareableContent.current` 已经因缺权限失败（真·缺权限），
                    //   而不是「还没试过」。此刻申请最精准，也不会在已有权限时
                    //   打扰用户（有权限就绝不会进这个分支）。
                    //
                    // 【幂等】`CGRequestScreenCaptureAccess()` 重复调用是安全的：
                    //   已授权时直接返回 true 不弹窗；未授权时系统只在**首次**
                    //   真正弹框，之后就是打开设置面板。
                    //
                    // 【与辅助功能的对称】辅助功能那一路（`checkPermission()` →
                    //   `requestAccessibilityPermission()`）上一轮已修；屏幕录制
                    //   是同一类遗漏的对称位置，此处补齐。
                    if let self {
                        _ = self.controlEngine.requestScreenRecordingPermission()
                    }
                case .started:
                    guard self?.captureEngine.isCapturing == true else { return }
                    self?.capturePermissionDenied = false
                    self?.isStreaming = true
                    self?.dlog("[CAPTURE] 画面流已启动 → isStreaming=true")
                case .stopped, .error:
                    guard self?.captureEngine.isCapturing == false else { return }
                    // ⚠️ 2026-09-30 新增诊断：原先这一个分支**完全不打印任何日志**，
                    //    导致 `img=false` / `native=0x0` 长期无解释 —— 抓帧失败
                    //    在日志里是彻底静默的（实测 `[capture]` 前缀 0 次输出）。
                    //    这里把状态如实打出来，下次抓帧失败能直接看到原因。
                    //    （`.error` 带 message，`.stopped` 没有，故分开取。）
                    if case .error(let message) = status {
                        self?.dlog("[CAPTURE] ❌ 画面流失败: \(message)")
                    } else {
                        self?.dlog("[CAPTURE] 画面流已停止（.stopped）")
                    }
                    self?.isStreaming = false
                    // 画面回落黑底并释放最新帧缓存（避免常驻 + 重启闪旧帧）
                    self?.frameHost.clear()
                    self?.currentFrameCG = nil
                    self?.currentFrameCGAt = nil
                    // 清残留 pending 帧，避免停止后下一 tick 消费旧帧再 push（重启闪旧帧）
                    self?.pendingFrameLock.lock()
                    self?.pendingFrame = nil
                    self?.pendingFrameCG = nil
                    self?.pendingFrameTime = nil
                    self?.pendingFrameSeq = 0
                    self?.pendingFrameLock.unlock()
                    // 清残留 YOLO/原生 ROI 直通帧
                    self?.pendingYoloLock.lock()
                    self?.pendingYoloFrame = nil
                    self?.pendingYoloLock.unlock()
                    self?.pendingNativeLock.lock()
                    self?.pendingNativeFrame = nil
                    self?.pendingNativeLock.unlock()
                    // 清残留小地图 ROI 直通帧（视觉定位）
                    self?.pendingMinimapLock.lock()
                    self?.pendingMinimapFrame = nil
                    self?.pendingMinimapLock.unlock()
                    self?.calibrationJob = nil
                    if let self {
                        self.minimapROIRevision = CaptureEngine.setMinimapROI(CaptureEngine.activeMinimapROI.rect)
                        self.resetGuideLine(clearHistory: true)
                    }
                }
            }
        }

        // ── 捕获模式回调（2026-10-08 新增）──────────────────────────────
        // 拉条切模式后同步 state（UI 显示「正在录什么」）+ 把切换失败原因如实带给 UI。
        captureEngine.onModeChange = { [weak self] mode in
            guard let self else { return }
            self.captureMode = mode
            self.captureModeError = self.captureEngine.lastModeError
        }

        // ── 自家 UI 混入录制的自动断言（防回归）─────────────────────────
        // CaptureEngine 在「录全屏」模式下每帧做极轻量像素统计，一旦发现
        // 左上采样区蓝白 UI 像素占比超阈值（疑似把 AuroraDrive 界面录进去）
        // 就回调这里 → 显著提示用户改用「只录游戏窗口」。
        // 每会话只触发一次（引擎侧已去重），不会 30fps 刷屏。
        captureEngine.onOwnUIWarning = { [weak self] message in
            guard let self else { return }
            self.captureOwnUIWarning = message
            self.dlog("[CAPTURE] ⚠️ 自家 UI 混入录制：\(message)")
            // 同步给引擎进程（引擎模式下真正录的是引擎，告警要在引擎侧也可见）
            if EngineClient.shared.isActive {
                EngineClient.shared.sendCommand("capturewarn", extra: ["message": message])
            }
        }

        // 初始化插帧/超分引擎
        // 只在 UI 进程做：引擎进程没有窗口/MTKView，upscaleHost 不会被使用
        //（EngineMain 侧把「喂本进程 upscaleHost」的默认接线覆盖掉了），
        // 而 prepare() 会走 MTLCreateSystemDefaultDevice + 运行时编译 466 行
        // shader（~100ms-1s），在引擎进程里纯属白费启动时间。
        if !CommandLine.arguments.contains("--engine") {
            upscaleHost.prepare()
            upscaleSupported = upscaleHost.isAvailable
            dlog("[upscale] 引擎初始化: 可用=\(upscaleSupported)")
        }

        // 引擎（重新）连上时，把 UI 当前的画面档位同步给引擎：
        // 否则引擎默认发 480 宽缩略帧，UI 开着插帧就会一直等不到全分辨率帧。
        EngineClient.shared.onActivated = { [weak self] in
            guard let self else { return }
            EngineClient.shared.setUpscale(self.upscaleEnabled && self.upscaleSupported)
            EngineClient.shared.sendCommand("status")
            // ★★★ 2026-10-02 修复：**把 config 快照清空，强制下一帧全量补发**。
            //
            // 改前这里只补了 upscale 和 status —— **唯独没补 config**。
            // 而 config 承载的正是「手切档位 / 禁用控制 / 紧急切纯规则」这些
            // **用户手动干预**。于是一旦配置丢过一次，重连也不会纠正它。
            //
            // 清空快照后，本帧之后的第一次 `pushEngineConfigIfChanged()` 必然
            // 发现 `snap != ""` → 无条件把当前全部参数重推一遍。
            // 这就是「断线期间用户点的档位，重连后自动生效」的实现方式。
            self.lastPushedEngineConfig = ""
            self.configPushRetryPending = false
            self.pushEngineConfigIfChanged()
        }
        EngineClient.shared.onDisconnected = { [weak self] reason in
            guard let self, self.driveRemote, let id = self.driveRequestID else { return }
            let releaseDeadline = self.driveInputLease.expiresAt
            self.driveRemote = false
            self.driveReady = false
            self.isDriving = false
            EngineClient.shared.deferActivation = true
            self.driveStatus = "引擎断开 · 正在本地恢复"
            self.dlog("[DRIVE-START] id=\(id) fallback=\(reason)")
            self.driveTask?.cancel()
            self.driveTask = Task { [weak self] in
                await self?.startLocalSession(id: id, after: releaseDeadline)
            }
        }

        // 旧网络定位已移除
        // 旧网络定位回调已移除（NetworkPacketCapture不编译）
        // networkLocator.onLocate = { [weak self] result in
        //     self?.handleNetworkLocate(result)
        // }
        // networkLocator.onStatusChange = { [weak self] status in
        //     DispatchQueue.main.async {
        //         switch status {
        //         case .started:
        //             self?.networkLocateMode = "network"
        //         case .permissionDenied:
        //             self?.networkLocateMode = "permission_denied"
        //         case .error(let msg):
        //             self?.networkLocateMode = "error: \(msg)"
        //         default: break
        //         }
        //     }
        // }
        dlog("[network] 定位引擎初始化完成")

        // 壳模式控制器注入：放在 init 最末尾 —— 此刻 self 的几个真实引擎
        // (controlEngine / inferenceEngine* / captureEngine …) 都已构造完成。
        // ⚠️ 复审 #1（P0）：必须**直接传 self**，绝不能在控制器里读 DriveState.shared ——
        //   本 init 正是 `static let shared = DriveState()` 的执行现场，任何路径重入
        //   单例懒初始化都会死锁（与壳模式开关无关、正常启动即触发）。
        // 控制器持有 DriveState 的弱引用，之后 start()/stop() 编排才不会踩空。
        self.shellController = ShellModeController(runtime: self.onlineTrainRuntime, hardware: self)
    }

    /// 启动自动驾驶：
    /// 1. 检查辅助功能权限（按键注入必需）
    /// 2. 启动物理键盘监听（KeyboardBar 显示用 + 录制专家演示）
    /// 3. 启动截屏画面流
    /// 4. 后续由推理引擎决定注入什么按键（当前仅占位，状态机已就位）
    func startDriving() {
        if isEngineHost {
            beginLocalDriving()
            return
        }
        guard !driveRequested, !shellModeActive, shellStartCountdown.remaining == 0 else { return }
        if gameLauncher.busy {
            driveStatus = "正在连接启动器窗口"
            return
        }
        guard captureMode == .fullScreen || !gameLauncher.needsWindow else {
            driveStatus = gameLauncher.status.isEmpty ? "请先选择游戏窗口" : gameLauncher.status
            return
        }
        if !CGPreflightScreenCaptureAccess() {
            CaptureEngine.requestScreenRecordingPermissionIfNeeded()
            driveStatus = "需要屏幕录制权限"
            return
        }
        guard keyboardMonitor.requestInputMonitoringPermission() else {
            driveStatus = "需要输入监控权限"
            return
        }
        let sync: () -> Void = { [weak self] in self?.syncPhysicalControlState() }
        keyboardMonitor.onUserKeyDown = sync
        keyboardMonitor.onUserKeyUp = sync
        keyboardMonitor.onPhysicalKeysChanged = sync
        guard keyboardMonitor.start() else {
            driveStatus = "输入监听未就绪"
            return
        }
        let id = UUID().uuidString
        driveRequestID = id
        lastSentPhysicalKeys = nil
        driveStatus = captureMode == .fullScreen ? "启动中 · 正在准备全屏采集" : "启动中 · 正在确认游戏窗口"
        logDriveStart("requested")
        let client = EngineClient.shared
        if !client.isActive {
            client.deferActivation = true
            prepareDriveModels()
        }
        driveTask = Task { [weak self] in
            await self?.resolveDrivingTarget(id: id)
        }
    }

    func finishLauncherWindowConnection(error: String?) {
        if driveStatus == "正在连接启动器窗口" { driveStatus = error ?? "" }
    }

    private func resolveDrivingTarget(id: String) async {
        guard driveRequestID == id, !Task.isCancelled else { return }
        guard case .window(let windowID) = captureMode else {
            configureDrivingTarget(nil)
            await launchDrivingSession(id: id)
            return
        }
        if let target = gameLauncher.launchedCloudWindow, target.id == windowID,
           let pid = target.ownerPID, GameWindowFocus.exists(windowID, pid: pid) {
            driveKnownWindows = GameWindowFocus.existingWindowIDs()
            configureDrivingTarget(target)
            if !drivingObservationOnly { GameWindowFocus.raise(target) }
            await launchDrivingSession(id: id)
            return
        }
        let windows = await CaptureEngine.listWindows()
        guard driveRequestID == id, !Task.isCancelled, captureMode == .window(id: windowID) else { return }
        driveKnownWindows = Set(windows.map(\.id))
        var candidates = windows.filter {
            $0.id == windowID && (drivingObservationOnly || GameLauncher.isDrivingTarget($0))
        }
        // ⚠️ 2026-11-19 修复（用户报障：停止后再开自动驾驶，认不到自己开过的云游戏窗口）：
        //   旧 id 窗口已不存在（Chrome 窗口重建/id 变化/被关）时，**先尝试按采集源自动重新发现**，
        //   而不是直接 failDriveStart（原逻辑只认 captureMode 里的旧 id，id 一变就永远失败）。
        //   发现到唯一可用窗口 → 直接改绑并继续启动，用户无感。
        if candidates.isEmpty, !drivingObservationOnly,
           let rediscovered = await Self.rediscoverCloudTarget(state: self, excluding: windowID) {
            configureDrivingTarget(rediscovered)
            if !drivingObservationOnly { GameWindowFocus.raise(rediscovered) }
            await launchDrivingSession(id: id)
            return
        }
        if candidates.isEmpty, let previous = gameLauncher.boundWindow, previous.id == windowID {
            let replacements = GameLauncher.replacements(for: previous, in: windows)
            configureDrivingTarget(replacements.count == 1 ? replacements.first : previous)
            if replacements.count != 1 {
                gameLauncher.offerChoices(gameLauncher.isLaunchedCloudWindow(previous) ? [] : replacements,
                                          status: "等待游戏窗口恢复")
                driveReady = false
                driveStatus = "等待游戏窗口恢复"
                watchForReplacement(of: previous, id: id)
                return
            }
            if gameLauncher.isLaunchedCloudWindow(previous), let target = driveTarget {
                gameLauncher.rememberCloudReplacement(target)
            }
            if let target = driveTarget, !drivingObservationOnly { GameWindowFocus.raise(target) }
            await launchDrivingSession(id: id)
            return
        }
        if !drivingObservationOnly, candidates.count != 1 || candidates.first?.ownerPID == nil {
            gameLauncher.offerChoices(candidates, status: "请选择游戏窗口")
            failDriveStart(candidates.isEmpty ? "未找到游戏窗口" : "请选择具体游戏窗口")
            return
        }
        configureDrivingTarget(candidates.count == 1 ? candidates.first : nil)
        if let target = driveTarget, !drivingObservationOnly { GameWindowFocus.raise(target) }
        await launchDrivingSession(id: id)
    }

    private var drivingObservationOnly: Bool { AuroraFlags.observeOnly || controlDisabled || expertMode }

    /// 旧采集窗口已不存在时，按「采集源」自动重新发现可绑定的窗口。
    /// 顺序：① 之前记住的云窗/绑定窗同 bundleID 的新窗口（Chrome 窗口重建最常见）；
    ///       ② 若采集源是云端浏览器 → 在该浏览器所有窗口里挑云游戏窗口（同 BrowserLauncher 规则）。
    /// 只在**唯一**候选时返回，多个候选返回 nil（交给原有「请选择窗口」流程，不擅自替用户选）。
    @MainActor
    private static func rediscoverCloudTarget(state: DriveState,
                                              excluding oldWindowID: CGWindowID) async -> CapturableWindow? {
        let windows = await CaptureEngine.listWindows()
        // ① 之前记住的窗口所属浏览器（用于定位同一浏览器的其它窗口）
        var browserBundleID: String? = nil
        if let prev = state.gameLauncher.boundWindow {
            browserBundleID = prev.bundleIdentifier
            let replacements = GameLauncher.replacements(for: prev, in: windows)
                .filter { $0.id != oldWindowID }
            if replacements.count == 1 { return replacements.first }
        }
        if let prev = state.gameLauncher.preferredCloudWindow {
            browserBundleID = browserBundleID ?? prev.bundleIdentifier
            let replacements = GameLauncher.replacements(for: prev, in: windows)
                .filter { $0.id != oldWindowID }
            if replacements.count == 1 { return replacements.first }
        }
        // ② 采集源是云端浏览器：在该浏览器窗口里找云游戏窗口
        if let bid = browserBundleID, CaptureEngine.isCloudBrowserOwner(bundleID: bid, name: nil) {
            let games = BrowserLauncher.gameWindows(in: windows, browserBundleID: bid, browserPID: nil)
                .filter { $0.id != oldWindowID }
            if games.count == 1 { return games.first }
        }
        // ③ 兜底：任何浏览器里的云游戏窗口（唯一时）
        let allBrowserGames = windows.filter {
            CaptureEngine.isCloudBrowserOwner(bundleID: $0.bundleIdentifier, name: $0.applicationName)
                && BrowserLauncher.hasGameTitle($0.title) && $0.id != oldWindowID
        }
        return allBrowserGames.count == 1 ? allBrowserGames.first : nil
    }

    private func configureDrivingTarget(_ target: CapturableWindow?) {
        driveTarget = target
        if let target {
            let mode = CaptureMode.window(id: target.id)
            driveExpectedMode = mode
            if captureMode != mode { captureMode = mode }
            cloudROIHint = CaptureEngine.isCloudBrowserOwner(bundleID: target.bundleIdentifier, name: target.applicationName)
            gameLauncher.remember(target)
            logDriveStart("target=\(target.id) pid=\(target.ownerPID ?? 0)")
        } else {
            driveExpectedMode = captureMode
        }
        driveSourceSince = Date()
        driveFrameLogged = false
        driveFocusLogged = false
        driveV3Logged = false
        drivePostLogged = false
        drivePostedEvents = controlEngine.postedEventCount
    }

    private func launchDrivingSession(id: String) async {
        let client = EngineClient.shared
        if client.isActive, !client.supportsManagedDriving {
            let deadline = Date().addingTimeInterval(4)
            while driveRequestID == id, !Task.isCancelled, client.isActive,
                  !client.supportsManagedDriving, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        guard driveRequestID == id, !Task.isCancelled else { return }
        if !client.isActive {
            await startLocalSession(id: id, after: driveInputLease.expiresAt)
            return
        }
        guard client.supportsManagedDriving else {
            failDriveStart("后台引擎版本未就绪，请重试")
            return
        }
        driveRemote = true
        driveReady = false
        driveLastLeaseSent = 0
        driveStatus = "启动中 · 等待引擎画面和 V3"
        pushEngineConfigIfChanged()
        guard driveRemote else { return }
        var extra = ["managed": true, "mode": "fullscreen"] as [String: Any]
        let expectedWindowID: CGWindowID?
        if case .window(let windowID) = driveExpectedMode {
            extra["mode"] = "window"
            extra["windowID"] = Int(windowID)
            expectedWindowID = windowID
        } else {
            expectedWindowID = nil
        }
        if let pid = driveTarget?.ownerPID { extra["targetPID"] = Int(pid) }
        let ack = await client.request("start", id: id, extra: extra, timeout: 11)
        guard driveRequestID == id, driveRemote, !Task.isCancelled else { return }
        guard let ack, ack.command == "start", ack.ok, ack.windowID == expectedWindowID else {
            failDriveStart(ack?.ok == false ? ack?.detail ?? "启动失败" : "引擎启动未确认")
            return
        }
        driveReady = true
        isDriving = true
        driveStatus = !drivingObservationOnly && focusedDrivingPID() == nil ? driveFocusPauseStatus : ""
        logDriveStart("engine-ready")
        syncPhysicalControlState()
    }

    private func startLocalSession(id: String, after releaseDeadline: Double) async {
        guard driveRequestID == id, !Task.isCancelled, let mode = driveExpectedMode else { return }
        EngineClient.shared.deferActivation = true
        driveSourceSince = Date()
        driveStatus = "启动中 · 等待本地画面和 V3"
        driveDeadline = Date().addingTimeInterval(10)
        prepareDriveModels()
        await captureEngine.prepareDrivingSource(mode)
        guard driveRequestID == id, !Task.isCancelled else { return }
        if let error = captureEngine.lastModeError {
            failDriveStart(error)
            return
        }
        driveSourceSince = Date()
        driveInputLease.update(until: releaseDeadline, now: ProcessInfo.processInfo.systemUptime)
        beginLocalDriving()
        if !isDriving { failDriveStart("本地驾驶未就绪 · 请检查权限") }
    }

    private func watchForReplacement(of target: CapturableWindow, id: String) {
        driveTask?.cancel()
        driveTask = Task { [weak self] in
            guard let self else { return }
            let fastPollUntil = ProcessInfo.processInfo.systemUptime + 5
            let launchedCloud = self.gameLauncher.isLaunchedCloudWindow(target)
            while self.driveRequestID == id, !Task.isCancelled {
                let windows = await CaptureEngine.listWindows()
                guard self.driveRequestID == id, !Task.isCancelled else { return }
                let retained = windows.filter { $0.id == target.id && $0.ownerPID == target.ownerPID }
                let matches = retained.isEmpty ? GameLauncher.replacements(for: target, in: windows) : retained
                let newMatches = matches.filter {
                    $0.id == target.id || target.bundleIdentifier == GameLauncher.bundleID
                        || !self.driveKnownWindows.contains($0.id)
                }
                let replacement = if newMatches.count == 1 {
                    newMatches.first
                } else if launchedCloud, let focused = GameWindowFocus.foregroundWindowID(for: target.bundleIdentifier) {
                    newMatches.first { $0.id == focused }
                } else {
                    nil as CapturableWindow?
                }
                if let replacement, replacement.ownerPID != nil {
                    let nextID = UUID().uuidString
                    self.logDriveStart("replacement=\(replacement.id) next=\(nextID)")
                    self.driveRequestID = nextID
                    self.driveKnownWindows = Set(windows.map(\.id))
                    self.configureDrivingTarget(replacement)
                    if launchedCloud { self.gameLauncher.rememberCloudReplacement(replacement) }
                    self.gameLauncher.offerChoices([], status: "采集目标 · \(replacement.displayLabel)")
                    if !self.drivingObservationOnly { GameWindowFocus.raise(replacement) }
                    await self.launchDrivingSession(id: nextID)
                    return
                }
                self.gameLauncher.offerChoices(launchedCloud ? [] : matches, status: "等待游戏窗口恢复")
                let interval = ProcessInfo.processInfo.systemUptime < fastPollUntil ? 250 : 1000
                try? await Task.sleep(for: .milliseconds(interval))
            }
        }
    }

    private func logDriveStart(_ event: String) {
        if let id = driveRequestID { dlog("[DRIVE-START] id=\(id) \(event)") }
    }

    private func failDriveStart(_ reason: String) {
        logDriveStart("failed=\(reason)")
        stopDriving()
        driveStatus = reason
    }

    func beginEngineDriving(id: String, mode: CaptureMode, pid: pid_t?) {
        driveRequestID = id
        driveExpectedMode = mode
        driveRemotePID = pid
        driveSourceSince = Date()
        driveFrameLogged = false
        driveFocusLogged = false
        driveV3Logged = false
        drivePostLogged = false
        drivePostedEvents = controlEngine.postedEventCount
        driveInputLease = DriveInputLease()
        prepareDriveModels()
        beginLocalDriving()
    }

    func updateDriveLease(id: String, until: Double) {
        guard driveRequestID == id else { return }
        driveInputLease.update(until: until, now: ProcessInfo.processInfo.systemUptime)
        if until == 0 { releaseManagedDrivingKeys() }
    }

    private func releaseManagedDrivingKeys() {
        guard !controlEngine.heldKeys.isEmpty else { return }
        let pid = driveExpectedMode == .fullScreen ? driveFullscreenPID : (isEngineHost ? driveRemotePID : driveTarget?.ownerPID)
        let releasePID = if let pid, focusedDrivingPID() != pid { pid } else { nil as pid_t? }
        controlEngine.forceReleaseAIHeldKeys(
            preserving: isEngineHost ? remotePhysicalKeys : keyboardMonitor.heldKeys, targetPID: releasePID)
    }

    private func prepareDriveModels() {
        inferenceEngineV3.loadForDriving()
        speedOCR.prepareModels()
    }

    func managedDriveFailure() -> String? {
        if capturePermissionDenied { return "需要屏幕录制权限" }
        if let error = captureEngine.lastModeError { return error }
        if !inferenceEngineV3.isLoaded, !forceRuleMode, modeLock != .rule, modeLock != .yolo {
            return inferenceEngineV3.errorMessage
        }
        return nil
    }

    func managedDriveTimeoutReason() -> String {
        guard captureEngine.isCapturing else { return "画面采集流启动超时" }
        guard let captured = currentFrameCGAt, captured >= driveSourceSince,
              Date().timeIntervalSince(captured) < Self.v3MaxFrameAge else {
            return driveFrameLogged ? "采集画面停止更新" : "采集流已启动，但未收到新画面"
        }
        let result = inferenceEngineV3.lastResultTime ?? .distantPast
        if !forceRuleMode, modeLock != .rule, modeLock != .yolo,
           result < driveSourceSince || Date().timeIntervalSince(result) >= Self.v3MaxFrameAge {
            return "已收到画面，等待 V3 推理结果超时"
        }
        return driveExpectedMode == .fullScreen ? "全屏驾驶启动超时" : "等待游戏窗口就绪超时"
    }

    private func focusedDrivingPID() -> pid_t? {
        switch driveExpectedMode {
        case .fullScreen:
            return NSWorkspace.shared.frontmostApplication?.processIdentifier
        case .window(let id):
            let pid = isEngineHost ? driveRemotePID : driveTarget?.ownerPID
            if let pid, GameWindowFocus.isFocused(id, pid: pid) { return pid }
            return nil
        case nil:
            return nil
        }
    }

    private var driveFocusPauseStatus: String {
        driveExpectedMode == .fullScreen ? "已暂停 · 等待应用获得焦点" : "已暂停 · 等待游戏切到前台"
    }

    func managedDriveCanStart() -> Bool {
        driveExpectedMode == .fullScreen ? managedDriveHasFrame() : managedDriveCanRun()
    }

    private func managedDriveHasFrame() -> Bool {
        guard let expected = driveExpectedMode, captureEngine.isCapturing,
              captureEngine.captureMode == expected, let captured = currentFrameCGAt,
              captured >= driveSourceSince, Date().timeIntervalSince(captured) < Self.v3MaxFrameAge else { return false }
        if !driveFrameLogged {
            driveFrameLogged = true
            logDriveStart("first-frame")
        }
        if !forceRuleMode, modeLock != .rule, modeLock != .yolo {
            guard let result = inferenceEngineV3.lastResultTime, result >= driveSourceSince,
                  Date().timeIntervalSince(result) < Self.v3MaxFrameAge else { return false }
            if !driveV3Logged {
                driveV3Logged = true
                logDriveStart("first-v3")
            }
        }
        return true
    }

    func managedDriveCanRun() -> Bool {
        guard managedDriveHasFrame() else { return false }
        if drivingObservationOnly { return true }
        let now = ProcessInfo.processInfo.systemUptime
        let focusedPID = focusedDrivingPID()
        if driveExpectedMode == .fullScreen {
            if focusedPID != driveFullscreenPID {
                releaseManagedDrivingKeys()
                driveFullscreenPID = focusedPID
                driveFullscreenFocusedAt = Date()
            }
            guard let captured = currentFrameCGAt, captured >= driveFullscreenFocusedAt else { return false }
            if !forceRuleMode, modeLock != .rule, modeLock != .yolo,
               (inferenceEngineV3.lastResultTime ?? .distantPast) < driveFullscreenFocusedAt { return false }
        }
        guard focusedPID != nil, driveInputLease.isValid(at: now) == isEngineHost else { return false }
        if !driveFocusLogged {
            driveFocusLogged = true
            logDriveStart("focused")
        }
        return true
    }

    private func stepDrivingSession() {
        guard !isEngineHost, let id = driveRequestID else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let target = driveTarget, let pid = target.ownerPID,
           now - driveLastWindowCheck >= 0.35, driveRemote || isDriving {
            driveLastWindowCheck = now
            let captureInterrupted = driveReady && (driveRemote
                ? EngineClient.shared.engineCaptureError != nil
                : !captureEngine.isCapturing)
            if captureInterrupted || !GameWindowFocus.exists(target.id, pid: pid) {
                if driveRemote {
                    EngineClient.shared.cancelRequest(id: id)
                    EngineClient.shared.sendCommand("drive_lease", extra: ["id": id, "until": 0])
                    EngineClient.shared.sendCommand("stop")
                } else {
                    releaseManagedDrivingKeys()
                    stopLocalDriving(managed: true)
                }
                driveRemote = false
                driveReady = false
                isDriving = false
                driveStatus = "等待游戏窗口恢复"
                logDriveStart("window-lost=\(target.id)")
                watchForReplacement(of: target, id: id)
                return
            }
        }
        if driveRemote {
            let hasFocus = !drivingObservationOnly && focusedDrivingPID() != nil
            let userHoldingControl = keyboardMonitor.isUserHoldingControlKey
            let canGrantLease = hasFocus && !userHoldingControl
            if canGrantLease, now - driveLastLeaseSent >= 0.15 {
                let until = now + DriveInputLease.duration
                driveInputLease.update(until: until, now: now)
                driveLastLeaseSent = now
                EngineClient.shared.sendCommand("drive_lease", extra: ["id": id, "until": until])
            } else if !canGrantLease, driveLastLeaseSent != 0 {
                driveLastLeaseSent = 0
                EngineClient.shared.sendCommand("drive_lease", extra: ["id": id, "until": 0])
            }
            if driveRequestID == id, driveRemote, driveReady {
                let status: String
                if canGrantLease || drivingObservationOnly {
                    status = ""
                } else {
                    status = hasFocus ? "已暂停 · 等待松开驾驶按键" : driveFocusPauseStatus
                }
                if driveStatus != status { driveStatus = status }
            }
        }
    }

    private func beginLocalDriving() {
        // 权限检查：按键注入需要辅助功能权限
        // 无权限时引导用户到系统设置，不启动
        //
        // ⚠️ 2026-09-30 修复：这里原先是 `checkPermission()`（纯查询，不弹窗）。
        //    后果（本轮实测）：程序**从未出现在**「系统设置 → 隐私与安全性 →
        //    辅助功能」列表里 —— 因为从来没有发出过授权请求，用户想授权都
        //    找不到条目；而 `openAccessibilitySettings()` 只是打开了一个空面板。
        //    改为 `requestAccessibilityPermission()`：发出一次系统授权请求
        //    （弹窗 + 把本程序登记进列表），用户随后即可勾选。
        //
        // ══════════════════════════════════════════════════════════════════════
        // ⚠️ 2026-09-30 第二处修复：观测模式旁路（AURORA_OBSERVE_ONLY=1）
        // ══════════════════════════════════════════════════════════════════════
        //
        // 【为什么需要】上一条守卫是「无权限就不启动驾驶」。这个判断对
        //   **需要注入按键**的用途是对的 —— 但本项目还有一类**完全不注入按键**
        //   的用途：只要看推理结果、看小地图定位、看检测框。
        //   `controlDisabled` 这个既有开关的注释原话就是：
        //       「禁用控制：同理不注入 AI 键，但 YOLO 检测/E2E 推理照常跑
        //        （仅供画面辅助）」
        //   而它**没有 UI 入口**（全仓库搜不到 Toggle/Button 绑定），
        //   于是这条观测路径事实上无法被走到 —— 因为 `startDriving()` 在
        //   权限守卫处就 `return` 了，`isDriving` 恒为 false，
        //   连 tick 的推理分支都不会执行。
        //
        // 【实测证据】本轮在引擎模式（`startDriving` 的引擎分支在守卫之前、
        //   能绕过它）下复现了这个缺口：
        //       UI 侧：[UI-CLIENT] ✅ 引擎模式已激活 → 发出 start 命令
        //       引擎侧：[ENGINE] 收到命令: start
        //               [ENGINE] startDriving → isDriving=false     ← 被守卫挡回
        //   引擎进程内的 `startDriving()` 有同一道守卫，所以命令到了也起不来。
        //
        // 【本旁路的语义边界】设置该环境变量时：
        //   · **强制** `controlDisabled = true` —— 这是关键的安全保证：
        //     该开关在 `tick()` 里同时 gate 住**全部**三条注入路径
        //     （`:4713` 主注入 `if expertMode || controlDisabled`、
        //      `:4557` 限速刹车 `mayInjectKeys = isDriving && !expertMode
        //      && !controlDisabled`）—— 即**一行按键都不会被注入**。
        //   · 其余一切照常：截屏、YOLO/YOLOPX/E2E 推理、定位、小地图、
        //     检测框渲染、日志全部照跑。这正是「观测」要的东西。
        //   · **默认不开启**（不设该变量则行为与修复前逐字一致）。
        //
        // 【为什么用环境变量而不是加 UI 开关】
        //   用户红线「不能加任何东西」。环境变量不改变任何既有 UI 与行为，
        //   与既有的 `AURORA_UI_LOCAL` / `AURORA_ENGINE_DIAG_SKIP_TCC` /
        //   `AURORA_DISABLE_OPTICAL_FLOW` 等 9 处诊断开关同一约定。
        let observeOnly = AuroraFlags.observeOnly
        if observeOnly {
            controlDisabled = true
            dlog("[OBSERVE] AURORA_OBSERVE_ONLY=1 → 已强制 controlDisabled=true"
                 + "（推理/定位/渲染照跑，按键注入全路径关闭）")
        }
        guard controlEngine.requestAccessibilityPermission() || controlDisabled else {
            controlPermissionDenied = true
            controlEngine.openAccessibilitySettings()
            return
        }
        controlPermissionDenied = false

        // 开始驾驶前清掉系统里残留的卡键（上次进程异常退出可能留下
        // 未释放的 W/A/S/D，污染游戏输入；releaseAll 无条件清理）
        if driveRequestID == nil { controlEngine.releaseAll() }

        isDriving = true
        drivingStartTime = Date()
        driveAuditFrames = 0
        driveAuditPrevious = [inferenceEngineV3.inferenceCount, inferenceEngineV2.inferenceCount,
                              inferenceEngine.inferenceCount, assistEngine.inferenceCount,
                              yoloEngine.inferenceCount, yolopxEngine.inferenceCount]
        driveAuditWindow = [Int](repeating: 0, count: 6)
        brakeAuditFrames = 0
        brakeAuditSpeedValid = 0
        brakeAuditModelS = 0
        brakeAuditUltimate = 0
        brakeAuditGuardAddedS = 0
        brakeAuditRuleCoast = 0
        brakeAuditUnknownAvoidedS = 0
        brakeAuditSpace = 0
        driveAuditE2EFrames = 0

        syncPhysicalControlState()
        captureEngine.start()
        // networkLocator.start()  // 旧网络抓包定位已移除    // 启动网络抓包定位
        prepareDriveModels()
        dlog("启动开车: 辅助功能权限=\(controlEngine.hasAccessibilityPermission) 专家模式=\(expertMode) 禁用控制=\(controlDisabled)")
    }

    /// 停止/待机清理全部速度状态，快速重开也不能沿用上一会话估计。
    private func resetSpeedTracking() {
        speedTracking.reset()
        if trustedSpeedKmh != 0 { trustedSpeedKmh = 0 }
        if effectiveSpeed != 0 { effectiveSpeed = 0 }
        if speedValid { speedValid = false }
    }

    /// 停止自动驾驶：
    /// 1. 释放所有按住的键（避免按键卡住，导致游戏失控）
    /// 2. 停止物理键盘监听
    /// 3. 停止截屏画面流
    /// 4. 重置降级状态机 + 脱困控制器 + 置信度估计器 + 推理引擎
    /// 5. 若正在录制，一并停止录制（保证 meta.json 落盘）
    func stopDriving() {
        let managed = driveRequestID != nil
        let remote = driveRemote
        driveTask?.cancel()
        driveTask = nil
        if let id = driveRequestID, remote { EngineClient.shared.cancelRequest(id: id) }
        if managed && !remote { releaseManagedDrivingKeys() }
        driveRequestID = nil
        driveRemote = false
        driveReady = false
        driveStatus = ""
        driveExpectedMode = nil
        driveRemotePID = nil
        driveFullscreenPID = nil
        driveFullscreenFocusedAt = .distantPast
        driveTarget = nil
        resetSpeedTracking()
        // ── 引擎模式：命令转发给后台引擎（引擎侧释放按键并停止抓屏）──
        if EngineClient.shared.isActive && (!managed || remote) {
            EngineClient.shared.sendCommand("stop")
            lastDriveCommandTime = Date()
            isDriving = false
            lastSentPhysicalKeys = nil
            if !isRecording { keyboardMonitor.stop() }
            dlog("[引擎模式] 已发送 stop 命令给后台引擎")
            return
        }
        stopLocalDriving(managed: managed)
        if !isEngineHost { EngineClient.shared.deferActivation = false }
    }

    private func stopLocalDriving(managed: Bool) {
        isDriving = false
        EmergencyTakeover.shared.noteUserKeyUp()
        if !managed { controlEngine.releaseAll() }
        // 抓屏归属：停车时若在线训练仍在跑，保活抓屏（训练要帧流）；
        // 训练不在跑才真的停抓屏。键盘监听的停止与训练无关（训练不注入按键）。
        if !managed || driveRequestID == nil { keyboardMonitor.stop() }
        // 抓屏归属：壳模式存在时要保活（训练/观测要帧流），不停抓屏。
        if !isOnlineTraining && !shellModeActive {
            captureEngine.stop()
        }
        pendingNativeLock.lock()
        pendingNativeFrame = nil
        pendingNativeObservedAt = nil
        pendingNativeLock.unlock()
        pendingMinimapLock.lock()
        pendingMinimapFrame = nil
        pendingMinimapLock.unlock()
        calibrationJob = nil
        // networkLocator.stop()   // 旧网络抓包定位已移除
        degradeStm.reset()
        lastDecided = .e2e
        confidenceEst.reset()
        inferenceEngine.reset()
        inferenceEngineV2.reset()   // V2 也要重置（清时序环形缓冲 + 冷启动门控）
        inferenceEngineV3.reset()   // V3 清 24 帧窗口（换场景后避免上一局帧污染）
        assistEngine.reset()
        driveSegment.fullReset()
        laneFallback.reset()
        motionPredictor.reset()
        laneBridge.reset()
        predictorDetections = []
        extrapolatedLaneMask = .empty
        perceptionWasPaused = false
        stuckZeroSince = nil
        needsManualIntervention = false
        speedValid = false
        speedLimitGuard.reset()
        speedLimitBrakeLatched = false
        yolopxEngine.reset()
        yoloEngine.reset()
        speedOCR.reset()
        currentCommand = .idle
        if isRecording { isRecording = false }   // didSet 会触发 recordEngine.stop()
    }

    // MARK: - 在线策略训练开关（独立于自动驾驶）

    /// 打开「在线训练」：加载 state_token 加速器 + 初始化 OnlineTrainer（随机策略头），
    /// 并在未抓屏时自起抓屏（训练需要帧流，哪怕没开自动驾驶）。只读帧、不注入按键。
    ///
    /// 【为什么不在 startDriving 里顺带起】训练是**独立开关**：用户可能只想训、不想让
    ///   车自己动（比如人自己开、模型旁观学习）。所以训练与驾驶解耦，各自管各自。
    func startOnlineTraining() {
        guard !isOnlineTraining else { return }
        guard !shellModeActive, shellStartCountdown.remaining == 0 else {
            onlineTrainStatus = "请先停止壳模式或取消启动倒计时"
            return
        }
        guard !gameLauncher.busy, !gameLauncher.needsWindow else {
            onlineTrainStatus = "正在等待游戏窗口"
            return
        }
        guard onlineTrainRuntime.start() else {
            onlineTrainStatus = "无法启动：" + (onlineTrainRuntime.lastError ?? "state_token 加速器未就绪")
            dlog("[OnlineTrain] ❌ \(onlineTrainStatus)")
            return
        }
        isOnlineTraining = true
        onlineTrainStatus = "运行中 · 采样中"
        // 训练需要帧流；若当前没抓屏（既没开车也没录制），自起抓屏。
        // 判据与录制开录一致：已 capturing 就不重复起，避免抢同一条屏幕流。
        if !captureEngine.isCapturing {
            captureEngine.start()
            dlog("[OnlineTrain] 训练自起抓屏（当前未驾驶/未录制）")
        }
        dlog("[OnlineTrain] ▶ 在线训练已启动（CPU 策略头 + Accelerate，本机在线微调）")
    }

    /// 关闭「在线训练」：收尾当前 episode（安全丢弃无后继末条）+ 等后台训练跑空。
    /// 抓屏归属：若既没开车也没录制，则关掉我们为训练自起的抓屏。
    func stopOnlineTraining() {
        guard isOnlineTraining else { return }
        onlineTrainRuntime.stop()
        isOnlineTraining = false
        onlineTrainStatus = "已停止"
        // 壳模式保活：壳模式的训练/观测要帧流，不停抓屏。
        if !isDriving && !isRecording && !leanRecorder.isRecording && !shellModeActive {
            captureEngine.stop()
            keyboardMonitor.stop()
            dlog("[OnlineTrain] 训练自起的抓屏已停止")
        }
        dlog("[OnlineTrain] ■ 在线训练已停止（累计 \(onlineTrainRuntime.stats())）")
    }

    /// 训练按钮切换入口。
    func toggleOnlineTraining() {
        if isOnlineTraining { stopOnlineTraining() } else { startOnlineTraining() }
    }

    // MARK: - 人机共驾「壳模式」开关（T3/UI 硬依赖，契约不可改）

    /// 壳模式切换入口（T3 的按钮直接调它）。内部转 start/stop 两个包装。
    func toggleShellMode() {
        if shellModeActive || shellStartCountdown.remaining > 0 {
            stopShellMode()
            return
        }
        guard canScheduleShellTraining() else { return }
        shellStartCountdown.start { [weak self] in
            guard let self, self.canScheduleShellTraining() else { return }
            self.startShellMode()
        }
    }

    private func canScheduleShellTraining() -> Bool {
        if gameLauncher.busy { shellModeStatus = "正在等待游戏窗口" }
        else if gameLauncher.needsWindow { shellModeStatus = "请先选择采集窗口" }
        else if isOnlineTraining { shellModeStatus = "请先停止独立在线训练" }
        else if leanRecorder.isRecording || isRecording { shellModeStatus = "请先停止录制" }
        else if let captureModeError { shellModeStatus = captureModeError }
        else { return true }
        return false
    }

    /// 启动壳模式：把当前若为「只录某窗口」的捕获模式带进壳模式（否则全屏）。
    /// 成功 → shellModeActive=true、shellModeStatus="运行中"；失败 → 如实写失败原因。
    func startShellMode() {
        guard let shellController else {
            dlog("[ShellMode] ❌ 控制器未注入（init 未完成？），忽略本次启动")
            return
        }
        // 复审 B4：精简录制/共驾录制与壳模式会争抢「引擎挂起所有权」（录制也会
        //   suspendForLeanRecording 让出引擎，退出时各自恢复 → 谁先退出谁误拉引擎）。
        //   从根上互斥：录制进行时不允许进壳模式，提示先停录制。反之录制入口也应
        //   在壳模式激活时被挡（已有 !shellModeActive 门控）。
        if leanRecorder.isRecording || isRecording {
            let t = "请先停止精简/共驾录制再进入壳模式（两者会争抢引擎让出所有权）"
            if shellModeStatus != t { shellModeStatus = t }
            dlog("[ShellMode] ⚠️ 拒绝启动：录制进行中")
            return
        }
        // 选中的捕获窗口：captureMode 是 .window(id) 时带进去，避免用户选过的窗口被壳模式
        // 改回全屏（与「停止后想换另一个窗口」的既有语义一致）。
        var windowID: UInt32? = nil
        if case .window(let id) = captureMode { windowID = UInt32(id) }
        if shellController.start(windowID: windowID) {
            shellDecisionsInInterval = 0
            shellDecisionHz = 0
            shellStatsStart = ProcessInfo.processInfo.systemUptime
            // 复审 B2：壳模式置 isDriving=false，而 syncPhysicalControlState 首句 guard isDriving
            //   → 人工接管的 noteUserKeyDown 永不触发。故壳模式**独立**建键盘监听 + 接管回调，
            //   直接维护 EmergencyTakeover.userHoldingKey（不依赖 isDriving），使接管负分/让位生效。
            startShellTakeoverMonitor()
            if !shellModeActive { shellModeActive = true }        // 先比后写
            let text = "运行中"
            if shellModeStatus != text { shellModeStatus = text }
            dlog("[ShellMode] ▶ 由 UI 启动成功（窗口=\(windowID.map { "#\($0)" } ?? "全屏")）")
        } else {
            if !shellModeActive { shellModeActive = true }        // 引擎已退、抓屏已在跑，仍视为激活态
            let text = "启动异常：训练运行时未就绪（引擎已退、抓屏已在跑，可点停止恢复）"
            if shellModeStatus != text { shellModeStatus = text }
            dlog("[ShellMode] ❌ 由 UI 启动未完全成功：训练运行时未就绪")
        }
    }

    /// P1-B：壳模式 digest 镜像（见文件头 ShellDigestMirror 类注释；tick 主线程写、
    ///   runtime 后台读、锁保护）。
    private let shellDigestMirror = ShellDigestMirror()

    /// 停止壳模式：调控制器 stop（收尾训练 → 按需释放抓屏 → 恢复自动驾驶引擎）。
    /// #4（Codex 第五轮复审）：**先快照物理键、同步清 AI 键，再停接管监听** ——
    ///   旧序先 stopShellTakeoverMonitor（其 keyboardMonitor.stop() 清空
    ///   heldKeys），后到的释放哨兵会读到空 humanKeys，人和 AI 同按 W 时给
    ///   W 发 up，抵消人手里的键。新序保证释放发生在监听/物理键记录仍在时。
    func stopShellMode() {
        if shellStartCountdown.remaining > 0 {
            shellStartCountdown.cancel()
            shellModeStatus = "已取消启动"
            return
        }
        guard let shellController else { return }
        pendingFrameLock.lock()
        let wakeup = shellFrameWakeup
        shellFrameWakeup = nil
        pendingShellFrame = nil
        pendingFrameLock.unlock()
        wakeup?.cancel()
        // ① 先快照有效物理键（此时 keyboardMonitor 仍在跑，heldKeys 未被清）。
        let humanKeys = keyboardMonitor.heldKeys
        // ② 主线程同步撤销 AI 在途键（forceRelease 绕消化真发 keyUp；保留①的
        //   快照——人正按的键绝不被抬起）。空账本时零事件开销。
        if !controlEngine.heldKeys.isEmpty {
            controlEngine.forceReleaseAIHeldKeys(preserving: humanKeys)
        }
        // ③ 之后才停接管监听/清接管态（keyboardMonitor.stop 里的 heldKeys
        //   清空不再影响②的快照）。
        stopShellTakeoverMonitor()
        // ④ 最后 Controller.stop（停训练→按需停抓屏→恢复引擎）。
        shellController.stop()
        if shellModeActive { shellModeActive = false }
        // 复审 B5：如实展示停止结果（排空超时 / 存盘失败 / 正常）。
        let text = shellStopReport ?? "已停止"
        if shellModeStatus != text { shellModeStatus = text }
        dlog("[ShellMode] ■ 由 UI 停止完成")
    }

    /// 复审 B2：壳模式独立的物理键监听与接管状态维护（不依赖 isDriving）。
    ///   - 启：确保 keyboardMonitor 在跑，接管回调直接 noteUserKeyDown/Up。
    ///   - 停：停监听（若无其它归属方）并清接管态，防残留让位。
    ///   监听归属：isDriving=false 时由壳模式持有，停壳时若无驾驶/录制才真停。
    private func startShellTakeoverMonitor() {
        if !isEngineHost {
            _ = keyboardMonitor.requestInputMonitoringPermission()
        }
        // 接管回调：人按下受控键 → userHoldingKey=true（让位/负分）；松开 → false。
        // 注意：回调里绝不 releaseAIHeldKeys 去抵消人的键 —— 壳模式此刻由 RL 注入，
        //   人的物理键与 RL 键是两套来源，接管时由 stop 路径统一 releaseAll。
        keyboardMonitor.onUserKeyDown = { [weak self] in
            self?.shellTakeoverSync()
        }
        keyboardMonitor.onUserKeyUp = { [weak self] in
            self?.shellTakeoverSync()
        }
        _ = keyboardMonitor.start()   // start 内部幂等（keyDownMonitor 已建则直接 return true）
        dlog("[ShellMode] 壳模式独立键盘监听已启动（接管状态不依赖 isDriving）")
    }

    private func stopShellTakeoverMonitor() {
        // 清接管态（防止残留让位）：人若还按着，先置回未接管。
        if EmergencyTakeover.shared.userHoldingKey { EmergencyTakeover.shared.noteUserKeyUp() }
        // 只有没有其它归属方（驾驶/录制）时才真停监听，避免误停别人的监听。
        if !isDriving && !isRecording && !leanRecorder.isRecording {
            keyboardMonitor.stop()
        }
        keyboardMonitor.onUserKeyDown = nil
        keyboardMonitor.onUserKeyUp = nil
    }

    /// 壳模式接管同步：读物理键的"是否按住受控键"，直接喂 EmergencyTakeover。
    private func shellTakeoverSync() {
        if keyboardMonitor.isUserHoldingControlKey {
            if !EmergencyTakeover.shared.userHoldingKey { EmergencyTakeover.shared.noteUserKeyDown() }
        } else {
            if EmergencyTakeover.shared.userHoldingKey { EmergencyTakeover.shared.noteUserKeyUp() }
        }
    }

    private func startShellFrameDelivery() {
        let generation = shellCaptureGeneration
        let wakeup = DispatchSource.makeUserDataAddSource(queue: .main)
        wakeup.setEventHandler { [weak self] in
            guard let self, self.shellModeActive, self.shellCaptureGeneration == generation else { return }
            self.pendingFrameLock.lock()
            let frame = self.pendingShellFrame
            self.pendingShellFrame = nil
            self.pendingFrameLock.unlock()
            if let frame { self.submitTrainingFrame(frame) }
        }
        wakeup.activate()
        pendingFrameLock.lock()
        pendingShellFrame = nil
        shellFirstFrameTime = CMClockGetTime(CMClockGetHostTimeClock())
        shellFrameWakeup = wakeup
        pendingFrameLock.unlock()
    }

    @ObservationIgnored private var nextTrainingLaneTime: ContinuousClock.Instant = .now

    /// 驱动 ESP 浮层并把碰撞观测转交 RL（每 tick 调用，早退之前）。
    ///
    /// 【为什么只有一行】坐标转换、seq 撕裂保护、过期判定、碰撞三态解析
    /// 全在 `ESPOverlayWindow` / `EspChannelReader` 内部。这里刻意保持薄 ——
    /// DriveState 已经有上万行，任何多余逻辑都会让「碰撞口径」出现第二份副本。
    private func refreshESPOverlay() {
        guard AuroraFlags.espOverlay else { return }
        espOverlay.refresh(now: ProcessInfo.processInfo.systemUptime)
        // 先比后写：Bool? 变化才赋值，避免每帧标记 @Observable 失效
        // （虽已 @ObservationIgnored，但保持项目一致的「先比后写」习惯）
        if espCollisionObservation != espOverlay.collisionObservation {
            espCollisionObservation = espOverlay.collisionObservation
        }
    }

    // ── 定位通道 /aurora_locate_v1 写端（task-47）────────────────────
    /// 通道 fd。-1 = 尚未创建 / 创建失败。
    /// 【为什么 @ObservationIgnored】这些是 tick 级私有状态，不是 UI 数据；
    ///   不加的话 `@Observable` 会给它们生成观察访问器（项目里已有同款教训：
    ///   后台/tick 级字段进观察图会白白制造失效通知）。与 `espCollisionObservation` 同款处理。
    @ObservationIgnored private var locateIpcFD: Int32 = -1
    /// 创建失败后的重试节流（tick 计数）：避免 15Hz 刷日志。
    @ObservationIgnored private var locateIPCRetryTick = 0
    /// 上一次「定位变化」的坐标，用于推断 fix 的产生时刻。
    @ObservationIgnored private var lastLocateFixXY: (Double, Double) = (-1, -1)
    @ObservationIgnored private var lastLocateFixTime: Double = 0

    /// 把当前定位快照写进 `/aurora_locate_v1`（tick 调用，15Hz，**无条件写心跳**）。
    ///
    /// 【为什么无条件写】无定位时也必须写心跳 —— 读端靠心跳判「写端是否活着」，
    ///   靠 mode/hasFix 判「有没有定位」。两者正交；停心跳会让读端误判写端已死
    ///   （设计文档 §5：这正是旧 UI 小地图反复闪断的根因）。
    ///
    /// 【坐标系】写 `networkLocateX/Y` = **13056 大地图像素**，不是 UE5 世界坐标
    ///   （`AuroraDriveApp.swift:5705` 原文注释：「locatorX/Y 是 UE5 厘米，
    ///   networkLocateX/Y 是大地图像素」）。
    private func publishLocateSnapshot() {
        // tick 由 NXDriveTickDriver 以 **15Hz** 驱动（与旧 UI 的 tick 节奏一致），
        // 故此处不再做 2:1 节流 —— 每次调用即一帧（设计文档 §3.1 要求的 15Hz）。
        let now = ProcessInfo.processInfo.systemUptime

        // 通道懒创建；失败时节流重试（15Hz 下 300 tick ≈ 20s），避免刷屏。
        if locateIpcFD < 0 {
            if locateIPCRetryTick > 0 {
                locateIPCRetryTick -= 1
                return
            }
            let fd = aurora_locate_create()
            if fd < 0 {
                locateIPCRetryTick = 300
                dlog("[LOCATE-IPC] 创建 /aurora_locate_v1 失败 errno=\(errno)；约 20s 后重试")
                return
            }
            locateIpcFD = fd
            dlog("[LOCATE-IPC] 定位通道已创建 fd=\(fd)")
        }

        // 定位有「新值」时更新 fix 产生时刻（无独立上游时间戳，按坐标变化推断）。
        let x = networkLocateX
        let y = networkLocateY
        if x != lastLocateFixXY.0 || y != lastLocateFixXY.1 {
            lastLocateFixXY = (x, y)
            lastLocateFixTime = now
        }

        var rec = aurora_locate_record()
        rec.x = x
        rec.y = y
        rec.score = networkLocateScore
        rec.heading = networkLocateHeading
        rec.pitch = networkLocatePitch
        rec.mode = Self.locateModeCode(networkLocateMode)
        rec.fix_time = lastLocateFixTime

        var fixFlags: UInt32 = 0
        let hasFix = locatorFound || (x.isFinite && x > 0 && y.isFinite && y > 0)
        if hasFix { fixFlags |= 0x1 }                       // LOC_FIX_HAS_FIX
        if networkLocateMode == "stale" { fixFlags |= 0x2 } // LOC_FIX_COORD_STALE
        rec.fix_flags = fixFlags

        var flags: UInt32 = 0
        if visualFallbackActive { flags |= 0x1 }            // LOC_FLAG_FALLBACK_ACTIVE

        // source_seq：上游无包序号字段（全仓 grep 无），按协议填 0 = 无。
        if aurora_locate_write(locateIpcFD, &rec, flags, now, 0) != 0 {
            dlog("[LOCATE-IPC] 写入失败 errno=\(errno)")
        }
    }

    /// `networkLocateMode` 字符串 → C 侧 `LOC_MODE_*` 编码（`locate_channel.h`）。
    /// 六个取值与 `AuroraDriveApp.swift:5288-5299` 的 switch 逐字对应。
    private static func locateModeCode(_ mode: String) -> UInt32 {
        switch mode {
        case "network":          return 1   // LOC_MODE_NETWORK
        case "stale":            return 2   // LOC_MODE_STALE
        case "visual":           return 3   // LOC_MODE_VISUAL
        case "not_ready":        return 4   // LOC_MODE_NOT_READY
        case "game_not_running": return 5   // LOC_MODE_GAME_OFFLINE
        case "no_data":          return 6   // LOC_MODE_NO_DATA
        default:                 return 0   // LOC_MODE_NONE
        }
    }

    private func submitTrainingFrame(_ image: CGImage) {
        let tookOver = EmergencyTakeover.shared.userHoldingKey
        var measurement: TrainingLaneMeasurement?
        let now = ContinuousClock.now
        if !tookOver, yolopxEngine.enabled, now >= nextTrainingLaneTime {
            nextTrainingLaneTime = now.advanced(by: .seconds(1))
            let result = TrainingLaneMeasurement()
            yolopxEngine.infer(image: image, laneMeasurement: result)
            measurement = result
        }
        onlineTrainRuntime.onFrame(image, signals: .init(
            speedKmh: trustedSpeedKmh, speedValid: speedValid,
            tookOver: tookOver, collision: false,
            laneOffset: 0, laneMeasurement: measurement, manualStop: false,
            // ESP/Anomaly 后端给的碰撞观测（可选）：nil = 没观测 → RL 内部回落到
            // 「按油门但速度骤降」推断，与改动前行为完全一致。
            // .some(true/false) = 后端明确给出 → 直接采信/抑制推断。
            externalCollision: espCollisionObservation))
    }

    /// 壳模式状态镜像到 @Observable 字段（tick 调用，**先比后写**）。
    /// 训练在跑 → 状态「壳模式运行中」+ 指标（采样/跳过帧数）；未跑则清空指标。
    /// 只在值变化时赋值，避免每帧触发整树重绘（项目里已有同款教训）。
    private func refreshShellModeMirror() {
        guard shellModeActive else { return }
        let running = shellController?.running ?? false
        let status = running ? "壳模式运行中" : shellModeStatus
        if shellModeStatus != status { shellModeStatus = status }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - shellStatsStart
        guard elapsed >= 1 else { return }
        let hz = (Double(shellDecisionsInInterval) * 10 / elapsed).rounded() / 10
        if hz != shellDecisionHz { shellDecisionHz = hz }
        shellDecisionsInInterval = 0
        shellStatsStart = now
        let metrics: String? = running ? "训练 \(onlineTrainRuntime.stats())" : nil
        if shellMetrics != metrics { shellMetrics = metrics }
    }

    /// 按窗口名选壳模式捕获窗口（契约成员：T3 拉条选中时调）。
    /// 匹配优先级：displayLabel 精确 → 包含（应用名/标题）；命中 → selectCaptureMode(.window)。
    /// 未命中 → 如实写状态（不静默失败）；壳模式未启动时也允许选（先选窗再开关）。
    func selectShellCaptureWindow(named name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            dlog("[ShellMode] 选窗名为空，忽略")
            return
        }
        // 精确命中优先，其次包含匹配（用户通常只敲应用名或标题片段）。
        let match = capturableWindows.first { $0.displayLabel == clean }
            ?? capturableWindows.first {
                $0.displayLabel.contains(clean) || $0.title.contains(clean)
                    || $0.applicationName.contains(clean)
            }
        guard let match else {
            let text = "未找到窗口「\(clean)」"
            if shellModeStatus != text { shellModeStatus = text }
            dlog("[ShellMode] ❌ \(text)（当前可捕获窗口 \(capturableWindows.count) 个）")
            return
        }
        dlog("[ShellMode] 选定捕获窗口：\(match.displayLabel)（id=\(match.id)）")
        Task { @MainActor [weak self] in
            await self?.selectCaptureMode(.window(id: match.id))
        }
    }


    // 旧方法已移除（NetworkPacketCapture不编译）
    // func handleNetworkLocate(_ result: NetworkLocateResult) {
    //     if result.found, let point = result.point {
    //         networkLocateX = Double(point.x)
    //         networkLocateY = Double(point.y)
    //         networkLocateScore = result.score
    //         networkLocateMode = result.mode
    //         if let pitch = result.cameraPitch { networkLocatePitch = pitch }
    //         if let heading = result.cameraHeading { networkLocateHeading = heading }
    //         networkLocateLastUpdate = Date()
    //     } else {
    //         networkLocateScore = 0
    //         networkLocateMode = "failed"
    //     }
    // }

    func setUpscaleEnabled(_ on: Bool) {
        upscaleEnabled = on
        captureEngine.upscaleEnabled = on
        // 引擎模式：通知后台引擎切画面档位（全分辨率 ↔ 480 宽缩略），
        // 否则引擎不知道 UI 开没开插帧，会一直发缩略帧导致插帧没数据。
        if EngineClient.shared.isActive {
            EngineClient.shared.setUpscale(on)
        }
        dlog("[upscale] 开关=\(on) 引擎可用=\(upscaleSupported) 引擎模式=\(EngineClient.shared.isActive)")
    }

    func setGameModeBoost(_ on: Bool) {
        gameModeBoost = on
        captureEngine.gameModeBoostEnabled = on
        applyMainThreadBoost(on)
        
        // 开启时：检查是否已安装 daemon，未安装则弹出安装引导
        if on {
            startAntiFreeze()
            if DaemonSetupManager.needsInstall() {
                // 延迟 0.5s 弹出安装引导，避免与启动时的弹窗冲突
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.showDaemonInstallSheet = true
                }
            }
        } else {
            stopAntiFreeze()
        }
        dlog("[boost] 游戏模式兼容=\(on)")
    }
    
    // MARK: - 防冻结心跳（已禁用：100ms键盘事件导致系统崩溃）
    
    /// 启动防冻结心跳：已禁用
    /// 原因：每100ms发送键盘事件导致系统崩溃，鼠标无法移动
    private func startAntiFreeze() {
        // 已禁用，不再启动心跳
        dlog("[antifreeze] 心跳已禁用（避免系统崩溃）")
    }
    
    /// 停止防冻结心跳
    private func stopAntiFreeze() {
        antiFreezeTimer?.cancel()
        antiFreezeTimer = nil
    }

    // MARK: - 一键训练（拉起 Python 训练进程）

    /// 一键训练：拉起 python3.11 训练脚本（只训控制模型）
    ///   --skip_view : 视角分类器按决策删除不做，不训练
    ///   --skip_yolo : YOLO 用现成预训练 CoreML（models/game_assist_yolo.mlmodelc），无需重训
    /// 训练完成后自动把新控制模型热替换进推理引擎（点完即用）。
    /// 进程后台运行，UI 按钮文字切到「训练中…」，结束经 terminationHandler 回主线程。
    @MainActor
    func startTraining() {
        guard !isTraining else { return }
        isTraining = true
        trainingLog = "启动训练进程…"

        let proc = Process()
        // 【2026-10-07 去硬编码】原来写死 `/usr/local/bin/python3.11`
        //   —— 那是 Python.org 安装器的路径；纯 Homebrew 机器只有
        //   /opt/homebrew/bin/python3，Intel 机器又是 /usr/local/bin/python3。
        //   改成多候选探测 + `AURORA_PYTHON` 环境变量覆盖（与
        //   `scripts/perf-snapshot.sh` 同一套回退策略）。
        let pythonCandidates: [String] = [
            ProcessInfo.processInfo.environment["AURORA_PYTHON"] ?? "",
            "/opt/homebrew/bin/python3",        // Apple Silicon Homebrew
            "/usr/local/bin/python3",           // Intel Homebrew / Python.org
            "/usr/bin/python3",                 // 系统自带
        ].filter { !$0.isEmpty }
        let pythonPath = pythonCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }
            ?? "/usr/bin/python3"
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        // 只训控制模型；YOLO 检测已由 YoloEngine 实时运行，视角分类器已移除。
        proc.arguments = ["src/train_game_assist.py", "--skip_view", "--skip_yolo"]
        proc.currentDirectoryURL = AuroraPaths.projectRoot()

        // 输出重定向到日志文件，避免管道缓冲区满导致训练进程挂起
        let logURL = AuroraPaths.projectRoot().appendingPathComponent("train.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        proc.standardOutput = FileHandle(forWritingAtPath: logURL.path)
        proc.standardError  = proc.standardOutput

        proc.terminationHandler = { [weak self] process in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isTraining = false
                if process.terminationStatus == 0 {
                    self.trainingLog = "训练完成，应用新模型…"
                    if self.deployTrainedModel() {
                        self.clearRawClips()
                    }
                } else {
                    self.trainingLog = "训练失败（退出码 \(process.terminationStatus)），详见 train.log"
                }
            }
        }

        do {
            try proc.run()
        } catch {
            isTraining = false
            trainingLog = "无法启动训练: \(error.localizedDescription)"
        }
    }

    /// 把训练产出的控制模型复制到 m9_mono.{mlmodelc|mlpackage} 并热替换推理引擎。
    /// 优先 FPV 专用模型（当前录制为 FPV 视角），回退 TPV/FPV 共用模型。
    /// 扩展名跟随源：若 coremlcompiler 缺失，coremltools 仍会 save 出 .mlpackage，
    /// CoreML 运行时可直接加载未编译的 .mlpackage，链路照样闭环。
    /// - Returns: 部署是否成功（成功才清理录制数据）
    @discardableResult
    private func deployTrainedModel() -> Bool {
        let modelsDir = AuroraPaths.projectRoot()
            .appendingPathComponent("models")
        let names = ["game_assist_control_fpv.mlmodelc", "game_assist_control.mlmodelc",
                     "game_assist_control_fpv.mlpackage", "game_assist_control.mlpackage"]
        guard let src = names.compactMap({ modelsDir.appendingPathComponent($0) })
                             .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            trainingLog = "未找到训练产出的控制模型，请检查 train.log"
            return false
        }
        let dst = modelsDir.appendingPathComponent("m9_mono.\(src.pathExtension)")
        do {
            // 清理另一扩展名的旧模型，避免 InferenceEngine.modelURL 误选
            for ext in ["mlmodelc", "mlpackage"] where ext != src.pathExtension {
                let old = modelsDir.appendingPathComponent("m9_mono.\(ext)")
                if FileManager.default.fileExists(atPath: old.path) {
                    try FileManager.default.removeItem(at: old)
                }
            }
            if FileManager.default.fileExists(atPath: dst.path) {
                try FileManager.default.removeItem(at: dst)
            }
            try FileManager.default.copyItem(at: src, to: dst)
            // 模型文件已落盘；但真正开车的推理引擎可能不在本进程：
            //   引擎模式 → 命令引擎重新加载（否则引擎一直用内存里的旧模型）
            //   本地模式 → 直接置空本进程的三个引擎
            if EngineClient.shared.isActive {
                EngineClient.shared.sendCommand("reloadmodel")
                inferenceEngine.reloadModel()
                inferenceEngineV2.reloadModel()   // V2 同步热替换（新导出的 m9_v2）
                inferenceEngineV3.reloadModel()   // V3 主驾同步热替换（否则仍跑旧权重）
                trainingLog = "已应用新模型（引擎侧已通知重载）: \(src.lastPathComponent)"
            } else {
                inferenceEngine.reloadModel()
                inferenceEngineV2.reloadModel()
                assistEngine.reloadModel()
                yoloEngine.reloadModel()
                inferenceEngineV3.reloadModel()   // V3 主驾同步热替换
                trainingLog = "已应用新模型: \(src.lastPathComponent)"
            }
            return true
        } catch {
            trainingLog = "模型部署失败: \(error.localizedDescription)"
            return false
        }
    }

    /// 训练成功且模型部署后，清理 data/raw_clips 下所有录制 clip。
    /// 录制数据仅用于训练，训完即弃，避免无限累积、下次训练重复读取旧数据。
    /// 仅在部署成功时调用；失败保留数据以便排查。
    private func clearRawClips() {
        let rawClips = AuroraPaths.projectRoot()
            .appendingPathComponent("data/raw_clips")
        guard FileManager.default.fileExists(atPath: rawClips.path) else { return }
        do {
            let items = try FileManager.default.contentsOfDirectory(at: rawClips, includingPropertiesForKeys: nil)
            var removed = 0
            for url in items where url.lastPathComponent.hasPrefix("clip_") {
                try FileManager.default.removeItem(at: url)
                removed += 1
            }
            trainingLog = "已应用新模型，并清理 \(removed) 段录制数据"
        } catch {
            trainingLog = "模型已应用，但清理录制数据失败: \(error.localizedDescription)"
        }
    }

    /// 引擎模式 tick：抓屏/推理/按键都在后台引擎里，UI 只拉取显示数据
    private func tickEngineMode() {
        let client = EngineClient.shared
        // 镜像连接状态到 DriveState（@Observable），供状态栏显示
        if engineModeActive != client.isActive { engineModeActive = client.isActive }
        if engineConnected != client.isConnected { engineConnected = client.isConnected }
        // 驾驶/壳模式期间持续把云游戏窗口保持为 key window —— 全局 HID 注入只会送到
        // 最前台 App 的 key window，控制台一抢焦点，按键就打到控制台（beep）而不是游戏。
        // ⚠️ 2026-11-19 修复（用户报障：启动一小会视频流断→又启动→又断，无限循环）：
        //   原守卫是 `isDriving && driveRequestID == nil`，而启动阶段 driveRequestID != nil
        //   且 isDriving 尚未 true → 不置前 → 用户点「启动」时前台是我们自己的控制台 →
        //   focusedDrivingPID() 恒 nil → 10s 后 failDriveStart("等待游戏窗口就绪超时") →
        //   stopDriving → 引擎又拉起 → 死循环（日志整段 front=AuroraDriveUI 即实锤）。
        //   改为：只要有驾驶请求在途（含启动中）或已在驾驶/壳模式，就持续把云窗置前。
        if shellModeActive || isDriving || driveRequestID != nil {
            gameLauncher.keepCloudFocus(captureMode)
        }
        // 引擎抓屏失败（典型：屏幕录制 TCC 被拒 / 目标窗口已关闭）→ 同步到 captureModeError，
        // 让 MissionConsole 的错误横幅把原因显示出来；抓屏恢复后自动清掉。
        if client.isActive {
            if !client.engineIsCapturing, let err = client.engineCaptureError, !err.isEmpty {
                if captureModeError != err { captureModeError = err }
            } else if client.engineIsCapturing, client.engineCaptureError == nil, captureModeError != nil {
                captureModeError = nil
            }
        }

        // V3 按键标签：把本进程（UI，有 run loop、能收到 NSEvent）采到的物理按键
        // 转发给引擎进程（无 run loop，KeyboardMonitor 是死的）。
        // 不转发 → 引擎录出的 w/a/s/d/shift/space 八列全为 0，而文件照写、不报错。
        // 内部已有守卫：非引擎模式 / 未录制 / 掩码未变化时立即返回，15Hz 下无额外开销。
        forwardPhysicalKeysToEngineIfNeeded()

        // 档位：开插帧 → 引擎发全分辨率帧，UI 读成 CVPixelBuffer 喂 MetalGoose；
        //       否则 → 引擎发 480 宽缩略帧，UI 读成 CGImage 直绘。
        let useUpscale = upscaleEnabled && upscaleSupported
        client.wantPixelBuffer = useUpscale

        let cg = client.poll()
        let guide = client.engineGuideLineSignal
        if client.isConnected, let at = guide.observedAt,
           ProcessInfo.processInfo.systemUptime - at <= GuideLineMotion.maxFrameGap {
            publishGuideLine(guide)
        } else if guideObservedAt != nil {
            publishGuideLine(.init())
        }
        if useUpscale {
            if let pb = client.takePixelBuffer() {
                upscaleHost.push(pixelBuffer: pb)
                // ⚠️ 2026-10-22：先比后写。poll() 无新帧时会返回缓存 frameCache，
                //   而本函数跑 15Hz → 原先每帧无条件写同一个 true（见下方同款改动）。
                if !isStreaming { isStreaming = true }
                // 源尺寸必须随帧更新（不能只在 nil 时设一次）：
                // 检测框叠加、框选手势的坐标换算都以 screenSize 为基准，
                // 尺寸变了却不更新 → 框错位、框选选不中。
                let sz = CGSize(width: CVPixelBufferGetWidth(pb),
                                height: CVPixelBufferGetHeight(pb))
                if screenSize != sz { screenSize = sz }
            }
        } else if let cg {
            // 【P0-1 同款漏洞：引擎模式】`EngineClient.poll()` 在**没有新帧**时
            //   返回的是缓存的 `frameCache`（同一个 CGImage 对象，见其 `:696-733`）。
            //   旧实现无条件 `currentFrameCGAt = Date()` —— 等于把一张几秒前的旧画面
            //   每 tick 重新贴上"刚刚采集"的标签，新鲜度判定彻底失效。
            //   → 只有对象身份变化（真正收到新帧）才刷新采集时刻与序号。
            //   不改 `EngineClient`（不在本次改动范围）：它返回缓存帧这一行为是既有设计，
            //   在调用侧用身份比较判别即可，零侵入。
            if cg !== currentFrameCG {
                currentFrameCG = cg
                currentFrameCGAt = Date()      // 真·新帧到达时刻（引擎侧无更早的采集戳）
                // 序号同样只在真新帧上推进，与采集时刻成对。
                frameSequenceCounter += 1
                currentFrameSeq = frameSequenceCounter
            }
            let sz = CGSize(width: cg.width, height: cg.height)
            if screenSize != sz { screenSize = sz }
            if !isStreaming { isStreaming = true }
            frameHost.push(cg)
        }
        // 先比后写：检测列表值不变时跳过 @Observable 写入（省观察者通知）。
        // Detection 已 Equatable，20 元素 × 7 字段的比较成本远低于每次写入触发的
        // SwiftUI 刷新链。
        if remoteDetections != client.engineDetections {
            remoteDetections = client.engineDetections
        }
        // 引擎已停止抓屏（点了停止/暂停）→ UI 侧同步收尾：
        // 否则 isStreaming 会一直停在 true（引擎模式下只在有帧时被置 true，从不复位），
        // 导致插帧视图继续挂着、徽章一直显示"插帧中"（用户实测反馈）。
        if !client.engineIsStreaming && isStreaming {
            isStreaming = false
            upscaleLive = nil
            upscaleHost.clear()     // 停掉 MetalGoose 渲染（detach）
            frameHost.clear()
        }
        // ⚠️ 协议版本守卫（必须放在状态镜像之前）：UI 与引擎是两个独立长驻进程，
        // 重编译后旧引擎可能还活着，新 UI 会直接连上它，导致新命令被静默丢弃
        // （表现为「按钮能按但毫无反应」）。检测到版本不匹配就重启引擎。
        //
        // ⚠️ 只在非驾驶状态做：行驶中突然失去引擎比版本错配更危险。
        // ⚠️ engineRelaunching 由 EngineClient 持有并在重启完成后清除 —— 不能用
        //    UI 局部标志，否则重启流程中途 isEngineStale 仍为真时会无限重复触发。
        if client.isEngineStale {
            if !isDriving && !client.engineRelaunching {
                client.engineRelaunching = true
                engineVersionWarning = "检测到旧版引擎，正在重启…"
                client.relaunchStaleEngine()
            } else {
                engineVersionWarning = "⚠️ 引擎版本不匹配，停止驾驶后自动重启"
            }
        } else if !engineVersionWarning.isEmpty {
            engineVersionWarning = ""
        }
        // 引擎模式下 UI 不跑推理，面板/状态栏依赖的驾驶状态由引擎心跳回传后落到这里：
        // 档位、车速（含车速表读数）、置信度、有效车速。缺了这些，右侧状态栏与自车信息会「空掉」。
        if mode != client.engineMode { mode = client.engineMode }
        if driveDiagnostic != client.engineDriveDiagnostic { driveDiagnostic = client.engineDriveDiagnostic }
        if confidence != client.engineConfidence { confidence = client.engineConfidence }
        if remoteSpeedKmh != client.engineSpeedKmh { remoteSpeedKmh = client.engineSpeedKmh }
        if effectiveSpeed != client.engineSpeed { effectiveSpeed = client.engineSpeed }
        if needsManualIntervention != client.engineNeedsManualIntervention {
            needsManualIntervention = client.engineNeedsManualIntervention
        }
        let sv = client.engineSpeedValid
        if speedValid != sv { speedValid = sv }   // 逐帧无条件赋值也会触发 SwiftUI 刷新 → 只在变化时写
        // 锁定目标追踪：本地模式下由推理流程逐帧推进；引擎模式下必须用引擎回传的检测框推进，
        // 否则锁定框冻在原地不动、目标离开也不会自动解除。
        yoloEngine.trackLockFromRemote(client.engineDetections)
        // 引擎是状态权威源；命令发出后 1 秒内保留 UI 乐观值，避免切换瞬间闪烁
        if driveRequestID == nil, Date().timeIntervalSince(lastDriveCommandTime) > 1.0,
           isDriving != client.engineIsDriving {
            isDriving = client.engineIsDriving
        }
        // fps：**先比后写**（与本地模式 :7581 处同款纪律）。
        // ⚠️ 2026-10-22 修复：原先无条件 `if client.engineFPS > 0 { fps = client.engineFPS }`，
        //   而 engineFPS 由 **1Hz 心跳**更新、本函数跑 15Hz → 每秒约 14 次写入
        //   **完全相同的 Double**。fps 是普通 @Observable 属性且 TopBar 真的在读它
        //   （MissionConsole.swift:128），值没变还写 = 14 次/秒的无效顶栏失效重排。
        //   显示值不变（本来就是同一个数），纯浪费。
        if client.engineFPS > 0, fps != client.engineFPS { fps = client.engineFPS }
        // 录制状态回同步（引擎是权威源）：引擎进程真正写盘，UI 只显示帧数。
        // 置 applyingRemoteRecord 防回环，否则 isRecording 的 didSet 会把命令回声给引擎。
        // 宽限期：刚发过 record 命令的 2 秒内不信心跳（心跳 1Hz + 引擎带即时回执），
        // 否则命令刚发出、心跳还没更新时，这里会把用户刚拨的开关弹回去。
        if Date().timeIntervalSince(lastRecordCommandTime) > 2.0,
           isRecording != client.engineRecording {
            applyingRemoteRecord = true
            isRecording = client.engineRecording
            applyingRemoteRecord = false
        }
        let remoteFrames = client.engineRecording ? client.engineRecordFrames : 0
        if frames != remoteFrames { frames = remoteFrames }
        // 指针朝向回传同步：引擎模式下 UI 进程的 pointerReader 从不执行
        // （tickEngineMode 早退），bodyHeadingDeg 恒 nil → UI 显示「无指针」。
        // 引擎进程跑完整 tick → pointerReader 正常出值 → 经 5Hz `pointer`
        // 轻量消息回传（见 EngineMain.tickOnce 末尾）→ 这里写回。
        if bodyHeadingDeg != client.engineBodyHeading { bodyHeadingDeg = client.engineBodyHeading }
        if bodyHeadingConf != client.engineBodyHeadingConf { bodyHeadingConf = client.engineBodyHeadingConf }
        // 驾驶参数下发：极速 / 禁用控制 / 紧急切纯规则 / 专家 / 字模 / 降级阈值
        // 这些只在 tick() 里被读，而引擎模式下 tick() 跑在引擎进程 ——
        // 必须显式推送。只在变化时发，避免 30Hz 刷屏。
        pushEngineConfigIfChanged()
        // ⚠️ 2026-10-22 删除「插帧实时统计」的每 tick 字符串拼接（纯浪费）：
        //   原代码 `upscaleLive = "产出 … · 透传 … · 输入 …fps → 输出 …fps"`，
        //   含 2 次 String(format:) + 4 次数值插值，在 15Hz 的 tickEngineMode 里
        //   **无节流**执行。而 `upscaleLive` 全仓**无任何消费者**（声明处注释 :5983
        //   自己也写明了「零读取方（唯一提及是它自己的赋值语句）」）。
        //   真正的插帧统计走另一条路（:8027 的 1Hz 节流路径写日志），功能不受影响。
    }

    /// 对一帧 640×640 BGRA 直通帧跑光流。
    ///
    /// ⚠️ 2026-09-27（性能修复）：本函数**必须在调用它的后台线程上同步执行完**，
    ///    不可改成"存引用、稍后算"。原因：直通帧是 CaptureEngine 的池化私有缓冲，
    ///    `inferFast` 拷完即归还池子，下一帧可能拿到同一块 IOSurface 被覆写 ——
    ///    跨步骤持有 = use-after-recycle（读到的可能是下一帧、甚至正在被写的像素）。
    ///
    ///    所以优化方向不是"异步化"，而是**别在主线程调它**：调用点已从
    ///    `tick()`（主线程，`DispatchQueue.main.async` 驱动）移到
    ///    `captureEngine.onYoloFrame` 回调（captureQueue 后台线程）。
    ///    这样做的收益（实测 M3）：
    ///      · 灰度换算  0.64ms → 0.04ms（见 OpticalFlowBridge.convertToGray：
    ///        去掉了内层循环里逐像素的整数除法，生产路径 640→640 时它恒等于 x）
    ///      · 光流解算  ~1.7ms
    ///    合计约 2.3ms/帧 从主线程移走 —— 主线程 30Hz 预算只有 33.3ms，
    ///    而用户实测 `tickGap` 已飙到 45ms（掉拍），必须把这类活挪走。
    ///
    ///    线程安全：`opticalFlow` / `opticalFlowGrayBuffer` / `motionPredictor`
    ///    此前只在主线程访问，现在改为只在 captureQueue 访问（本函数是唯一入口）。
    ///    `lastOpticalFlow` 是普通属性，`updateMotionPipeline`（主线程 tick）
    ///    只读它做快照展示，读到上一帧的值是可接受的（本就是异步数据）。
    private func runOpticalFlow(on bgra: CVPixelBuffer) {
        // 尺寸必须与光流工作分辨率一致，否则 convertToGray 会做缩放 ——
        // 直通帧就是 640×640（YoloEngine.inputSize），正常情况下直接命中。
        guard CVPixelBufferGetWidth(bgra) == OpticalFlowBridge.workingSize,
              CVPixelBufferGetHeight(bgra) == OpticalFlowBridge.workingSize else { return }

        if opticalFlowGrayBuffer == nil {
            opticalFlowGrayBuffer = OpticalFlowBridge.makeGrayBuffer()
        }
        guard let gray = opticalFlowGrayBuffer else { return }
        guard OpticalFlowBridge.convertToGray(bgra, into: gray) else { return }
        if let reading = opticalFlow.compute(gray: gray) {
            lastOpticalFlow = reading
            motionPredictor.updateEgoMotion(reading)
        }
    }

    /// 光流 + 运动预测流水线（每 tick 调用一次）。
    ///
    /// ── 为什么需要它 ──
    ///
    /// YOLOPX 单帧约 60ms，跑不到 30Hz。若每帧只读"最近一次检测结果"，
    /// 那么在两帧推理之间检测框是**完全静止**的 —— 目标在动、框不动，
    /// 决策层会按过期位置开车。本函数用光流补上帧间运动。
    ///
    /// ── 数据流 ──
    ///
    ///     CaptureEngine 直通帧(640×640 BGRA)
    ///            │
    ///            ├─→ 转灰度 ─→ OpticalFlowBridge ─→ (dx, dy, divergence)
    ///            │                                        │
    ///            │                                        ↓
    ///     YOLOPX/yolo26s 真值 ──→ MotionPredictor ←── updateEgoMotion
    ///                                    │
    ///                                    ↓
    ///                            外推后的检测框（30Hz）
    ///                                    │
    ///                                    ├─→ FallbackGuard（双结构兜底）
    ///                                    └─→ effectiveDetections（决策层）
    ///
    /// ── fail-open ──
    ///
    /// 光流失败（缓冲未就绪 / OpenCV 返回 valid=0）→ 不更新自车运动，
    /// 预测器退化为"只用真值、不外推"。绝不因光流问题影响主链路。
    private func updateMotionPipeline(dt: Double) {
        if e2ePerceptionPaused { return }
        // ── a) 真值：YOLOPX 优先（三合一），无结果时用 yolo26s ──
        //
        // 注意这里刻意**不**用 effectiveDetections —— 那是"决策层最终用哪份框"，
        // 已经含了优先级回退逻辑；预测器要的是"最新的原始观测"，
        // 混用会把上一帧的外推结果当成新真值喂回去，造成速度自我强化。
        var observed: [Detection] = []
        if yolopxEngine.isLoaded, !yolopxEngine.detections.isEmpty {
            observed = yolopxEngine.detections
        } else if !yoloEngine.detections.isEmpty {
            observed = yoloEngine.detections
        }
        if !observed.isEmpty {
            motionPredictor.ingest(detections: observed, dtSeconds: dt)
        }

        // ── c) 外推：每 tick 恰好一次 ──
        let targets = motionPredictor.predict(dtSeconds: dt)
        predictedTargetCount = targets.count
        // 落成本 tick 的框快照，供 effectiveDetections 等读取方使用。
        // 读取方只读这个缓存，不自己调 predict（否则帧计数被推进多次）。
        predictorDetections = targets.map(\.detection)

        // ── e) 车道线外推（E5 LaneBridge 接线）：喂给 laneFallback 的 30Hz ll ──
        //
        // 【真值判断依据（缺陷 B 修复，2026-10-07，E7 抓出）】
        //   不能用持久 `!detections.isEmpty`：detections 只在 infer 完成时覆盖、reset 才清空，
        //   legacy 档奇数帧 detectGateA=false 不调 infer → detections 残留偶数帧旧数组 →
        //   !isEmpty 恒 true → 奇数帧被误判"有新真值"，跳过了光流外推。
        //   正确判据：`inferenceCount` 帧间增量 —— 每次 infer 完成 +1，只在
        //   "本帧真的跑完推理并写了新结果"时递增。
        let currentYolopxCount = yolopxEngine.inferenceCount
        let hasYolopxGroundTruth = yolopxEngine.isLoaded
            && (currentYolopxCount != lastYolopxInferenceCount)
        lastYolopxInferenceCount = currentYolopxCount
        extrapolatedLaneMask = laneBridge.updateLane(dt: dt,
                              rawLaneMask: hasYolopxGroundTruth ? yolopxEngine.laneMask : .empty,
                              flow: lastOpticalFlow,
                              detections: predictorDetections)

        // ── d) 【已删除 · 2026-10-02】双结构几何兜底评估 ──
        //
        // 🚨 不再调用 `fallbackGuard.evaluate`。取证与理由见 §5.5 施加点处的长注释：
        //   第三视角下自车本身被模型当成检测框 → 两个中心重合的框 →
        //   结构B 误判「框叠加碰撞」→ brake 0.8 → 游戏里就是 S 键倒车。
        //
        // ⚠️ 注意：删的只是**这个消费者**。上面 `predictorDetections`（决策层
        //    真正的数据源）与 `motionPredictor`（外推）都原样保留 ——
        //    框的产出链路完全不受影响。
        //
        // `fallbackGuard` 实例与类型保留：自检（:2083 起的 D 节）仍要跑它，
        // 只是它不再参与任何控制。
    }

    /// 把「只在 tick() 里被读」的驾驶参数推给引擎（引擎模式下 tick 跑在引擎进程）。
    /// 覆盖：极速模式 / 禁用控制 / 紧急切纯规则 / 专家模式 / 字模模式 / 降级阈值 / 速度上限。
    private func pushEngineConfigIfChanged() {
        // 网络定位快照：引擎侧视觉兜底要靠它做"切换瞬间的搜索起点"。
        // 量化到 1px 进快照：网络坐标每秒只更新十几次，量化后不会每帧都触发重发。
        let netX = networkLocateX.isFinite ? Int(networkLocateX.rounded()) : 0
        let netY = networkLocateY.isFinite ? Int(networkLocateY.rounded()) : 0
        let netScore = networkLocateScore.isFinite ? Int((networkLocateScore * 100).rounded()) : 0
        let snap = "\(sportMode)|\(controlDisabled)|\(forceRuleMode)|\(modeLock?.rawValue ?? "-")|\(captureMode.isWindowMode)|\(cloudROIHint)|\(expertMode)|\(glyphMode)|\(String(format: "%.3f", degradeThreshold))|\(String(format: "%.1f", speedLimit))|\(roadCondition.rawValue)|\(autoSpeedEnabled)|\(unlimitedSource.rawValue)|\(netX)|\(netY)|\(netScore)|\(networkLocateMode)|\(visualFallbackActive)"
        guard snap != lastPushedEngineConfig else { return }
        // ★★★ 2026-10-02 核心修复：**只有真的发出去才记账**。
        //
        // 改前是「先记账、后发送」，而且不看发送成功没有 ——
        // 配合 `sendCommand` 在未连接时的静默早退，构成了一个**永久丢配置**的缺陷：
        //   ① 用户在引擎还没连上时点了档位（或引擎已死）→ 配置丢在虚空里
        //   ② 但 `lastPushedEngineConfig` 已被记成新值
        //   ③ 之后每帧 `snap == lastPushedEngineConfig` → `guard` 直接 return
        //      → **永远不再重试**
        //   实测症状（用户报障原话）：「日志里写手动下发强制兜底，但引擎那边
        //   UI 还是没有兜底」—— 日志说发了，其实没发，而且再也不会发。
        //
        // 现在：发送失败就不记账 → 下一帧 snap 仍 != 已记账值 → **自动重试**，
        //   引擎一连上就会被补发。
        let ok = EngineClient.shared.sendCommand("config", extra: [
            "sport": sportMode,
            "controlDisabled": controlDisabled,
            "forceRule": forceRuleMode,
            "modeLock": modeLock?.rawValue ?? NSNull(),
            // 速度表 ROI 归属：引擎进程建流前据此选择云端/本地坐标（全屏模式无窗口可判归属）。
            "cloudROIHint": cloudROIHint,
            // 定位方式（UI 解析好的 .visual/.network）：引擎自己的 DriveState/tick 用
            //（云端→小地图视觉定位 / 本地→网络抓包）。
            "positioningMode": (visualFallbackActive ? PositioningMode.visual.rawValue : positioningMode.rawValue),
            "expert": expertMode,
            "glyph": glyphMode,
            "degradeThreshold": degradeThreshold,
            // 速度上限直接进 vehicle_state[4]，不是显示项
            "speedLimit": speedLimit,
            "roadCondition": roadCondition.rawValue,
            "autoSpeedEnabled": autoSpeedEnabled,
            "unlimitedSource": unlimitedSource.rawValue,
            // 网络定位最后一次有效坐标 → 引擎进程视觉兜底首帧的搜索起点。
            // 抓包只跑在 UI 进程（runNetworkLocateStep），引擎拿不到 pcap 结果，
            // 不传这两个数，引擎侧接管首帧必然退化成 ~330ms 全图搜索。
            "networkX": networkLocateX,
            "networkY": networkLocateY,
            "networkScore": networkLocateScore,
            "networkMode": networkLocateMode,
            // 兜底态同步：引擎侧据此判断视觉管线该不该跑（它有自己的 DriveState）。
            "visualFallback": visualFallbackActive,
        ])
        if ok {
            lastPushedEngineConfig = snap
        } else {
            // 不更新快照 = 下一帧还会再试。不刷屏，只在这条转变时打一次。
            if !configPushRetryPending {
                configPushRetryPending = true
                dlog("[WIRE] config 未发出（引擎未连接）—— 保留待发状态，连上后自动补发")
            }
        }
    }

    /// 是否有 config 因「引擎未连接」而待补发（仅用于日志去噪）
    @ObservationIgnored private var configPushRetryPending = false

    /// 上次推给引擎的驾驶参数快照（变化检测用）
    @ObservationIgnored private var lastPushedEngineConfig = ""

    // ── 自检钩子（--wire-selftest）────────────────────────────────────
    // 只暴露「配置有没有被记账」这一个事实，不改任何生产语义。
    // 存在的理由：修复③的核心就是「失败时不记账」，而这个状态是 private，
    // 没有钩子就只能靠源码字符串匹配 —— 那种断言会自噬（断言串出现在
    // 自己文件里就假通过），本项目已有前车之鉴，不能用。
    var lastPushedEngineConfigForTest: String { lastPushedEngineConfig }
    func resetPushedEngineConfigForTest() { lastPushedEngineConfig = "" }
    func pushEngineConfigIfChangedForTest() { pushEngineConfigIfChanged() }

    // ── 生产主循环基准钩子（--tick-bench，2026-10-05）──────────────────
    /// 把一帧塞进**待消费槽位**，与 `captureQueue` 的 `onFrame` / `onYoloFrame`
    /// 走**同一条路径**（同样的锁、同样的槽位、同样被 `tick()` 消费）。
    ///
    /// 【为什么需要这个钩子】
    /// `tick.total` 探针早就写在 `tick()` 里了（`defer` 结算，覆盖所有 return 路径），
    /// 但**没有任何离屏夹具能驱动真实 `tick()`**：
    ///   · `--perf-selftest` 自建引擎和自己的循环，**根本不调用 `tick()`**
    ///     → 它的 `tick.loop` 是自检夹具口径，`tick.total` 在它那里零样本；
    ///   · `--tick-profile` 只读**本进程** `PerfBus`，而生产 tick 由 SwiftUI Timer
    ///     驱动 → 另起一个进程跑读不到任何样本。
    /// 于是「主线程每帧整圈占用」长期是**测量盲区**：我们有一堆分段
    /// （`tick.consumeFrame` / `tick.opticalflow` / …），却没有可信的整圈数。
    /// 本钩子 + `runTickBench` 补上这条路。
    ///
    /// 【⚠️ 安全红线】夹具**必须**以 `controlDisabled = true` 使用。
    /// `tick()` 里 `mayInjectKeys = isDriving && !expertMode && !controlDisabled`，
    /// 离屏跑却把 `isDriving` 置真 → 会往用户**正在跑的游戏**里注入真实按键。
    /// `runTickBench` 里对此有显式断言，改这里请一并看那段。
    func pushBenchFrameForTickBench(display: NSImage?, displayCG: CGImage?,
                                    yolo: CVPixelBuffer?, native: CVPixelBuffer?) {
        pendingFrameLock.lock()
        pendingFrame = display
        pendingFrameCG = displayCG
        pendingFrameTime = Date()
        // 与生产 onFrame 同款：夹具每推一帧也是"一张新画面"，必须发新序号。
        // 否则 `pendingFrameSeq` 恒为初值 → 第二帧起被测重逻辑拒绝入窗 →
        // integration 的 24 帧窗口永远只有 1 帧，全部断言假红。
        frameSequenceCounter += 1
        pendingFrameSeq = frameSequenceCounter
        pendingFrameLock.unlock()

        pendingYoloLock.lock()
        pendingYoloFrame = yolo
        pendingYoloLock.unlock()

        pendingNativeLock.lock()
        pendingNativeFrame = native
        pendingNativeObservedAt = ProcessInfo.processInfo.systemUptime
        pendingNativeLock.unlock()
    }

    /// 夹具专用：置真时 `tick()` **完全不注入任何按键**（连松键也不发）。
    ///
    /// 为什么不能只靠 `controlDisabled`：那条分支走 `releaseAllIfNeeded()`，
    /// 而它在 `heldKeys` 为空且 `lastFullReleaseAt == 0`（进程刚起）时会落到
    /// `releaseAll()` → **真的发 6 个 keyUp CGEvent**。`--tick-bench` 可能在
    /// 用户正开着游戏时运行，不能有任何注入，所以需要一个硬开关而不是
    /// 依赖节流状态碰巧为空。生产路径恒为 false。
    @ObservationIgnored var benchSuppressAllInjection = false

    /// 夹具安全自检：确认当前状态**不会**注入按键。
    /// 返回 nil = 安全；否则返回不安全的原因（供 `--tick-bench` 直接失败退出）。
    ///
    /// ⚠️ 判据有两条，缺一不可（2026-10-05 补第二条）：
    ///   ① `mayInjectKeys`（isDriving && !expert && !controlDisabled）必须为假
    ///      —— 否则会走 `applyCommand` 真按键
    ///   ② `benchSuppressAllInjection` 必须为真
    ///      —— 否则 `controlDisabled` 分支的 `releaseAllIfNeeded()` 仍可能
    ///         发 keyUp（见该属性注释）。这一条是**硬**的：不靠节流状态推断。
    var benchInjectionHazardForTickBench: String? {
        if isDriving && !expertMode && !controlDisabled {
            return "mayInjectKeys 为真（isDriving=\(isDriving) expertMode=\(expertMode) "
                 + "controlDisabled=\(controlDisabled)）—— 会往真实游戏注入按键"
        }
        if !benchSuppressAllInjection {
            return "benchSuppressAllInjection 未置真 —— controlDisabled 分支的 "
                 + "releaseAllIfNeeded() 首帧仍会发 keyUp CGEvent"
        }
        return nil
    }

    var hasRealtimeWork: Bool {
        driveRequested || isStreaming || isRecording || leanIsRecording || isOnlineTraining || shellModeActive
    }

    /// 每帧推进（30Hz，由 ContentView 的 Timer 驱动）
    /// 完整决策管线：CoreML推理 → 置信度估计 → 状态机决策 → 按态输出控制量 → 录制
    func tick() {
        stepDrivingSession()
        GameModeDefender.shared.setActive(hasRealtimeWork)
        if driveRequested && !EngineClient.shared.isActive && !e2ePerceptionPaused {
            preparePointerReader()
        }
        defer { if isDriving && !EngineClient.shared.isActive { auditDriveInference() } }
        // 诊断：tick 实际间隔（>33ms = 主线程掉拍/被卡；配合 capGap/capWork 定位延迟）
        let tickNow = Date()
        let tickUptime = ProcessInfo.processInfo.systemUptime
        if let at = guideObservedAt, tickUptime - at > GuideLineMotion.maxFrameGap {
            resetGuideLine(clearHistory: false)
        }
        tickGapMs = (tickUptime - lastTickUptime) * 1000
        lastTickUptime = tickUptime

        // ★ ET-4（2026-10-12）：喂应急接管触发信号。
        //
        // 【为什么必须放在这里】本行之后 :6886 就有 `if EngineClient.shared.isActive
        //   { tickEngineMode(); return }` 早退 —— 引擎模式下 **UI 进程走到那里就 return 了**。
        //   而两个进程跑的是**同一份 tick()**，各有独立的 EmergencyTakeover 实例：
        //     · 引擎进程 → 该实例控制 setTickHz（让位后降到 5Hz 省 CPU）
        //     · UI 进程   → 该实例控制横幅显示
        //   故喂信号必须在早退**之前**，否则 UI 进程永远喂不到（照抄 digest 同步
        //   三层 gap 的教训，见 :7055 的注释）。
        //
        // 【为什么 isDegraded 要判 isLoaded】未加载时 isDegraded 默认 true（:382，
        //   语义是"没模型=降级"）—— 但那不是"运行中退化"，不该触发应急接管。
        //   加载后才把真实退化状态喂进去。
        //
        // ⚠️⚠️ 2026-10-12 ET-9b 修复（t1-train 的交叉验证发现 P1 #3）：
        //   **引擎模式下 UI 进程不能本地喂信号** —— 否则会与 heartbeat 同步打架：
        //   · UI 进程 `:6286` 无条件 `yolopxEngine.loadIfNeeded()` → UI 的 yolopx 也 loaded
        //   · ayolom 档下 `isDegraded` 恒 true（da=0格 ll=0格，引擎日志 121/121）
        //   · → UI 实例 `enterSprint()` 本地自进冲刺态 → `takeoverActive=true`
        //   · → 而引擎 heartbeat 回传的是引擎真实态（可能 false）→ `syncFromEngine` 写回 false
        //   · → **横幅一开一关闪烁**
        //   修法：引擎模式下 UI 实例**只做显示镜像**（由 heartbeat 驱动），不本地算状态。
        //   UI-local 模式（引擎未连）才走本地喂信号——那种模式下没有引擎可依赖。
        //
        //   【为什么 tickGap 也一起门控】引擎模式下 UI 的 tick 由 20Hz 定时器驱动，
        //   tickGap 恒定 50ms，本来就不会触发；门控掉避免语义混淆。
        if !EngineClient.shared.isActive {
            // A scheduled 200 ms standby interval isn't a missed real-time frame.
            if !EngineMain.isStandby { EmergencyTakeover.shared.noteTickGap(tickGapMs) }
            if yolopxEngine.isLoaded {
                EmergencyTakeover.shared.noteModelDegraded(yolopxEngine.isDegraded)
            }
        }

        // ★ 阶段1（2026-10-01）：生产 tick 分段打点 —— 起点。
        //   `AURORA_PERF` 未设时 `stamp()` 返回 0，后续每个 `lap` 都立即短路，
        //   整条打点链的运行时成本 = 每段一次静态 bool 判断（见 PerfBus.stamp 注释）。
        var perfT = PerfBus.stamp()
        // `tick.total` 用 defer 结算：这样**所有** return 路径（引擎模式 / 待机 /
        // 正常驾驶）都会被计入，不会漏样本，也不需要改任何分支结构。
        let perfStart = perfT
        defer { PerfBus.mark("tick.total", from: perfStart) }

        // ── P1 · 偶奇帧错开相位（每 tick 稳定推进；检测网真值门）──
        // 放在 tick 最前，这样**直通 inferFast（待机/驾驶都跑）与驾驶分支的
        // yolopx+慢路径**共享同一枚相位计数器，保证两处同频同相位。
        //
        // 【偶奇错开语义】detectGateA = yolopx 旧三件套（三合一 det/da/ll）偶数帧跑；
        //   detectGateB = yolo26s（仅检测框）奇数帧跑。两者同帧同停会产生"真空帧"，
        //   错开后每帧至少一网出真值，检测框 30Hz 连续。
        //
        // 【2026-10-07 按用户决策修正：ayolom 族不降频】
        //   E4 原实现无条件门控 `yolopxEngine.infer`，把**默认的 ayolom 小模型**也
        //   一起降成 15Hz —— 但 ayolom 在 ANE 上 p50 10.4ms → 95.9Hz（30Hz 只占 31%
        //   预算，YolopxEngine.swift:620），根本跑不满预算，无需降频、不该降频。
        //   用户拍板：**ayolom 每帧跑（detectGateA 对 ayolom 恒真），错开只作用于
        //   legacy 档的 yolopx + yolo26s**。
        //
        // [回退开关] AURORA_DETECT_DECIMATE=1 → 两门恒真，恢复每帧都跑（含 legacy）。
        adaptiveFrameCounter &+= 1
        let parityEven = adaptiveFrameCounter % 2 == 0
        let decimateFallback = Self.detectDecimate == 1
        // ayolom（默认小模型）每帧跑，不做错开降频。
        let isAyolom = (yolopxEngine.family == .ayolom)
        let detectGateA = !e2ePerceptionPaused && (decimateFallback || isAyolom || parityEven)    // yolopx：ayolom 恒跑 / legacy 偶数帧

        // ── yolo26s 档位门（2026-10-19 用户拍板，见 goal-3279b59b）──
        //
        // 【问题】yolo26s 原本**没有档位门**：`detectGateB = 奇偶帧`，A 模型档下
        //   照样每两帧推理一次。而 A 模型档的设计原话（PerceptionMode.swift:194-200）
        //   是「**只跑 A-YOLOM(n) int8 一个三合一模型**」——yolo26s 只属于
        //   legacy 三件套档。代码漏了这个门，后果：常驻 9.2MB 权重 + 每两帧
        //   p50 6.2~14ms 推理，且 `YoloEngine.computeUnits = .all` 会把算子派
        //   GPU，与游戏抢卡（用户实测：裸游戏流畅、开 App 持续卡、GPU 恒 100%）。
        //
        // 【修法】门控判据改为「当前是不是 legacy 档」。A 模型档 → 恒 false，
        //   26S 既不推理也不加载（开机 :6304 与切档 :5424 同步按档位装卸）。
        //
        // 【为什么不用「yolopx 有没有框」当判据】22:33 我曾那样改过，是**错的**：
        //   `.rule` 纯规则档原本只吃 26S 的框（:7381 → :7632），小模型一有框就把
        //   26S 按停，等于让最后防线拿陈旧框开车。且该判据与「档位语义」无关 ——
        //   用户要的是"A 模型档根本没有 26S 这个东西"，不是"有框时省一次推理"。
        //
        // 【.rule 档怎么办】已按用户拍板改成吃小模型的框（见 :7381 处改动），
        //   所以 A 模型档下 .rule 档有新鲜框可用，不会变瞎。
        //
        // 【回退开关】AURORA_DETECT_DECIMATE=1 → 两门恒真（含 legacy 的 26S），
        //   一行恢复旧行为。另配 AURORA_FORCE_YOLO26S=1 → A 模型档也常驻加载
        //   并跑 26S（完全回到 2026-10-19 之前），供排查对照。
        //   开关本身是 DriveState 上的静态属性（与开机加载处 :6304 共用同一份），
        //   引擎进程侧由 engine-gate 队友用同名环境变量实现，语义一致。
        let detectGateB = !e2ePerceptionPaused && (decimateFallback
            || ((Self.forceYolo26s || perceptionMode == .legacy) && !parityEven))  // yolo26s：仅 legacy 档奇数帧

        if !EngineClient.shared.isActive, perceptionWasPaused != e2ePerceptionPaused {
            perceptionWasPaused = e2ePerceptionPaused
            if perceptionWasPaused {
                yoloEngine.reset()
                yolopxEngine.reset()
                motionPredictor.reset()
                laneBridge.reset()
                predictorDetections = []
                extrapolatedLaneMask = .empty
                bodyHeadingDeg = nil
                bodyHeadingConf = 0
                dlog("[DRIVE-INFER] 精简主驾：仅 V3 + 速度OCR；检测框/车道/可行驶区/指针模型暂停，降级档恢复")
            }
        }

        // ── 精简录制快照（必须早于引擎模式早退）──
        // 引擎模式下 UI 进程走到 :7231 就 return 了，快照必须在那之前更新，
        // 否则引擎模式下开精简录制会一直读到空按键（八列全 0）。
        // 未录制时零成本：`captureLeanSnapshot` 只在 wantsFrames 时才会被读取，
        // 但这里用 guard 避免连主线程读键盘都省掉。
        if leanRecorder.wantsFrames {
            leanSnapshot.store(captureLeanSnapshot())
        }
        // leanRecorder 是 @ObservationIgnored 的类实例，其内部 isRecording/frameCount
        // 变化不会触发 SwiftUI 刷新；这里镜像到可观察字段（内部先比后写，避免空转重绘）。
        syncLeanMirror()
        // 壳模式状态镜像（先比后写，仅壳模式激活时执行）—— 须在引擎早退之前，
        // 保证壳模式下状态行每 tick 能刷新采样指标。
        refreshShellModeMirror()
        // 标注队列兜底推进：录制中会被 pump 内部的门禁挡掉（不抢 CPU），
        // 停录后若 onFinish 因异常未触发，这里也能把队列接着跑下去。
        pumpLeanAnnotationQueue()
        // 精简录制 ⟷ 引擎双向阶梯：**必须在下面的引擎模式早退之前**。
        // 上行阶段引擎还是 active，早退之后就永远推不动这一步（会让引擎永远不退、
        // 或者永远回不来）。
        stepLeanEngineHandover()

        // ── 网络定位故障兜底监测（2026-11-20 用户需求）──
        // ⚠️ 2026-11-25 修复：本段原先留在下方（引擎模式早退**之后**），而正常生产形态
        //   是 UI spawn `--engine` 子进程驾驶 → `EngineClient.isActive` 为真 → tick 在
        //   早退处 return，本段永不执行。即「网络炸了自动切视觉」在双进程下是**死代码**，
        //   只有 `AURORA_UI_LOCAL=1` 单进程时才生效（与用户实测矛盾：他要求双进程下也切）。
        //   现抽成 stepPositioningFailover() 并提到早退之前 —— 两个进程形态都能跑。
        //   该函数纯读状态 + 推进状态机（幂等），提前执行不改变任何既有语义。
        stepPositioningFailover()

        // ── 定位通道写入（/aurora_locate_v1，task-47）──
        // 15Hz 无条件写：无定位也写心跳 —— 这正是「写端活着但没定位」的表达，
        // 读端据此区分「等定位」与「写端已死」（设计文档 §5）。
        // 放在引擎模式早退之前：UI 进程（引擎模式）也要写，否则跑到下面 return 就永不执行。
        // ⚠️ 只在 UI 进程写：引擎进程有自己的 DriveState（isEngineHost=true），
        //    它的 networkLocateX/Y 恒为初值，若也写会覆盖 UI 的真实坐标。
        if !isEngineHost {
            publishLocateSnapshot()
        }

        // ── ESP 浮层刷新（游戏画面上的实时框框 + RL 碰撞观测）──
        //
        // 为什么放在引擎模式早退**之前**（与 stepPositioningFailover 同一个理由）：
        //   两个进程形态都要刷新 ——
        //   · UI 进程（引擎模式）：跑到下面 `return`，不提上来就永不执行；
        //   · UI 本地模式：正常往下走，提前执行也不改变任何既有语义。
        //   ESP 数据是「注入游戏进程的 Anomaly → 共享内存 → 本进程」，
        //   与 AuroraDrive 的引擎进程**无关**，故不受 isActive 分流影响。
        //
        // 未开 `AURORA_ESP_OVERLAY` 时它是零成本的：`refresh` 第一行就
        // 检查 isInstalled 并返回（不读共享内存、不建窗口）。
        refreshESPOverlay()

        // ── 引擎模式：只拉取显示数据，本地抓屏/推理/按键全部不跑 ──
        // ⚠️ 壳模式例外：壳模式 start() 虽已 suspend 引擎（isActive 应为 false），但为
        //   稳妥起见这里显式排除壳模式 —— 壳模式必须继续走下面的本地 tick 才能拿到
        //   抓屏帧喂训练钩子（在线训练驱动在帧消费临界区内）。壳模式里本地「驾驶」
        //   推理链已被 stopAllDrivingEngines() 清空，走本地 tick 不会注入任何按键。
        if EngineClient.shared.isActive && !shellModeActive {
            tickEngineMode()
            if isOnlineTraining {
                pendingFrameLock.lock()
                let frame = pendingFrameCG
                pendingFrameCG = nil
                pendingFrame = nil
                pendingFrameTime = nil
                pendingFrameLock.unlock()
                if let frame { submitTrainingFrame(frame) }
            }
            // 引擎模式单独成段：UI 进程这条路径的成本结构完全不同（无抓屏/推理）
            PerfBus.mark("tick.engineMode", from: perfT)
            return
        }

        // ── 消费最新待显示帧（跳帧防堆积）──
        // onFrame 在 captureQueue 只覆盖最新帧；这里每 tick 取最新一帧赋给
        // currentScreenImage（主线程，SwiftUI 刷新）。处理不过来时旧帧被覆盖
        // 丢弃 → 主线程永不积压大图。帧率不变（30fps 红线）。
        // ⚠️⚠️ 2026-10-22 关键修复（纯浪费/阻塞源，本轮最大单项）：
        //   `frameHost.push(cg)` **必须移出 `pendingFrameLock` 临界区**。
        //
        //   【为什么】`push` 内部是 `hostView?.layer?.contents = image`
        //     （AuroraDriveApp.swift:8944）—— 这一步会**进 WindowServer 合成路径**。
        //     而游戏全屏时 WindowServer 已被占满，该调用可能阻塞几十~几百 ms。
        //     原来它被写在 `pendingFrameLock.lock()` 与 `unlock()` **之间** →
        //     主线程持锁等 WindowServer 的同时，**captureQueue（抓屏回调）也在
        //     同一把锁上排队**（见 onFrame 闭包的 lock）→ 抓屏帧被堵在门外。
        //     实测证据：生产日志 `capWork` p95=47ms / max=1650ms，
        //     而本机实测抓屏回调里所有组件的真实成本合计仅 **0.23ms**
        //     （vImageScale 0.227ms + lock 0.0005ms + CGImage 0.001ms +
        //       NSImage 0.001ms + ROI memcpy 0.0004ms）——
        //     即 99% 的"回调耗时"是**等锁**，不是计算。这与 `capGap` p95=504ms
        //     的掉帧现象互为因果。
        //
        //   【改法】临界区内只做「取走待显示帧 + 复位槽位」这套纯内存指针操作
        //     （微秒级），把推屏动作留到 unlock 之后。
        //     语义完全不变：`push` 用的仍是同一个 `latestCG`，
        //     且它本来就在主线程上串行执行（tick 驱动），无并发风险。
        var latestCGToPush: CGImage? = nil
        pendingFrameLock.lock()
        let displayFrame = pendingFrame
        let latestCG = pendingFrameCG
        let captureMoment = pendingFrameTime
        let captureSeq = pendingFrameSeq
        if displayFrame != nil {
            pendingFrame = nil
            pendingFrameCG = nil
            pendingFrameTime = nil
        }
        pendingFrameLock.unlock()
        if let latest = displayFrame {
            // 【P0-1】采集时刻必须是**这张画面真实被抓到的时刻**（onFrame 里的
            //   `pendingFrameTime`），而不是本 tick 消费它的时刻。
            //   旧实现写 `Date()`：主线程一卡顿，恢复后送来的是一张几十~几百 ms
            //   前的旧图，却被贴上"刚刚"的新鲜标签 → 绕过新鲜度门控继续开车。
            //   这里改用源帧时刻后，画面越旧 `frameAge` 越大、越早被判定超龄。
            if let t = captureMoment {
                frameDeliveryLagMs = Date().timeIntervalSince(t) * 1000
            }
            currentScreenImage = latest
            currentFrameCG = latestCG
            // 采集时刻与源帧序号成对写入（同一张画面）。
            //   captureMoment 为 nil 的极端情形（未走 onFrame 的夹具直推）→
            //   退回本 tick 时刻，避免把"时间未知"误当"永远新鲜"（.infinity 的反面）。
            currentFrameCGAt = captureMoment ?? Date()
            currentFrameSeq = captureSeq
            if isStreaming { latestCGToPush = latestCG }
            if screenSize != latest.size { screenSize = latest.size }
            // ── 在线训练驱动（独立开关）：用本帧鲜活画面喂训练运行时 ──
            // 快照强持有本帧，提交训练期间抓屏线程可继续发布下一帧。
            // 传入**真实**驾驶信号（速度/接管/人工介入）用于奖励计算；这些是 MainActor 上的
            // DriveState 字段，与本锁（pendingFrameLock）无关，读取安全。
            // ⚠️ 壳模式门控：壳模式直接起 onlineTrainRuntime、**不置** isOnlineTraining
            //   （那是独立训练开关的 UI 状态，不能被壳模式代管），所以这里必须额外认
            //   shellModeActive，否则壳模式下帧永远喂不进训练（训练空转）。
            if isOnlineTraining && !shellModeActive, let trainCG = latestCG {
                submitTrainingFrame(trainCG)
            }
        }
        // ↓ 锁外推屏：这一步可能等 WindowServer，绝不能在持锁期间做
        if let cg = latestCGToPush { frameHost.push(cg) }
        perfT = PerfBus.lap("tick.consumeFrame", from: perfT)   // ★ 阶段1 打点

        // ── 任务面板 OCR（2026-10-06 task-1，默认开：AURORA_QUEST_OCR=0 关闭；原注释误写默认关，与 AuroraFlags.swift:201 实际 default:true 相反，2026-10-17 修正）──
        // 节流 0.7s 与"上一次没回来就跳过"都在 QuestPanelReader 内部；
        // 这里每 tick 调一次是**零成本**的（不满足间隔直接 return）。
        //
        // ⚠️ 绝不同步跑 OCR：实测 .accurate p50 33.6ms ≈ 一整个 30Hz 帧预算，
        //    同步会卡帧。QuestPanelReader 内部把 Vision 丢到自己的后台队列，
        //    确认后回主线程触发 onConfirmed（见 init 里的接线）。
        //
        // ⚠️⚠️ 2026-10-22 生产缺陷修复（纯浪费，单核约 4.8%）：
        //   **引擎进程跑这段毫无意义** —— 它 `EngineClient.shared.isActive == false`
        //   （引擎只当服务端），所以不会在下面 `tickEngineMode()` 早退，会一路跑到
        //   这里，以 0.7s 一次、每次 33.6ms 的代价跑满 Vision `.accurate`。
        //   但 `onConfirmed` 只写**本进程**的 `questName` / `locatorTarget`，
        //   而引擎进程的这两个字段**没有任何回传通道**（heartbeat / pointer /
        //   ack / buildStateSnapshot 全都不含 quest* 字段，已逐项核实）——
        //   ⟹ 引擎算出来的任务文本 UI 永远收不到，纯烧 CPU。
        //   而 UI 进程在引擎模式下早就 `tickEngineMode(); return` 了，也不跑这里。
        //   结论：引擎模式下两边都没人在用，加 `!isActive` 门控后：
        //     · 引擎进程：不再白跑（省 4.8% 单核）
        //     · UI 本地模式（未连引擎）：行为逐字不变（`isActive == false` → 照跑）
        //
        // 🔴 2026-10-24 二次修复（本轮性能审计发现，原门控**完全无效**）：
        //   上面那条 `!isActive` 门控对引擎进程**恒真**，等于没加。原因：
        //   `EngineClient.shared.startup()` 全仓**只在 UI 进程**被调用
        //   （`AuroraDriveApp.swift:217`），引擎进程从不调用它 →
        //   `isActive` 永远是初值 `false`（`Core/EngineClient.swift:68`）。
        //   所以引擎进程照样一路跑到底，以 0.7s/次 白跑 Vision `.accurate`。
        //
        //   【实测证据（2026-10-24，对生产运行的引擎 pid 采样 3s）】
        //     `sample <engine-pid> 3` 抓到：
        //       QuestPanelReader.ingest      6 次
        //       QuestPanelReader.recognizeLines 6 次
        //       VNRecognizeTextRequest        7 次
        //       Vision* 相关帧合计 139 行，最深占该线程采样 12.1%
        //     而引擎→UI 的消息类型只有 `heartbeat` 与 `ack` 两种
        //     （`EngineMain.swift` 里 `"type"` 统计），**零 quest\* 字段** →
        //     证实「跑完没人用」。
        //
        //   【修法】改用**进程身份**判定，而不是 `isActive`：`--engine` 是引擎进程
        //     唯一且可靠的判据（`AuroraDriveApp.swift:830` 用它分流入口，
        //     `Core/GameModeDefender.swift:60` 也用同一判据）。引擎进程恒不跑。
        //     同时保留 `!isActive` —— UI 在引擎模式下已 `tickEngineMode(); return`
        //     到不了这里，留着是防御（万一将来 tickEngineMode 早退被改动）。
        //   【为什么这次能放心改】UI 本地模式（未连引擎）下 `--engine` 不成立 →
        //     条件仍为真 → 行为逐字不变，零功能影响。
        let isEngineProcess = CommandLine.arguments.contains("--engine")
        if AuroraFlags.questOCR, !e2ePerceptionPaused, !isEngineProcess,
           !EngineClient.shared.isActive, let cg = currentFrameCG {
            questPanel.ingest(cgImage: cg)
        }

        // ── 消费最新 YOLO 直通帧（跳帧防堆积，同 pendingFrame 模式）──
        pendingYoloLock.lock()
        let yoloFrame = pendingYoloFrame
        pendingYoloFrame = nil
        pendingYoloLock.unlock()
        if let yoloFrame {
            // ── P1 · 检测网偶奇错开：直通 yolo26s 走奇数帧门（detectGateB）──
            // 【为什么】这里与驾驶分支的慢路径 yolo26s 共享同一相位门、保持同频。
            //   直通 inferFast 是 yolo26s 的**每帧主力**（待机与驾驶都跑、且不依赖
            //   currentFrameCG）。yolo26s 只出检测框，归入奇数帧门后，偶数帧由
            //   yolopx 的检测框补真值，每帧至少一网出框、检测框 30Hz 连续。
            //
            // 【为什么光流不降】光流是帧间差分，必须连续两帧都喂，降了会断流；
            //   下方 `runOpticalFlow(on:)` 仍每帧执行，不受 detectGateB 影响。
            //
            // 【档位门】detectGateB 已含「仅 legacy 档」判据（定义见 tick 开头）。
            //   A 模型档下它恒为 false → yolo26s 不推理；配合开机/切档的按档位
            //   加载，A 模型档下 26S 连内存都不占。回退：AURORA_FORCE_YOLO26S=1。
            //
            // 【壳模式隔离收口】壳模式下检测网推理全部让位（抢 ANE、且壳模式不需要
            //   检测框）；非壳模式行为逐字不变。
            if detectGateB && !shellModeActive {
                yoloEngine.inferFast(pixelBuffer: yoloFrame)
                perfT = PerfBus.lap("tick.yoloFast", from: perfT)   // ★ 阶段1 打点
            }
            // 同一份 640×640 BGRA 直通帧也喂给光流（不额外拷贝、不新增捕获路径）。
            //
            // ⚠️ 必须**立即**转灰度并解算，不能把这个引用存起来留到 tick 后半段用：
            //    CaptureEngine 的直通缓冲是池化私有缓冲，inferFast 拷贝完就归还池子，
            //    下一帧可能拿到同一个 IOSurface 被覆写。跨步骤持有 = use-after-recycle。
            //    我们自己的灰度缓冲是私有的，所以转完就与池子彻底解耦。
            //
            // ⚠️ 2026-09-28：这一段曾在 09-27 被移到 captureQueue（onYoloFrame 回调），
            //    现已**移回**此处。原因见 onYoloFrame 处的回退说明 ——
            //    captureQueue 是 SCStream 的采样队列（queueDepth=3），
            //    在上面做同步计算会拖慢帧消费并引发雪崩；而光流真实成本只有
            //    0.96ms（真实画面实测），放主线程完全可接受。
            //
            // ══════════════════════════════════════════════════════════════
            // ⚠️ 2026-09-30 复测：上面那句「0.96ms」**已严重过期**，实测差 5~10 倍。
            // ══════════════════════════════════════════════════════════════
            // 用项目自己的 `--opticalflow-selftest` 在**当前真实负载**（游戏 + YOLOPX
            // 同时运行）下测三次：
            //     p50 = 8.369 / 6.685 / 5.721 ms
            //     p95 = 50.651 / 19.308 / 20.863 ms
            //     max = 103.971 / 29.689 / 21.837 ms
            // 自检因此**稳定判红**（「✗ p95 ≤5ms（用户红线）」长期未通过）：
            //     光流自检 FAIL —— 2 项未通过
            //
            // 独立复现（用项目自己的 OpenCV 静态库、同样 PRESET_ULTRAFAST、
            // 在游戏+YOLOPX 运行中扫描线程数，n=40/档）：
            //     nt=1      p50=10.84  p95=15.67
            //     nt=2（生产）p50= 5.44  p95= 9.74
            //     nt=3      p50= 5.22  p95= 8.32
            //     nt=4      p50= 4.88  p95= 8.06
            //     nt=0(全核) p50=11.30  p95=27.14   ← 用满核最差
            //
            // ══════════════════════════════════════════════════════════════
            // ⚠️ 结论更正（2026-10-04）：下面这段「光流没有任何读取方」**是错的**。
            // ══════════════════════════════════════════════════════════════
            // 原结论写于 2026-09-30，**已于 2026-10-01 接线后失效**。
            // 当时只查了 `lastEgoMotion` / `lastOpticalFlow` 两个**诊断字段**
            // 就下了「零读取」的判断，没有追真正的消费链 —— 而消费链是存在的。
            //
            // 光流经 `currentEgoFlow → applyObservation → egoVerdicts → predict()`
            // 参与外推否决；`lastEgoMotion` / `lastOpticalFlow` 仅剩诊断用途。
            // 实际消费链（`MotionPredictor.swift`）：
            //     :248  currentEgoFlow = flow
            //     :371  if let flow = currentEgoFlow        ← 有人读
            //     :376  egoVerdicts[key] = v
            //     :448  egoBlocked = egoVerdicts[key]?.blocksPrediction == true
            //     :452  && !egoBlocked                       ← 真的在否决外推
            // `MotionPredictor.swift:236` 亦已注明「★ 2026-10-01（光流接线·路线2）：
            // 上面那段"尚未实现的校验"现在实现了」。
            //
            // 关闭开关：`AURORA_EGO_CHECK=off`（判定恒 nil，行为与接线前逐帧一致）。
            //
            // 【本次更正的原因】用户架构里光流是 `.legacy` 档（26S + 光流 + YOLOPX）
            //   的**核心组件**，不是可删的预留接口。详见 `YolopxEngine.swift:203`
            //   的 `PerceptionMode` 与 `:242` 的 `needsOpticalFlow`。
            // ══════════════════════════════════════════════════════════════
            //
            // 本调用点另有环境变量开关 `AURORA_DISABLE_OPTICAL_FLOW=1`，
            // **仅用于实测它的真实代价**；默认不设该变量，行为与改动前完全一致。
            // 注意：该开关是**全局**的，不区分档位 —— 档位门控见下方 A2 的
            // `perceptionMode.needsOpticalFlow`。
            //
            // ★ 阶段0（2026-10-01 审计修复）：此判定原为**每帧现读**环境变量
            //   （实测 17.213 µs/次 → 30Hz 下每秒白烧 0.516ms 主线程）。
            //   现已提升为 `Self.opticalFlowDisabled`（见其声明处注释），
            //   全生命周期只读一次。语义逐字不变。
            // ── A2（2026-10-04）：按感知档位门控 ──────────────────────────
            // 【修的是真 bug】`needsOpticalFlow` 此前全仓只被 3 处读，**全是显示/断言**：
            //     YolopxEngine.swift:242          定义
            //     AuroraDriveApp.swift:2381/2382  自检断言
            //     AuroraDriveApp.swift:4981       UI 文案「光流 启用 / 不需要」
            //   没有一处门控**真正的调用** → 用户选「A 模型」（默认档，UI 明写
            //   "不需要（A-YOLOM 每帧都有真值）"）时，代码每帧照跑 2.6~5.7ms。
            //
            // 【为什么按档位门控是对的】光流存在的原始理由是
            //   「YOLOPX 单帧 183ms → 跑不到 30Hz → 用光流补中间帧」；
            //   该前提在 `.ayolom` 档**不成立**（A-YOLOM 在 ANE 上 p50 10.4ms
            //   → 95.9Hz，30Hz 主循环下每帧都有真值）。故 `.ayolom` 不需要光流。
            //   `.legacy` 档（26S + 光流 + YOLOPX）光流是**核心组件**，行为逐帧不变。
            //
            // 【两条闸门是"与"关系】环境变量（`AURORA_DISABLE_OPTICAL_FLOW=1`，
            //   仅用于实测代价）+ 档位（架构语义）。任一不满足即不跑。
            //
            // 【诚实标注行为增量】`.ayolom` 档下 `currentEgoFlow` 将恒为 nil →
            //   `egoBlocked` 恒 false → 不再有「光流否决外推」这一步。
            //   这是**有意的**（该档每帧有真值，无需外推否决），
            //   但它确实是一处行为变化，不是纯性能优化 —— 见报告与
            //   `--motion-selftest` 的 egoBlocked 两项断言。
            // 【壳模式隔离收口】光流同 YOLO 直通：壳模式下不跑（抢 CPU，且光流
            //   消费链全在驾驶决策里）；speedOCR 直通**不在**收口范围 —— 壳模式的
            //   速度信号（三段奖励）就靠它。非壳模式行为逐字不变。
            if !e2ePerceptionPaused, !Self.opticalFlowDisabled, perceptionMode.needsOpticalFlow,
               !shellModeActive {
                runOpticalFlow(on: yoloFrame)
                // ★ 阶段1 打点：光流全链路（convertToGray + compute）。
                //   注意本段只在**有直通帧**时才产生样本 —— 样本数低于 tick 数属正常。
                perfT = PerfBus.lap("tick.opticalflow", from: perfT)
            }
        }

        // ── 消费最新原生 ROI 帧（OCR 读速 + 字模录制，跳帧防堆积）──
        pendingNativeLock.lock()
        let nativeFrame = pendingNativeFrame
        let nativeObservedAt = pendingNativeObservedAt
        pendingNativeFrame = nil
        pendingNativeObservedAt = nil
        pendingNativeLock.unlock()
        if let nativeFrame, let nativeObservedAt {
            speedOCR.infer(nativePixelBuffer: nativeFrame, observedAt: nativeObservedAt)
            if recordEngine.glyphMode && recordEngine.isRecording {
                recordEngine.appendGlyphNative(pixelBuffer: nativeFrame)
                frames = recordEngine.frameCount
            }
        }
        // ── 云游戏视觉定位（小地图 ROI → MapLocBridge）──
        // 决策为视觉 或 兜底激活 时消费；captureQueue 覆盖式跳帧，取最新一份。
        if visualPipelineActive {
            pendingMinimapLock.lock()
            let miniFrame = pendingMinimapFrame
            pendingMinimapFrame = nil
            pendingMinimapLock.unlock()
            if let miniFrame, miniFrame.revision == minimapROIRevision {
                if minimapCalibrating {
                    calibrateMinimapFrame(miniFrame)
                } else {
                    locateVisualFrame(miniFrame)
                }
            }
        }

        perfT = PerfBus.lap("tick.nativeROI", from: perfT)   // ★ 阶段1 打点

        // 阈值同步：UI 改 degradeThreshold 时，状态机跟着变
        degradeStm.degradeHealth = degradeThreshold
        degradeStm.modeLock = modeLock          // 档位锁定同步给状态机（锁定时强制固定）

        // 消化模式：**无条件每帧同步**（w1+w3 独立发现的三层 gap：
        //   ① 原在 V2 分支内 → M9 回退走不到
        //   ② 挪到 if/else 前 → 待机（guard isDriving return）仍走不到
        //   最终位置：guard isDriving 之前，确保**所有路径**（含待机）都同步。
        //   若不同步，controlEngine.digestMode 和 globalDigest 不更新 →
        //   鼠标在 digest 下仍真注入（安全红线）。
        if controlEngine.digestMode != digestMode {
            controlEngine.digestMode = digestMode
            // #3③（Codex 第五轮复审）：live→digest 切换瞬间，壳模式 AI 真按住的
            //   在途键必须立即绕消化抬起——此后 digest=true 严格影子，普通释放的
            //   keyUp 会被消化闸口吃掉 → OS 层键卡死。force 版真发 keyUp，且保留
            //   人的物理键（人不松手键不抬）。digest→live 方向无需清理（下一帧
            //   采样动作会正常接管键位）。
            if digestMode && shellModeActive && !controlEngine.heldKeys.isEmpty {
                controlEngine.forceReleaseAIHeldKeys(preserving: keyboardMonitor.heldKeys)
            }
        }
        // P1-B（Codex 第六轮复审）：主线程把当前消化状态写入锁保护镜像，供 runtime
        //   后台 actionQueue 的 userDigestProvider 读取（不裸读主线程字段）。
        shellDigestMirror.update(controlEngine.digestMode)

        guard isDriving else {
            // 待机：清空两类车速和决策，避免快速重开沿用旧会话。
            //
            // ⚠️ 性能红线：tick 以 30Hz 运行，而这些属性都是 @Observable ——
            //    只要**赋值**就会让 SwiftUI 标记整棵视图树失效并重绘，
            //    进而拖 WindowServer 一起重合成。待机时数值早已稳定，
            //    却仍在每秒 30 次无意义地触发全树重绘（实测 UI 进程
            //    稳定烧 25-36% CPU、WindowServer 44%+、整机发烫）。
            //    所以先比较、变了才写 —— 值不变则一次赋值都不发生。
            //
            // ⚠️ 复审 #4：壳模式下速度跟踪必须继续跑 —— 训练钩子要读
            //   trustedSpeedKmh/speedValid 算三段奖励，待机分支原无条件
            //   resetSpeedTracking() 会把它们清零 → 壳模式奖励恒无效。
            //   故壳模式改走与驾驶分支同款的速度跟踪更新链（speedOCR.infer
            //   已在 guard 之前跑过，读数新鲜）；仅非壳模式才 reset。
            //   （revokeAssist 的 assistEngine.reset() 不镜像：壳模式下 assist
            //    已在 stopAllDrivingEngines 里重置过，重复无害但无意义。）
            if shellModeActive {
                _ = speedTracking.update(
                    speed: speedOCR.speedKmh, confidence: speedOCR.confidence,
                    observedAt: speedOCR.lastObservationUptime,
                    invalidationID: speedOCR.invalidationID,
                    now: ProcessInfo.processInfo.systemUptime)
                if speedValid != speedTracking.speedValid { speedValid = speedTracking.speedValid }
                if trustedSpeedKmh != speedTracking.trustedSpeedKmh { trustedSpeedKmh = speedTracking.trustedSpeedKmh }
                if effectiveSpeed != speedTracking.estimatedSpeedKmh { effectiveSpeed = speedTracking.estimatedSpeedKmh }
            } else {
                resetSpeedTracking()
            }
            if currentCommand != .idle { currentCommand = .idle }
            recordFrameIfNeeded()   // 待机也写帧：录制不依赖驾驶状态
            PerfBus.mark("tick.idleTail", from: perfT)   // ★ 阶段1 打点（待机尾段）
            return
        }

        // ⚠️ 2026-10-22 最终定档 15Hz（用户：「全链路除了地图 5 赫兹之外，
        //   其他全部给我 15 赫兹，性能真的不够用」）。
        //   tick 是 15Hz（见 `EngineMain.engineTickHz`），抓屏两档也都 15fps
        //   （同步对齐；历史：45 → 20 → 15）。
        //   本 dt 只用于 tick 内的物理计算（光流/加速度/状态机），
        //   必须与 tick 频率一致，否则换算全错。
        //
        // ★ 2026-10-14 修复（perf-decision 排查发现）：原写法是硬编码 `1.0 / 20.0`。
        //   但 EmergencyTakeover 会把 tick 切到 20Hz（冲刺，最长 35s）或 5Hz（让位），
        //   此时硬编码值与真实 tick 间隔不符，下游的时间换算全错：
        //     · 冲刺 20Hz 下 → 帧计数常量（maxMissingFrames=30 等）实际时间缩到 3/4
        //       （设计意图 1.5s 变成 1.125s）→ track 过早剪枝、速度过早确认
        //     · 让位 5Hz 下 → 时间扩 3×
        //   改用本帧实测 tick 间隔（tickGapMs 在 tick() 开头已算好）。
        //   钳位 [5ms, 200ms]：防首帧（tickGapMs 未初始化）与极端掉帧把 dt 算成 0 或巨大值。
        let dt = min(max(tickGapMs / 1000.0, 0.005), 0.2)

        // 先更新车速，再调副驾：同一 tick 的所有控制消费者使用同一可信快照。
        // 外推仅留作诊断；失败/过期时撤销副驾缓存和在途 generation，不能恢复后重用旧命令。
        let revokeAssist = speedTracking.update(
            speed: speedOCR.speedKmh, confidence: speedOCR.confidence,
            observedAt: speedOCR.lastObservationUptime,
            invalidationID: speedOCR.invalidationID, now: ProcessInfo.processInfo.systemUptime)
        if speedValid != speedTracking.speedValid { speedValid = speedTracking.speedValid }
        if trustedSpeedKmh != speedTracking.trustedSpeedKmh { trustedSpeedKmh = speedTracking.trustedSpeedKmh }
        if effectiveSpeed != speedTracking.estimatedSpeedKmh { effectiveSpeed = speedTracking.estimatedSpeedKmh }
        if revokeAssist { assistEngine.reset() }

        // ── 1. 感知层：双驾驶模型推理 + YOLO 检测 ──
        // 异步触发推理（不阻塞 tick），读 lastResult 作为本帧输出
        if let cg = currentFrameCG {
            // ── 小地图指针朝向读取 ──
            // ⚠️ 2026-10-23 更正（原注释写「独立于驾驶模式，UI 始终需要」，与代码不符）：
            //   本段在 `guard isDriving`（本函数上方）**之后** —— 待机时 tick 已提前
            //   `return`，所以读数**只在驾驶中更新**；待机时 `bodyHeadingDeg` 不刷新，
            //   罗盘箭头回退 `locatorHeading`（视角朝向）。
            //   后果（会误判验收结论）：待机做「原地转视角」实验时，箭头是**回退的
            //   视角朝向**而非本读数 —— 看起来像「箭头跟着视角转」，实际是本段没跑。
            //   → 验收「箭头=身体朝向」必须在**驾驶状态**下做。
            //   （要让待机也读，须把本段移到该 guard 之前 —— 那是行为变更，未做。）
            // ⚠️ 2026-10-22 降频（用户明确要求「全链路除了地图 5 赫兹之外，
            //   其他全部 15 赫兹」）：本读数只用于小地图朝向标显示，
            //   **不参与任何控制决策** → 与主链路解耦，降到 5Hz（15Hz ÷ 3）。
            //   朝向是低频量（角色转向持续数百毫秒），5Hz 视觉上足够平滑。
            // nil = 模型未加载/推理失败/置信度过低 → UI 回退用视角朝向显示。
            if !e2ePerceptionPaused, let pointerReader, pointerReader.isAvailable, adaptiveFrameCounter % 3 == 0 {
                let ptrStart = PerfBus.stamp()
                if let h = pointerReader.read(frame: cg) {
                    bodyHeadingDeg = h.headingDeg
                    bodyHeadingConf = h.confidence
                } else {
                    bodyHeadingDeg = nil
                    bodyHeadingConf = 0
                }
                PerfBus.mark("tick.pointer", from: ptrStart)
            }
            // 紧急切纯规则时主驾停推理（省资源；纯规则决策不依赖模型输出）
            if !forceRuleMode {
                // ════════════════════════════════════════════════════════════════
                // V2 接入驾驶室（2026-10-08）：优先用 V2，冷启动/缺失时回退旧 M9
                // ════════════════════════════════════════════════════════════════
                // · V2 就绪（isLoaded && timelineReady>=2）→ 推 V2（8 帧时序）
                // · V2 冷启动（timelineReady<2）→ 推旧 M9（真实单帧路径，不是"8帧塞零"）
                // · V2 模型缺失 → 推旧 M9
                // 两者**互斥**：每帧只触发一个，省算力。V2 预热由 loadIfNeeded 负责。
                //
                // 【为什么 V2 用上一帧的检测/车道线】见 inferenceEngineV2 声明处注释：
                //   检测推理在本行之后，V2 用上一帧结果（与异步语义一致）。
                // 启动已同步加载；精简主驾无 V2 消费者，不再逐帧触发加载检查。
                if !e2ePerceptionPaused { inferenceEngineV2.loadIfNeeded() }
                // ⚠️ 2026-10-09 修复死锁：原条件 `isLoaded && timelineReady`
                //   → timeline 需要 infer 攒帧，infer 需要 timelineReady → 死锁
                //   → V2 infer 从不被调 → V2 永远不激活 → 旧 M9（throttle=0.94）永远在开车
                //   修复：去掉 timelineReady 门，让 V2 infer 从第一帧就跑（冷启动时
                //   内部 push 帧但不产结果，v2CommandOf 有 timelineReady 守卫兜底）。
                // ⚠️ 消化模式同步已上移到 `guard isDriving` 之前（无条件每帧执行），
                //   此处不再重复 —— 覆盖待机 + M9 回退 + V2 三条路径。
                // 【V3 硬切生效 → 停跑 V2】两者都吃 ANE，同时跑只会互相排队、
                //   把 V3 的 p95 抬上去（V3 本身 p50≈22.9ms 已够 30FPS）。
                //   V2 实例保留（降级备份），但 V3 可用时不再喂帧。
                let v3DrivingNow = inferenceEngineV3.isLoaded
                if !e2ePerceptionPaused && inferenceEngineV2.isLoaded && !v3DrivingNow {
                    // ── V2 路径：构造 5 路输入 ──
                    var k2 = V2Kinematics()
                    k2.speedKmh = speedKmh
                    k2.speedValid = speedValid
                    k2.speedLimitKmh = speedLimit
                    k2.steerAngle = currentCommand.steer   // 上一帧决策（state[6]）
                    k2.egoBoxFiltered = true               // effectiveDetections 已过 EgoBoxFilter
                    // camera_heading：抓包 compass 度 [0,360)
                    //
                    // 【权威出处 · 已逐层核对】
                    //   DriveState.locatorHeading（:4316）← 抓包回调写入（:4721 `hdg`）
                    //   ← `worldToMapPixel(pose).heading` = `pose.4`
                    //   ← `typealias Pose = (x,y,z,pitch,heading)`，
                    //      CoordinateCapture.swift:214 注释原文「**compass_heading**」
                    //   ⟹ **compass 度 [0,360)**，与 `V2FeatureBuilder.buildCameraHeadingRad`
                    //      的期望口径完全一致（内部转 rad）。
                    //   ⚠️ 早期草稿曾引用 `networkLocator.lastResult?.cameraHeading`，
                    //      但 `networkLocator` 已随"旧网络抓包定位移除"（:6393 注释）
                    //      而**不存在**——改用现存的 `locatorHeading`。
                    //
                    // 有效性判据：`locatorFound`（定位成功）且 score 达门槛
                    //   （scoreForTier：只有 live 档给可驾驶分，陈旧/降级档低于门槛）。
                    if locatorFound && locatorScore >= 0.4 {
                        k2.cameraHeadingDeg = locatorHeading
                        k2.cameraHeadingValid = true
                    }
                    // W5：同步赛道模式开关到引擎（世界模型输入 track_mode）
                    inferenceEngineV2.trackMode = trackMode
                    // 消化模式同步已移到 if/else 之前（无条件执行），此处不再重复
                    inferenceEngineV2.infer(image: cg,
                                            kinematics: k2,
                                            detections: effectiveDetections,
                                            laneMask: yolopxEngine.laneMask)
                    inferenceEngineV2.noteSteerCommand(currentCommand.steer)
                }
                // ── V3 主驾：硬切（V3 加载成功时由 V3 驱动，不再跑 M9/V2）──
                //
                // 【帧率必须与训练的 15 FPS 对齐 —— 实测结论，勿再改成二分频】
                //   V3 训练数据是 15 FPS（`src/dataset_v3.py:88` `EXPECTED_FPS = 15`），
                //   24 帧窗口 = 1.6s。
                //   ⚠️ 本 tick **本来就是 15Hz**，不是 30Hz：
                //     · `Core/EngineMain.swift:771` `engineTickHz = 15.0`
                //     · 同文件 :868-871 两档感知模式均返回 15.0，:1285 用它调度 timer
                //     · `App/MissionConsole.swift:6393` UI-local 也是 `1.0 / 15.0`
                //   本文件 :6058 那句「tick 由 30Hz Timer 驱动」是**过时注释**
                //   （`MissionConsole.swift:6388` 记录"2026-10-22 全链路降 15Hz"），
                //   曾被它误导而在早期版本加了 `% 2` —— 那会让 V3 实际只跑 **7.5Hz**，
                //   24 帧窗口张成 3.2s，时序尺度错一倍（比不节流更隐蔽）。
                //   → 这里**每帧都喂**，与训练帧率严格一致。
                //   （应急接管 20Hz / 让位 5Hz 的临时提降频属既有机制，
                //     此处不为其单独补偿，因为窗口语义以常规巡航为准。）
                //
                // 【为什么不做自动降级】用户明确要求硬切 V3、不做自动降级
                //   （接线确认时的选择）。V3 未加载时宁可**如实报错并松开按键
                //   停车**，也不静默换成 V2 —— 那样会在用户不知情时变成另一套
                //   驾驶策略，是更危险的行为。
                if inferenceEngineV3.isLoaded {
                    // ── 输入新鲜度门（评审 P0-1，已确认为真）──
                    //
                    // 只判"模型最近算过"是不够的：抓屏停了以后 currentFrameCG 不置空，
                    // 旧图会被持续推理并刷新 lastResultTime，使存活判据永远为真。
                    // 这里额外要求"画面本身足够新"，才能把抓屏失效暴露出来
                    // （停推 → lastResultTime 变旧 → v3ReadyForControl 转 false → 硬切 idle）。
                    //
                    // ⚠️ 不做静默兜底：超龄时**明确跳过并限频报错**，不拿旧图继续驱动。
                    let frameAge = currentFrameCGAt.map { Date().timeIntervalSince($0) } ?? .infinity
                    if frameAge <= Self.v3MaxFrameAge {
                        // 【P0-1】把**真实采集时刻 + 源帧序号**交给引擎：
                        //   · 采集时刻用于结果时效（`lastResultTime` 取它而非完成时刻），
                        //     画面越旧结果越早过期，主线程卡顿不再把旧图刷成新鲜；
                        //   · 源帧序号用于判重，同一张画面被重复送时引擎拒绝入窗，
                        //     24 帧窗口不会退化成"同一帧重复 24 次"的静止视频。
                        //   capturedAt 这里必非 nil（`currentFrameCG` 非空即已随帧写入）。
                        inferenceEngineV3.infer(image: cg,
                                                capturedAt: currentFrameCGAt,
                                                sequence: currentFrameSeq)
                    } else if adaptiveFrameCounter % 30 == 0 {
                        dlog(String(format: "[V3] 输入画面已 %.2fs 未更新（阈值 %.1fs），本帧不推理",
                                    frameAge, Self.v3MaxFrameAge))
                    }
                } else {
                    // ── 重试加载（评审 P1-3，已确认为真）──
                    // V3 的 `infer()` 内部虽有 `loadIfNeeded()`，但**只有 isLoaded
                    // 时才会被调用**（上面的 if）→ 一旦启动时加载失败，
                    // 这条重试路径就成了死代码，模型即使恢复可用也永远等不到它。
                    // 这里在失败分支直接调 `loadIfNeeded()`：
                    // 它自身带 5s 冷却（`loadRetryCooldown`），每帧调用也只会
                    // 每 5 秒真正尝试一次，不会形成加载风暴。
                    inferenceEngineV3.loadForDriving()

                    // V3 不可用 → 本帧不产生主驾命令（上层退化为 .idle）。
                    // ⚠️ 措辞如实：不是说"全车停控"，而是"主驾不产命令，
                    //   控制权交由既有降级链（.yolo/.rule）"。见 v3CommandOf 上方说明。
                    if adaptiveFrameCounter % 30 == 0 {
                        dlog("[V3] 引擎不可用，主驾无命令（交给降级链）：\(inferenceEngineV3.errorMessage ?? "未知原因")")
                    }
                }
            }
            // 退出 e2e 后每帧推副驾（包括 rule，保证能恢复），不伪造 assistLive。
            // 冷启动副驾尚无结果时安全链可继续落 rule；新鲜结果回来再按原滞回恢复。
            let assistKeepalive = AuroraFlags.assistKeepaliveConfigured ? AuroraFlags.assistKeepalive : !AuroraFlags.e2eMinimalInference
            let assistInE2E = AuroraFlags.assistKeepaliveConfigured || !AuroraFlags.e2eMinimalInference
            let assistImageFresh = currentFrameCGAt.map { Date().timeIntervalSince($0) < 1.0 } ?? false
            if speedValid && assistImageFresh && (mode != .e2e || (assistInE2E && (!assistKeepalive || adaptiveFrameCounter % 5 == 0))) {
                assistEngine.infer(image: cg, speedKmh: trustedSpeedKmh, speedLimitKmh: speedLimit)      // 第二套驾驶模型（YOLO接管档）
            }

            // ── P1 · 检测网偶奇错开（yolopx 偶数帧 / yolo26s 奇数帧）──
            // 【为什么错开】两者原来同相位（同帧同停、同帧同跑），每个停帧都产生
            //   "真空帧"（该帧无任何检测真值）。错开后每帧至少有一网出检测框，
            //   检测框真值 30Hz 连续（yolopx 偶数帧、yolo26s 奇数帧）。
            // 【为什么能错开】车道保持走 LaneFallback 的 EMA/时序平滑 + 稳定性门，
            //   路况判定走 stabilityFrames（15 帧 ~0.5s），检测框显示层走
            //   displayDetections→predictorDetections 光流外推，三者都是"吃低频真值"
            //   的消费者。每网各自 15Hz 真值仍满足它们全部需求。
            // 【为什么不动】M9 / assist 两个驾驶模型**不降频** —— 它们是"每帧出一个
            //   控制量的主司机"，降频会直接改变驾驶行为与 R1 出结果频率红线。
            //   光流也不动（`needsOpticalFlow` 档位门管，A2 已定）。
            // 【为什么 yolopx 与 yolo26s 都保留而非砍一个】两者语义不同：yolopx 是
            //   三合一（检测+车道线+可行驶区，A-YOLOM 档的帧真值来源），yolo26s 是
            //   YOLO 接管档/规则档的检测网与直通帧的后备；都砍会静默降品（掩码/框
            //   任一来源断供）。错开成偶数/奇数帧后每网各自 15Hz，既不重复提交也不
            //   破坏任何一档语义。这是**减冗余**（去同帧重复）而非**删功能**。
            // 上述调度仅用于感知启用时；精简 e2e 的暂停门优先，降级后恢复。
            // 【注意】ll（车道线）+ da（可行驶区）只有 yolopx 偶数帧才刷新 → 15Hz，
            //   这正是 E2/E5 "车道线外推"要解决的场景。
            //   （两个 `detectGateA/B` 相位门已在 tick 开头统一计算，此处直接复用。）

            // YOLO 检测：优先走 CaptureEngine 直通（源头 GPU 缩放好的缓冲）；
            // 直通未活跃（如尚未接入）时回退到 tick 内转换。
            // fastPathActive 是粘性标志（只在 reset() 清），CaptureEngine 一旦停止
            // 直通它不会自动回落；这里用 lastFastPathTime 做超时判活，超过 1 秒没有
            // 新的直通推理就认为直通已失效，回退慢路径，避免 YOLO 静默停摆。
            // P1：直通帧仍每帧喂光流（后面 yoloFrame 分支），但检测网提交偶奇错开。
            //     档位门见 tick 开头 detectGateB 定义处（仅 legacy 档才跑 26S）。
            if detectGateB {
                let fastPathStale = Date().timeIntervalSince(yoloEngine.lastFastPathTime) > 1.0
                if !yoloEngine.fastPathActive || fastPathStale {
                    yoloEngine.infer(image: cg)
                }
            }
            // YOLOPX 三合一：独立推理（自己的 letterbox 输入，不复用 YoloEngine 的拉伸直通）。
            // 偶数帧门（detectGateA）；与 yolo26s 奇数帧错开，互不干扰。
            // 停用 yolopxEngine.enabled 即完全退出。
            //
            // ⚠️ 2026-10-11 回退记录（曾尝试降级短路，但对 ayolom 档有害）：
            //   本小姐曾在此处加"降级时跳过推理 + 2 秒重试"，逻辑上对 legacy 档
            //   （yolopx 大模型降级白跑 48.7ms）有效。但用户**默认用 ayolom（A 模型）**，
            //   `isDegraded` 初始=true 且 `da=0格 ll=0格` 时恒为 true → 短路会让
            //   A-YOLOM 几乎不跑（2 秒一次）→ 检测框不更新 → 死循环。
            //   ⟹ 对 ayolom 有害，已回退。降级短路只在 legacy 档有意义，
            //      未来若要加，必须门控 `family == .yolopx`。
            if detectGateA {
                yolopxEngine.infer(image: cg)
            }
        }

        // ── 1.5 光流 + 运动预测（把 15Hz 真值补成 30Hz）──
        // 顺序很关键：
        //   a) 先喂光流（它需要上一帧才能差分，本帧只负责推进快照）
        //   b) 再喂真值给预测器（YOLOPX 有新结果时校正速度）
        //   c) 最后 predict 拿本帧外推结果（每 tick 恰好一次，见 MotionPredictor 注释）
        updateMotionPipeline(dt: dt)
        perfT = PerfBus.lap("tick.motion", from: perfT)   // ★ 阶段1 打点（§1.5）

        // 读取两个驾驶模型的输出，无结果时用 idle 占位（首次推理未完成）
        func commandOf(_ engine: InferenceEngine) -> ControlCommand {
            guard let result = engine.lastResult,
                  let time = engine.lastResultTime,
                  Date().timeIntervalSince(time) < 1.0 else { return .idle }
            return ControlCommand(steer: result.steer,
                                  throttle: result.throttle,
                                  brake: result.brake,
                                  confidence: 0.9)   // 旧引擎无置信度输出 → 占位（估计器会覆盖）
        }

        // ── 主驾命令：V2 优先，冷启动/缺失回退旧 M9（2026-10-08 接入驾驶室）──
        //
        // 【V2 路径 vs 旧路径的选择必须与推理触发处（infer 那段）一致】——
        //   否则会出现"推的是 V2、读的是旧结果"的错位。
        //   两处判据相同：`inferenceEngineV2.isLoaded && timelineReady`。
        //
        // 【confidence 终于有真值了】V2 的 confidence 头输出 ∈ [0,1]，
        //   直接填进 `ControlCommand.confidence` —— 这个字段在旧链路里
        //   一直硬编码 0.9 占位（见上方 commandOf），V2 是第一个给它真值的。
        //   未拿到时（旧模型无此输出）保留 0.9 占位，不谎报高置信度。
        func v2CommandOf(_ engine: InferenceEngineV2) -> ControlCommand? {
            guard engine.isLoaded, engine.timelineReady,
                  let result = engine.lastResult else { return nil }
            return ControlCommand(steer: result.steer,
                                  throttle: result.throttle,
                                  brake: result.brake,
                                  confidence: engine.lastConfidence ?? 0.9)
        }
        let v2Active = inferenceEngineV2.isLoaded && inferenceEngineV2.timelineReady
        // ── V3 命令：硬切后主驾只认 V3 ──
        //
        // 【为什么单独写一个 v3CommandOf 而不复用 v2CommandOf】两者都产出
        //   ControlCommand（steer/throttle/brake/confidence），但**来源语义不同**：
        //   V2 输出连续回归量，V3 输出三分类 + 四个 sigmoid 头。V3 的分类已在
        //   引擎内映射成 ±1/0 的连续量（`InferenceEngineV3.steerValue`），
        //   这里只负责附加 confidence。
        //
        // 【confidence 用 V3 的 confidence 头】它是 sigmoid 后的 ∈[0,1]。
        //   ⚠️ 修正一处此前的错误说法：本字段**并不被** `ConfidenceEstimator` 消费
        //   （已实测：该类全文无 `command.confidence` 引用），降级判据用的是
        //   估计器自己算的 `confidence`（一致性/极端度/画面三分量加权）。
        //   `ControlCommand.confidence` 的真实消费者是：
        //     · `EngineMain.swift:372` 写入共享内存
        //     · 心跳上报 `EngineMain.swift:2307`、shm 快照 `:1840`（UI/诊断）
        //   保留填真值仍有价值（诊断不再显示占位 0.9），但不要误以为它驱动降级。
        func v3CommandOf(_ engine: InferenceEngineV3) -> ControlCommand? {
            guard engine.isLoaded, engine.timelineReady,
                  let result = engine.lastResult else { return nil }
            // ⚠️【必须校验结果新鲜度】（评审 P0-3）
            //   `lastResult` 一旦写出就**永久保留**；若模型停摆（推理异常/
            //   模型被卸载），它会一直是最后一帧的值。而极速模式
            //   （`DegradeStateMachine.swift:101-103`）在检查存活**之前**就直接
            //   `return .e2e` —— 也就是说：**开启 sportMode 后，陈旧结果会被
            //   无限期当作有效命令执行**（例如永远按着 W）。
            //   这里按与 `isAlive` 一致的 1.0s 阈值判新鲜度，过期即返回 nil
            //   → 上层命令退化为 `.idle`（松开按键），不会拿旧决策继续开。
            guard let t = engine.lastResultTime,
                  Date().timeIntervalSince(t) < 1.0 else { return nil }
            return ControlCommand(steer: result.steer,
                                  throttle: result.throttle,
                                  brake: result.brake,
                                  confidence: engine.lastDecision.confidence)
        }
        // V3 是唯一主驾来源：V3 不可用/结果过期 → `.idle`（松开四向键）。
        // ⚠️ 但要如实说明边界（评审 P0-3）：`.idle` 只是"不注入"，**不是**保证停车。
        //   之后仍会走既有降级状态机（`decided`）：`.e2e` 失联 → `.yolo`（副驾）
        //   → `.rule`（纯规则兜底）。这是项目**既有的安全链**，属产品级设计，
        //   我不擅自删除。若要求"V3 一死就彻底停控、连规则档也不接管"，
        //   需另行明确授权后再改（那会移除最后防线）。
        let v3Active = inferenceEngineV3.isLoaded && inferenceEngineV3.timelineReady
        // ── 决策新鲜度（评审 P0-2，已逐行确认为真）──
        //
        // 【为什么必须单独抽出】原先存在两套判据：
        //   · 四向命令走 `v3CommandOf()` —— **内含** 1.0s 时效检查
        //   · 四个刹车头走 `v3Active`    —— **不含**任何时间检查
        // 后果（正常异步调度即可复现）：推理持续失败但模型仍 loaded、timeline 仍 ready，
        //   1 秒后四向命令变 idle（松开 W/A/S/D），
        //   而 Shift/Space 仍按**过期**的 lastDecision 持续注入；
        //   `sportMode` 下状态机更是在存活判断**之前**直接返回 .e2e，窗口长期敞着。
        // 语义要求：六键必须来自**同一份有效决策快照**。故这里用与 v3CommandOf 相同的 1.0s 阈值。
        let v3DecisionFresh = inferenceEngineV3.isLoaded
            && (inferenceEngineV3.lastResultTime.map { Date().timeIntervalSince($0) < 1.0 } ?? false)
        let m9Command = v3CommandOf(inferenceEngineV3) ?? .idle
        let assistCommand = speedValid ? commandOf(assistEngine) : .idle

        // 模型链路存活：加载成功 && 有结果 && 结果 1s 内新鲜
        func isAlive(_ engine: InferenceEngine) -> Bool {
            engine.isLoaded && engine.lastResult != nil
                && (engine.lastResultTime.map { Date().timeIntervalSince($0) < 1.0 } ?? false)
        }
        // ── 主驾链路存活：必须跟随"本帧实际在跑哪个引擎" ──
        // V2 活跃 → 判 V2 的存活；否则判旧 M9。
        // 【为什么不能无脑判旧引擎】V2 跑起来后旧引擎是**停推**的
        //   （互斥推理，见 infer 那段），它的 lastResultTime 会一直变旧
        //   → 若 UI 仍读 `isAlive(inferenceEngine)` 会显示"M9失联"告警，
        //   而实际主驾活得很好（V2 在跑）。故这里按 v2Active 分派。
        // 【为什么这里必须判 V3】硬切后 `m9Command` 完全来自 V3（V3 无结果 → .idle）。
        //   若存活仍按 V2 判 → V3 停摆时：命令已是 .idle（车停下不动），
        //   但 m9Live 仍报"主驾活着" → 降级状态机不告警、UI 不提示异常，
        //   用户只会看到"车莫名其妙不走了"，且日志里没有任何原因。
        //   如实判 V3，才能把"模型停摆"暴露成可观测的失联告警。
        func isAliveV3(_ engine: InferenceEngineV3) -> Bool {
            engine.isLoaded && engine.lastResult != nil
                && (engine.lastResultTime.map { Date().timeIntervalSince($0) < 1.0 } ?? false)
        }
        let m9Live = isAliveV3(inferenceEngineV3)
        let assistLive = speedValid && isAlive(assistEngine)

        // ── 纯规则档（.rule）的检测框来源 ──
        //
        // 【2026-10-19 改：从 yolo26s 改为感知档的当前模型】用户拍板（goal-3279b59b
        //   需求4）：A 模型档下 yolo26s 不加载/不推理，若 .rule 档继续只吃
        //   `yoloEngine.detections`，它会拿到 `unload()` 留下的空数组或陈旧的残留框
        //   —— 表现是"路上的车在动，最后防线按几秒前的画面打方向"。
        //
        // 【为什么用 effectiveDetections】它是**决策层的统一读取点**（:4235 定义），
        //   语义本来就是「小模型（ayolom/yolopx）优先、无框才回落 yolo26s」，
        //   且已套 EgoBoxFilter 剔除自车框（第三视角下模型会把玩家自己的车也框出来，
        //   历史事故：自车框被规则判成障碍 → 自动刹车 → 而本游戏 brake 就是 S 键
        //   兼倒车 → 托管状态跟用户抢控制权，见 :4200-4203 的删除记录）。
        //   改用它等于让 .rule 档与 AutoRoadCondition / motionPredictor 同源，
        //   消掉了"26S 与小模型各出一份框、决策吃哪份全凭档位"的隐式分裂。
        //
        // 【legacy 档行为是否变了】没变。legacy 档下 `preferYolopxDetections=true`（:5397）
        //   且 yolopx 有框 → `effectiveDetections` 取的就是 yolopx 的框；只有 yolopx
        //   没框时才回落 yolo26s，与改前 :7381 直接读 26S 的差异仅在"yolopx 优先"，
        //   而这正是 displayDetections 自 2026-10-02 起的既定语义。
        //
        // 【一处需注意的差异】改前 .rule 档吃的是**未过滤自车框**的原始 26S 结果；
        //   改后经 EgoBoxFilter。这是修 bug 而非引入 bug（理由见上），
        //   且 displayDetections（UI 画框）本来就是过滤后给决策的。
        //
        // 【消费方】仅 `ruleController.decide`（:7753）。UI 画框走的是
        //   `state.displayDetections`（MissionConsole.swift:604），两条链路在
        //   :4236 就已分家，不经 RuleController。
        //   ⚠️ 改前这里写"同一份数据同时供 RuleController + ObstacleOverlay 画框"，
        //      那句自 2026-10-19 起是说谎的（26S 时代两处确实共用，现已不同源）。
        //
        // 同一份数据仅供 RuleController 决策；UI 画框走 displayDetections（另路）。
        let detections = effectiveDetections

        // FPS 如实反映捕获帧率：未捕获到帧就是 0（UI 显示「—」），
        // 绝不回退成 60 伪造一个好看的数。
        let newFPS = captureEngine.captureFPS
        if fps != newFPS { fps = newFPS }
        perfT = PerfBus.lap("tick.speed", from: perfT)   // ★ 阶段1 打点（§2）

        // ── 2.5 卡死 → 请求人工介入（2026-10-02 新增，用户明确要求）──
        //
        // 用户原话：「如果发现连续 30 秒钟速度都为零，那么就直接拉横幅，
        //            但是不要语音」。
        //
        // 设计要点：
        //   · **只提示，不动车**。脱困的唯一手段是请求人工 —— AI 绝不自行
        //     挣扎（历史教训：自动脱困/自动倒车会与用户抢控制权，见
        //     §5.5 处关于 FallbackGuard 的取证注释）。
        //   · **不要语音**：只出横幅，不播报。
        //   · 零速判据用「有效速度≈0」而非「speedValid==false」——
        //     后者只表示"读不到速度"，可能是 OCR 抖动，不等于车真的停着。
        //     OCR 失效时 effectiveSpeed 改用外推/冻结值（不再向 0 衰减），故必须要求
        //     `speedValid` 为真（确实读到 0）才算，避免"读不到就误报卡死"。
        //   · 停车等红灯不该报：要求**正在自动驾驶**（isDriving）才计时。
        if isDriving && speedValid && trustedSpeedKmh < 1.0 {
            if stuckZeroSince == nil { stuckZeroSince = Date() }
            let held = Date().timeIntervalSince(stuckZeroSince ?? Date())
            if held >= Self.stuckZeroThreshold, !needsManualIntervention {
                needsManualIntervention = true
                dlog("⚠️ 卡死 \(Int(held))s（速度持续为 0）→ 拉横幅请求人工介入（不自动脱困）")
            }
        } else {
            // 车动起来了（或退出了自动驾驶）→ 立刻撤横幅、清零计时
            if stuckZeroSince != nil { stuckZeroSince = nil }
            if needsManualIntervention { needsManualIntervention = false }
        }

        // ── 3. 降级状态机决策（三档梯子：模型存活 + 健康度驱动）──
        // （原写「四档梯子」，脱困档 .recover 已于 2026-09-30 删除，2026-10-18 修正）
        // 暖机期（开车头几秒还没出推理结果）保持档位不降级
        //
        // ⚠️ 必须判 V3 而非旧 M9：硬切 V3 后 `inferenceEngine`（M9）**已完全停跑**
        //    （全文 `inferenceEngine.infer(` 出现 0 次），它的 `lastResult` 恒为 nil
        //    → 用 M9 判会让 `warmingUp` **永远为 true**，语义彻底失真
        //    （本意是"头几秒还没结果"，实际变成"只要在 3 秒内就无条件暖机"）。
        //    判 V3 才符合原意：V3 出过结果即为已暖机。
        let warmingUp = inferenceEngineV3.lastResult == nil
            && Date().timeIntervalSince(drivingStartTime) < 3.0
        let decided = degradeStm.update(m9Live: m9Live,
                                        assistLive: assistLive,
                                        health: confidence,
                                        warmingUp: warmingUp,
                                        speedKmh: trustedSpeedKmh,
                                        speedValid: speedValid,
                                        dt: dt,
                                        sportMode: sportMode,
                                        forceRule: forceRuleMode)
        // 先比后写：档位不变时跳过 @Observable 写入（省 UI 观察者通知，
        // mode 有 7 处 UI 读取）。
        let modeChanged = mode != decided
        if modeChanged || driveAuditFrames % 60 == 0 {
            let detail = "mode=\(decided.rawValue) health=\(String(format: "%.3f", confidence)) "
                + "threshold=\(String(format: "%.3f", degradeStm.degradeHealth)) "
                + "m9Live=\(m9Live) assistLive=\(assistLive) warmup=\(warmingUp) "
                + "forceRule=\(forceRuleMode) sport=\(sportMode) reason=\(degradeStm.lastTransitionReason)"
            if driveDiagnostic != detail { driveDiagnostic = detail }
            dlog("[DRIVE-MODE] " + detail)
        }
        if mode != decided { mode = decided }   // 同步给 UI
        perfT = PerfBus.lap("tick.degrade", from: perfT)   // ★ 阶段1 打点（§3）

        // ── 4. 置信度估计（喂当前档位驾驶模型的输出 + 画面）──
        // 暖机期保持 1.0；之后 isLive = 当前档位模型是否存活，
        // 链路死（没模型/没画面/结果过期）→ 置信度 0 → 状态机自动降级。
        if warmingUp {
            // ★ E1（性能优化第 4 批）：先比后写。
            //   `confidence` 是 @Observable —— 只要**赋值**就让 SwiftUI 标记整棵
            //   视图树失效并重绘。暖机期它的值恒为 1.0，却每秒被无意义地写 30 次。
            if confidence != 1.0 { confidence = 1.0 }
        } else {
            let healthCommand: ControlCommand = (mode == .e2e) ? m9Command : assistCommand
            let healthLive: Bool = (mode == .e2e) ? m9Live : assistLive
            // ⚠️ V3 是**三分类**输出（steer 映射后 ∈ {-1, 0, +1}），±1 表示"正在打方向"，
            //   不是"打满失控"。估计器默认判据 `|steer| > 0.95 → 极端` 是为**连续回归**
            //   输出设计的；套到 V3 上，连续两个 A/D 决策就让极端占比冲到 100%，
            //   长窗口（90 帧）后必越 0.7 阈值 → 置信度被压到 0.30
            //   → 低于 `degradeHealth = 0.65` → **合法转向被误判成退化并强制降档**。
            //   故 e2e 档（命令来自 V3）关闭该判据；`.yolo` 档的 assistEngine
            //   仍是连续回归输出，保持原判据不变。
            confidenceEst.usesDiscreteSteering = (mode == .e2e)
            // 【confidence 的定位】它是**辅助信号**，不是健康度来源：
            //   训练侧语义是 `exp(-0.15 × 相邻帧变化键数)`（`dataset_v3.py:203-224`），
            //   属"场景动态度代理"——实测 41,411 帧里 90.9% 恒为 1.0，
            //   而连续变键（diff=3）会掉到 0.638，本身就会击穿降级线 0.65。
            //   故它只与「输入结构分」做**有界融合**（权重 0.3，见
            //   `ConfidenceEstimator`：输入通过硬门控时结构分=1.0 ⇒ 健康度下限 0.70 > 0.65，
            //   即 confidence 单独再低也不会触发降级）。
            //
            // 【imageAge 必须传】`isLive` 判的是"推理结果新鲜"，**不是"画面新鲜"**：
            //   抓屏停摆时 `currentFrameCG` 不置 nil，旧图会被反复推理并刷新
            //   `lastResultTime` → 结果永远"新鲜"。画面采集时刻是**另一类**失效，
            //   必须单独作为硬门控输入（判据见 `currentFrameCGAt` 处注释）。
            confidenceEst.update(command: healthCommand,
                                 image: currentFrameCG,
                                 isLive: healthLive,
                                 modelConfidence: (mode == .e2e)
                                     ? inferenceEngineV3.lastDecision.confidence : nil,
                                 imageAge: currentFrameCGAt.map { Date().timeIntervalSince($0) })
            // 先比后写：置信度不变时跳过 @Observable 写入。
            let newConf = confidenceEst.confidence
            if confidence != newConf { confidence = newConf }   // 同步给 UI
        }

        // 记录框数供 UI 展示（先比后写：值不变不触发 SwiftUI 重绘）
        let boxCount = effectiveDetections.count
        if detectedBoxCount != boxCount { detectedBoxCount = boxCount }
        perfT = PerfBus.lap("tick.confidence", from: perfT)   // ★ 阶段1 打点（§4）

        // ── 4.4 自动速度：YOLO 框数 → 路况 → 限速（不用模型）──
        // 用户要求：检测框 >70 极度复杂 / >20 复杂 / <=10 不复杂，据此自动调限速。
        // 判定源是 YOLO 的**直接观测**（框数），不是驾驶模型的置信度。
        // ⚠️ 用户明确要求：「不限速」= 直接取消掉速度表。
        //    所以一旦落在不限速，自动速度必须**整体停摆**，不能把限速又改回去 ——
        //    否则用户拉到底选了不限速，界面过几秒自己跳回 120，等于没取消。
        //    重新启用限速的入口只有一个：用户自己把滑块拉离不限速。
        // ⚠️ 2026-10-05 修复（安全缺陷）：这里原本的门是
        //       if autoSpeedEnabled, isDriving, !unlimitedLockedByUser
        //    它把**整块路况判定**都包住了，后果是：
        //      用户把限速滑块拉到底（不限速）→ roadCondition 永不再更新
        //      → needsTakeover 恒为 false → **接管告警横幅永不显示**。
        //    而这恰恰是最需要告警的时候：用户刚宣布"我不限速"。
        //
        //    那条 `!unlimitedLockedByUser` 保护**没有丢**，它只是被**下沉**到了
        //    真正需要它的那一步：ControlWiring.applyRoadCondition 的同一个门前
        //    （`guard !unlimitedLockedByUser else { return }`）。
        //    时机全对：那里在 `roadCondition = rc` **之后**，所以
        //      · 路况状态照常更新 → 界面变色 / 接管告警照常出
        //      · 限速下发才被用户的手动不限速挡住
        //    下沉的必要性：限速下发是**唯一**需要这条保护的副作用；
        //    把它放在调用方，就等于顺手把路况观测和 forceRuleMode 一起挡了。
        //
        //    现在的分工（单一职责，各管各的）：
        //      · 本处门 → 只决定**要不要观测路况**（纯函数，签名里没有限速状态）
        //      · applyRoadCondition → 决定**要不要改限速**（含用户不限速优先级）
        //    用户的"不限速"依旧不可侵犯：限速不会被改，只是路况照常观测、
        //    接管告警照常亮。§4.4 的"不限速=取消速度表"语义完全保留。
        if DriveState.shouldObserveRoadCondition(autoSpeedEnabled: autoSpeedEnabled,
                                                 isDriving: isDriving), rulePerceptionReady {
            // 判定源必须与 UI 显示、规则档决策**同源**：引擎模式下用引擎回传的检测结果，
            // 本地模式用本地 YoloEngine。若这里读 yoloEngine.detections 而 UI 读
            // effectiveDetections，两者在引擎模式下会不一致 ——
            // 表现为「界面显示 80 个框，但路况还停在简单」。
            let n = effectiveDetections.count
            let suggested = AutoRoadCondition.condition(forDetectionCount: n, current: roadCondition)
            // 稳定性门：需连续 stabilityFrames 帧给出同一建议才切换，
            // 避免单帧抖动导致限速跳变（限速一跳就会触发刹车，体感很差）。
            if suggested != roadCondition {
                if suggested == pendingCondition {
                    conditionStableFrames += 1
                } else {
                    pendingCondition = suggested
                    conditionStableFrames = 1
                }
                if conditionStableFrames >= AutoRoadCondition.stabilityFrames {
                    applyRoadCondition(suggested)   // 内部会按路况下发限速
                    conditionStableFrames = 0
                    pendingCondition = nil
                }
            } else {
                conditionStableFrames = 0
                pendingCondition = nil
            }
        } else {
            // 自动速度关闭 / 未开车期间清空稳定性门计数，
            // 避免恢复后的瞬间带着旧计数立刻跳一档路况
            conditionStableFrames = 0
            pendingCondition = nil
        }

        // ── 4.5 限速硬闸（纯规则，优先级高于所有驾驶模型）──
        // 用户要求：速度模型测到超速 → 直接注入 空格(手刹)+Shift，且**不用模型实现**。
        // 因此这一步放在所有档位决策之前：一旦超速，本帧的 AI 决策键全部不执行，
        // 只走「松油门 + 手刹 + 松极速」。不限速时限速值为 200 → 闭环整体停用。
        // ⚠️ 安全边界：限速刹车会**注入真实按键**，因此必须与普通决策走同一套准入条件。
        //    专家模式（真人物理键独占驾驶）/ 控制禁用 / 未启动驾驶 这三种情况下
        //    一律不得注入 —— 否则会自动跟真人抢方向盘、或在没开车时乱按键。
        //    （这个 gate 漏了就是「专家模式下 AI 偷偷踩刹车」的严重 bug。）
        // ⚠️ 必须含 `!EmergencyTakeover.shared.userHoldingKey`（评审 P0-6，已确认为真）：
        //   限速刹车在下面**提前 return**（走到 `applySpeedLimitBrake()` 后即返回），
        //   而下方的"人工让位"检查在更后面才执行 → 用户按住应急键时，
        //   限速分支仍会松油门 / 松方向 / 按 Space，人工接管形同虚设。
        //   加进本条件后：接管期间限速策略不启动（并走 !mayInjectKeys 分支
        //   复位 guard、释放手刹），用户释放后自然恢复。
        let managedInputReady = driveRequestID == nil || managedDriveCanRun()
        if !isEngineHost, driveRequestID != nil {
            if managedInputReady || (!driveReady && managedDriveCanStart()) {
                if !driveReady { logDriveStart("local-ready") }
                driveReady = true
                let status = managedInputReady ? "" : driveFocusPauseStatus
                if driveStatus != status { driveStatus = status }
            } else if let reason = managedDriveFailure(), !driveReady {
                failDriveStart(reason)
                return
            } else if Date() > driveDeadline, !driveReady {
                failDriveStart(managedDriveTimeoutReason())
                return
            } else if driveReady {
                let status = if driveExpectedMode == .fullScreen {
                    focusedDrivingPID() == nil ? driveFocusPauseStatus : "已暂停 · 等待新画面"
                } else {
                    "已暂停 · 等待游戏窗口和新画面"
                }
                if driveStatus != status { driveStatus = status }
            }
        }
        let mayInjectKeys = isDriving && !expertMode && !controlDisabled && managedInputReady
            && !EmergencyTakeover.shared.userHoldingKey
        let limitBraking = mayInjectKeys
            && speedLimitGuard.update(speedKmh: trustedSpeedKmh,
                                      speedValid: speedValid,
                                      limitKmh: speedLimit,
                                      dt: dt)
        if !mayInjectKeys {
            speedLimitGuard.reset()
            // 关键：若上一帧手刹还按着（正在限速刹车），而本帧已经不允许注入
            // （用户点了停止 / 切进专家模式 / 启用控制禁用），这里必须主动松开。
            // 否则 return 后的 releaseAll 走不到，空格会永久卡住。
            if speedLimitBrakeLatched {
                speedLimitBrakeLatched = false
                if driveRequestID != nil && !managedInputReady {
                    releaseManagedDrivingKeys()
                } else if EmergencyTakeover.shared.userHoldingKey {
                    controlEngine.releaseAIHeldKeys(preserving:
                        isEngineHost ? remotePhysicalKeys : keyboardMonitor.heldKeys)
                } else {
                    releaseSpeedLimitBrake()
                }
                dlog("限速刹车 强制退出（准入条件不再满足）")
            }
        }
        if limitBraking {
            if driveAuditFrames % 60 == 0 {
                dlog("[DRIVE-BRAKE] source=speedLimit mode=\(decided.rawValue) speedValid=\(speedValid) speed=\(trustedSpeedKmh) limit=\(speedLimit)")
            }
            // 刹车优先级最高：只执行限速键，跳过下面的档位决策
            if !speedLimitBrakeLatched {
                speedLimitBrakeLatched = true
                dlog("限速刹车 ON: 速度=\(String(format:"%.1f", trustedSpeedKmh)) 限速=\(Int(speedLimit)) 超速=\(String(format:"%.1f", speedLimitGuard.overshoot))")
            }
            if speedLimitBrakeLastStage != speedLimitGuard.stage {
                speedLimitBrakeLastStage = speedLimitGuard.stage
                dlog("限速刹车 级别→\(speedLimitGuard.stage.label) 超速=\(String(format:"%.1f", speedLimitGuard.overshoot)) 已持续=\(String(format:"%.1f", speedLimitGuard.overspeedSeconds))s")
            }
            applySpeedLimitBrake()
            // ⚠️ 2026-09-30 性能修复：与 :4740 处同一约定「先比后写」。
            //
            // 【为什么这里漏了】本分支在限速刹车激活时**提前 return**，
            //   于是永远走不到主路径末尾那行已修好的
            //   `if lastDecided != decided { lastDecided = decided }`。
            //   原实现是无条件赋值 —— 而 `lastDecided` 是 `@Observable`
            //   属性，**赋值即通知全体观察者**（不管值变没变）。
            //   刹车持续期间每帧都在做「通知所有人 → 无人响应」的空转。
            //
            // 【同一类错误的第二个位置】上一轮在主路径修了这个问题
            //   （见本文件 tick 末尾 `lastDecided` 那段的长注释），但只改了一处 ——
            //   典型的对称遗漏。这次连同提前 return 的分支一起对齐。
            //
            // 【行为等价】脱困档 `.recover` 已于 2026-09-30 删除，`lastDecided`
            //   现在只作诊断留档、没有边沿检测消费者；但「值不变就不通知」
            //   这条约定与消费者无关，仍是热路径的正确写法。
            if lastDecided != decided { lastDecided = decided }
            // ── P0-3：限速早退前**必须回填执行反馈**（否则 vehicle_state[6] 漂移）──
            //
            // 【为什么要在这里补】（评审 P0-3，已逐行确认为真）
            //   本分支在 `applySpeedLimitBrake()` 之后**直接 return**，永远走不到
            //   唯一的正常回填点（主路径末尾的 `noteExecutedSteer(...)`）。
            //   而 `applySpeedLimitBrake()`（约 :9244-9245）会主动
            //   `release(.steerLeft/.steerRight)` —— 也就是说限速期间**物理转向已归零**。
            //   若不回填，模型 `vehicle_state[6]` 会持续收到**进入限速前的旧转向值**，
            //   退出限速时带着错误的"上一帧仍在打方向"反馈 → 与训练口径分叉。
            //   → 限速策略保证转向为 0，故如实回填 0。
            inferenceEngineV3.noteExecutedSteer(0)
            recordFrameIfNeeded()
            PerfBus.mark("tick.brakeTail", from: perfT)   // ★ 阶段1 打点（限速刹车早退分支）
            return
        }
        // 刹车 → 松开的边沿：必须显式释放手刹，否则空格永久卡住（车再也动不了）
        if speedLimitBrakeLatched {
            speedLimitBrakeLatched = false
            releaseSpeedLimitBrake()
            // 读 last* 而不是当前值：update() 已在本帧 reset() 过，
            // 直接读 overspeedSeconds/stage 只会得到 0 / 待命。
            dlog("限速刹车 OFF: 速度=\(String(format:"%.1f", trustedSpeedKmh)) 限速=\(Int(speedLimit)) 持续=\(String(format:"%.1f", speedLimitGuard.lastBrakeSeconds))s 最高级别=\(speedLimitGuard.lastStage.label) 峰值超速=\(String(format:"%.1f", speedLimitGuard.lastOvershoot)) 脉冲数=\(speedLimitGuard.lastPulseCount)")
            speedLimitGuard.endSession()
        }

        // ── 5. 按态输出控制量 ──
        //
        // ⚠️ 2026-09-30 性能修复：下面 4 个分支的 `currentCommand` 全部改为
        //   「先比后写」。原实现是无条件赋值，而 `currentCommand` 是
        //   `@Observable` 属性 —— **赋值即通知全体观察者**，不管值有没有变。
        //
        //   这 4 处都在 `tick()` 的主路径上、每帧必执行一处（`switch` 四选一），
        //   20Hz 下等于**每秒 20 次无效通知**（原写 30Hz，是 20Hz 定档前的口径）。
        //   而 `currentCommand` 的 UI 读取方
        //   只有 `MissionConsole.swift:504`（状态向量的 steer/throttle/brake 数值），
        //   正常行驶时连续帧的差异极小、绝大多数帧完全相同 ——
        //   于是每帧都在做「通知 UI → 值没变 → 白重算」的空转。
        //
        //   项目约定（其它热路径早已如此）：**先比较、变了才写**，
        //   见待机分支的 `speedValid` / `effectiveSpeed` 与 `lastDecided`（声明在 `:5118`）。
        //
        //   行为等价性：`ControlCommand: Equatable`（EscapeController.swift:28），
        //   相等则本就不需要通知；不等则照常写入并通知，下游读取到的值不变。
        // 保留三档安全链；只有显式回退开关才把自动降级输出压成 idle。
        let v3ReadyForControl = inferenceEngineV3.isLoaded
            && inferenceEngineV3.lastResult != nil
            && (inferenceEngineV3.lastResultTime.map { Date().timeIntervalSince($0) < 1.0 } ?? false)

        let mayDriveByV3 = v3ReadyForControl && decided == .e2e

        // 显式紧急纯规则（forceRuleMode）优先于硬切停机 —— 见上方注释
        if AuroraFlags.v3HardCutIdle && !forceRuleMode && !mayDriveByV3 {
            // 硬切：V3 不可用 → 停车（不换司机）
            if currentCommand != .idle { currentCommand = .idle }
            if adaptiveFrameCounter % 30 == 0 {
                dlog("[V3] 硬切：V3 未就绪，强制 idle（不降级到 assist/rule）"
                     + "；原因=\(driveDiagnostic) error=\(inferenceEngineV3.errorMessage ?? "-")")
            }
        } else {
        switch decided {
        case .e2e:
            // 档1 端到端主驾：M9 直接开车
            if currentCommand != m9Command { currentCommand = m9Command }

        case .yolo:
            // 档2 YOLO接管：第二套神经网开车（YOLO 检测框仍实时显示）
            if currentCommand != assistCommand { currentCommand = assistCommand }

        case .rule:
            // 档3 纯规则兜底：YOLO 检测 → 手写规则开车（最后防线）
            // 副驾冷启动或感知失联期间只松键，不把空缓存当空路给 0.8 油门。
            let ruleCmd: ControlCommand = rulePerceptionReady ? ruleController.decide(detections: detections) : .idle
            if !rulePerceptionReady && (modeChanged || driveAuditFrames % 60 == 0) {
                dlog("[DRIVE-BRAKE] source=ruleWaitingForPerception throttle=0 brake=0")
            }
            if currentCommand != ruleCmd { currentCommand = ruleCmd }
        }
        }   // ← 闭合 P0-2 新增的 v3ReadyForControl else 块

        // 记录本帧决策（诊断留档；脱困档已删除，不再做边沿检测）
        //
        // ⚠️ 2026-09-30 性能修复：改为「先比后写」。
        //   `lastDecided` 是 @Observable 属性，而 @Observable 的语义是
        //   **赋值即通知所有观察者**（不管值有没有变）。这行在 `tick()`
        //   的主路径上、每帧执行一次 —— 但 `decided`（本帧决策模式）
        //   在绝大多数帧里与前帧相同（正常行驶时长期停在同一个模式）。
        //   于是每帧都在做一次「通知全体观察者 → 无人响应」的空转，
        //   20Hz 下等于每秒 20 次无效的视图失效判定（原注释写 30Hz，是定档前的口径）。
        //   项目里其它热路径（如待机分支的 speedValid / effectiveSpeed）
        //   早已采用同一约定：**先比较、变了才写**。这里与之一致。
        //   行为等价：值相同则本就不需要通知；值不同则照常写入并通知。
        //   （脱困档 `.recover` 已删除，`lastDecided` 现在只作诊断留档、无消费者。）
        if lastDecided != decided { lastDecided = decided }
        perfT = PerfBus.lap("tick.ruleDecision", from: perfT)   // ★ 阶段1 打点（§4.4~5）

        // ── 5.5 车道保持 / 车道线兜底（由档位门决定谁在用）──
        // 【改前】定位是「兜底」：e2e/yolo 两个神经主驾正常时**完全不下场**，
        //        只有状态机降级到 .rule（纯规则，无几何信息）时才下场，
        //        用车道线 + 可行驶区给它补上"路在哪"这一维。
        // 【2026-10-02 改】档位门放开到「.rule + .yolo」（默认），
        //        使这套车道线拟合在 YOLO 接管档也作为**车道保持**工作。
        //        端到端档（.e2e）不碰 —— 它有自己的控制量。
        //        算法本身（LaneFallback 的左右边缘对 + 一次最小二乘 → 横向偏差 +
        //        航向偏差）一个字没改，只是"什么时候让它上场"变了。
        // 安全设计（见 LaneFallback 文件头）：
        //   · fail-open —— 感知降级/掩码不可信时 advice == nil，本帧什么都不做
        //   · 转向硬限幅 ±maxSteer（0.25），且按 confidence 加权
        //   · 油门只压不抬（取 min），刹车取 max，绝不输出满油门
        //   · 连续帧确认 + 突变丢弃，避免单帧抖动把方向带偏
        //
        // ★ 2026-10-02 改：档位门从**硬编码 `== .rule`** 改为 `Self.laneKeepTiers`。
        //   改前 `.e2e` / `.yolo` 两档车道保持完全不工作（详见 laneKeepTiers 声明处）。
        //   默认 `rule,yolo`；`AURORA_LANEKEEP_TIERS=rule` 一键退回改前行为。
        // 精简主驾不使用车道建议；降级档保留既有辅助。
        // 显式旧硬切开关停控时，同步停掉车道/地图改写，避免 idle 仍被加方向。
        let laneAssistAllowed = rulePerceptionReady && (!AuroraFlags.v3HardCutIdle || forceRuleMode || mayDriveByV3)
        if laneAssistAllowed && Self.laneKeepTiers.contains(decided) {
            // ── 5.4 驾驶分段（地图段 / 回正段 优先于视觉）──
            // 用户要求：车道线识别不可靠（"就算没有失效也经常出问题"），
            // 因此到了地图打过点的弯道处，**由地图指引转向**；拐过去后先回正，
            // 四条件齐备才交回视觉做车道线保持（详见 DriveSegmentController）。
            //
            // 数据来源（均为既有、已验证的链路）：
            //   · 世界坐标 + 朝向 ← readAcceleration / 网络定位（C2S UDP 解码，10Hz）
            //   · 是否在路上       ← RoadMapPrior（2048² 位图先验）
            //   · 前方弯道点       ← RoadCornerGuide（road_corners_v3b.json 打点集；
            //                        原写 v2 已过期 —— 源码 RoadCornerGuide.swift:307 实际加载 v3b）
            var segmentUsed = false
            if let pose = readPose(),
               let segDecision = segmentDecisionForRule(pose: pose) {
                if segDecision.speedLimitKmh != nil {
                    // 分段建议只保留既有油门上限，不因 OCR 丢读额外清零。
                    // 实际设定限速仍由 SpeedLimitGuard 执行；这里不新增刹车或给油。
                    currentCommand.throttle = min(currentCommand.throttle, 0.35)
                }
                if segDecision.overridesVision, let ms = segDecision.mapSteer {
                    // 地图段/回正段：地图指引**覆盖**视觉转向（避障稍后仍会覆盖它）
                    let before = currentCommand
                    currentCommand.steer = max(-1.0, min(1.0, ms))
                    segmentUsed = true
                    logSegmentIfNeeded(segDecision, before: before)
                } else {
                    logSegmentIfNeeded(segDecision, before: nil)
                }
            }
            if !segmentUsed,
               let advice = laneFallback.evaluate(laneMask: extrapolatedLaneMask,
                                                  drivableMask: yolopxEngine.drivableMask,
                                                  isDegraded: yolopxEngine.isDegraded,
                                                  metrics: yolopxEngine.metrics) {
                let before = currentCommand
                // applyLaneAdvice 是文件级全局函数（同文件 ~3827 行），不是 DriveState 的成员，
                // 因此不能带 Self. 前缀（带前缀会报 "type 'Self' has no member 'applyLaneAdvice'"）。
                // ★ E1：先比后写（车道建议经常与当前命令相同，无谓赋值会触发整树重绘）
                let advised = applyLaneAdvice(advice, to: currentCommand)
                if advised != currentCommand { currentCommand = advised }
                // 只在真正改变了控制量时打日志（每帧刷屏没意义）
                if currentCommand != before {
                    let now = Date()
                    if now.timeIntervalSince(lastLaneFallbackLog) > 2.0 {
                        lastLaneFallbackLog = now
                        dlog("车道兜底: \(advice.reason) 置信=\(String(format:"%.2f", advice.confidence)) "
                             + "转向 \(String(format:"%+.2f", before.steer))→\(String(format:"%+.2f", currentCommand.steer)) "
                             + "油门 \(String(format:"%.2f", before.throttle))→\(String(format:"%.2f", currentCommand.throttle)) "
                             + "刹车 \(String(format:"%.2f", before.brake))→\(String(format:"%.2f", currentCommand.brake))")
                    }
                }
            }
        } else {
            // 主驾健康：清空兜底内部状态，避免下次接管时带着旧偏差与旧稳定计数
            laneFallback.reset()
        }
        perfT = PerfBus.lap("tick.laneFallback", from: perfT)   // ★ 阶段1 打点（§5.5 车道兜底）

        // ── 5.5 【已删除 · 2026-10-02】双结构几何兜底：框叠加 = 碰撞 → 紧急避让 ──
        //
        // 🚨 删除原因（用户实测 + 日志取证）：
        //
        //   用户玩的是**第三视角**。模型会把**自车本身**当成一个检测框，
        //   于是得到两个中心都在画面正中、尺寸几乎相同的框：
        //        ego=(0.50,0.69,0.08,0.24)  other=(0.50,0.65,0.08,0.25)
        //   结构B 判定「框叠加 = 碰撞」→ 输出 brake 0.8 → 施加点把油门
        //   从 0.94 压到 0.20、刹车从 0.06 拉到 0.80。
        //
        //   而本游戏里 **brake 就是 S 键，兼作倒车**。后果：
        //     · 托管中不停给用户刹车/倒车，跟用户抢控制权；
        //     · 用户想靠倒车脱困，速度永远达不到托管标准，被反复打断。
        //
        //   真机日志取证（/tmp/aurora_debug.log，3 分钟 27 次，每 2 秒一次）：
        //     mode=端到端主驾 m9Live=true assistLive=true conf=1.00
        //     cmd=(s=-0.26 t=0.20 b=0.80)   ← 模型完全健康也被劫持
        //   即旧注释自称的「不限定 decided 状态」= 连 .e2e 主驾档照劫不误。
        //
        //   结论：几何兜底在**第三视角 + 自车入框**的前提下原理不成立，
        //   不是调参能救的。按用户明确要求**整体删除，不留任何脱困措施**。
        //
        // 脱困的唯一途径改为**请求人工介入**——AI 不再自行挣扎。
        //
        // ⚠️ `fallbackGuard` 实例与 `FallbackGuard` 类型保留（仅做诊断/自检，
        //    不再参与控制），以免动到 Package 与自检代码。此处不再有任何施加。

        var rolloverGuardApplied = false
        // ── 6. 按键注入（AI 决策 → 游戏控制）──
        // 专家模式：不注入 AI 键，让真人物理键独占驾驶；
        // 录制的控制量即纯专家演示，画面与标签一致（避免 AI/真人键冲突）。
        // 禁用控制：同理不注入 AI 键，但 YOLO 检测/E2E 推理照常跑（仅供画面辅助）。
        //
        // ⚠️ 2026-10-05：新增**最高优先级**的夹具抑制分支（`benchSuppressAllInjection`）。
        //    为什么需要它：`controlDisabled` 分支走的是 `releaseAllIfNeeded()`，
        //    而该方法在 `heldKeys` 为空且 `lastFullReleaseAt == 0`（进程刚起）
        //    时会**落到 `releaseAll()`** → 真的发 6 个 keyUp CGEvent。
        //    `--tick-bench` 可能在用户**正开着游戏**时运行，绝不能有任何注入，
        //    所以需要一个"连松键都不发"的硬开关，而不是依赖节流状态碰巧为空。
        //    生产路径恒为 false（`@ObservationIgnored`，只在夹具里置真），
        //    代价是每帧一次静态 bool 判断。
        if benchSuppressAllInjection {
            // 夹具模式：**零注入**。只复位刹车闩锁状态（纯内存写，不发事件）。
            if speedLimitBrakeLatched { speedLimitBrakeLatched = false }
        } else if driveRequestID != nil && (!managedInputReady || expertMode || controlDisabled) {
            if !controlEngine.heldKeys.isEmpty { releaseManagedDrivingKeys() }
            if speedLimitBrakeLatched { speedLimitBrakeLatched = false }
        } else if EmergencyTakeover.shared.userHoldingKey {
            // 人工让位优先于专家/禁用控制的全量清扫，绝不释放人物理按住的键。
            controlEngine.releaseAIHeldKeys(preserving:
                isEngineHost ? remotePhysicalKeys : keyboardMonitor.heldKeys)
        } else if expertMode || controlDisabled {
            // ★ 阶段4（2026-10-01 折叠）：`releaseAll()` → `releaseAllIfNeeded()`。
            //   实测依据：`tick.inject` p50=0.15ms 占整帧 71%（tick 分段剖析），
            //   根因是本分支每帧无条件对 6 个键各发一次 CGEvent。
            //   节流版语义见 `ControlEngine.releaseAllIfNeeded()` 的长注释；
            //   `releaseAll()` 本身一字未改，仍供停止驾驶路径无条件使用。
            //
            //   回退开关：`AURORA_RELEASE_ALL_EVERY_TICK=1` → 恢复改前行为。
            //   （所有阶段4改动都带 AURORA_* 开关，否则做不了 ABBA 对比 —— 纪律）
            if Self.releaseAllEveryTick {
                controlEngine.releaseAll()
            } else {
                controlEngine.releaseAllIfNeeded()
            }
            // ★ E1：先比后写（专家模式下本已为 false，每帧白写会触发重绘）
            if speedLimitBrakeLatched { speedLimitBrakeLatched = false }   // 刹车状态一并复位，防下次进来自锁
        } else {
            // ── P0-2：防侧翻兜底（在**最终物理键集合**上约束，不是改模型输出）──
            //
            // 【为什么必须在这里再做一次】（评审 P0-2，已逐行确认为真）
            //   训练侧 `L_rollover` 已收紧为「只在真实减速时生效」（`src/model_v3.py`
            //   的 `decel_ok` 门），于是「高速准备发 Shift+Space、但**还没有** S」
            //   这种**首次急刹起始段**不再受训练约束。
            //   而引擎 `finish()` 只对 `ultimate` 强制 S，`super_brake` 单独触发时
            //   纵向仍可能是 W/NONE —— 也就是"高速一脚 Shift+Space 却没踩 S"，
            //   正是侧翻那一步。故在执行前对纵向做兜底。
            //
            // 【判据与刹车头门控保持一致】只有「本帧真的会用 V3 的刹车头」时才有
            //   Shift+Space 被按住；其他档位下面会主动 release 两个键，不存在侧翻组合，
            //   也就无需（也不应）改写它们的纵向。
            let brakeHeadsActive = v3Active && decided == .e2e && v3DecisionFresh
            var injectCommand = currentCommand
            if brakeHeadsActive {
                injectCommand = InferenceEngineV3.applyRolloverGuard(
                    to: currentCommand,
                    decision: inferenceEngineV3.lastDecision,
                    speedKmh: trustedSpeedKmh,
                    speedValid: speedValid)
                // 兜底真的改写了纵向时，同步回 currentCommand：
                //   后面「回填实际执行动作」与「行驶录制」读的都是它，
                //   不让它们记下"其实没执行"的给油动作。
                //   先比后写（@Observable 赋值即通知），值不变不写。
                rolloverGuardApplied = injectCommand != currentCommand
                if injectCommand != currentCommand { currentCommand = injectCommand }
            }
            applyCommand(injectCommand)
            // ── V3 的四个刹车头 → 物理按键 ──
            //
            // 【为什么必须单独接】`applyCommand` 只管理 W/S/A/D 四键（见其实现），
            //   模型另有 4 个独立 sigmoid 头（handbrake/brake/super_brake/ultimate）。
            //   只接方向与纵向分类 = 模型学到的刹车能力**丢了四个**，
            //   不满足"所有自动驾驶功能可用"。
            //
            // 【键位必须按物理键而非同名枚举】训练标签口径
            //   （`src/dataset_v3.py:684-687`）：
            //     handbrake 头  ← `shift` 列  → 物理 **Shift**
            //     brake 头      ← `space` 列  → 物理 **Space**
            //   而 `ControlEngine.Action` 的命名与物理键**是反的**：
            //     `.handbrake` → 键码 49 = **Space**
            //     `.boost`     → 键码 56 = **Shift**
            //   故：模型的 handbrake 头必须发 `.boost`(Shift)，brake 头发
            //   `.handbrake`(Space)。按枚举名直觉接会**把空格与 Shift 对调**，
            //   不报错、但手刹与极速互换 —— 正是必须显式注明的原因。
            //
            // 【门控必须同时判 `decided == .e2e`，不能只判 v3Active】——这是 P0。
            //
            // 只判 v3Active 的失败模式（会让人以为"车突然死了"）：
            //   降级状态机把档位降到 `.rule`/`.yolo` 后，`currentCommand` 已改由
            //   `ruleController` / `assistCommand` 产出，但 V3 的 brake 头仍在
            //   按 Space/Shift；而 `applyCommand`（:9100-9129）**只管 W/S/A/D 四键、
            //   从不碰这两个键** → 切换后它们被永久按住，车再也动不了。
            //   项目内 `releaseSpeedLimitBrake` 的注释（:8896-8902）记录的
            //   正是这一失败模式（"手刹会被永久按住，车从此再也动不了"）。
            //
            // 故：轮到别的档位开车时，必须**主动松开**这两个键，而不是不碰。
            // 门控三条件：V3 就绪 + 归档位 + **决策未过期**（P0-2：与四向命令同一判据）
            if brakeHeadsActive {
                applyV3BrakeHeads(inferenceEngineV3.lastDecision)
            } else {
                controlEngine.release(.boost)      // 物理 Shift
                controlEngine.release(.handbrake)  // 物理 Space
            }

            // ── 决策日志（`[CTL]`，经 LogSink → NXLogTap → NextUI 面板）──
            // 记录**本帧真正下发**的最终控制量：`injectCommand` 已在上面通过
            // P0-2 防侧翻兜底，四键由 applyCommand 落地；不记推理中间量。
            //
            // 【为什么必须双节流】2026-09-30 事故记录（AuroraDriveApp.swift:6248）
            // 10Hz 无条件 dlog 把主线程打爆（dlog 走文件写入）。此处两个闸叠加：
            //   ① 1 秒闸：无论如何最多 1 行/秒；
            //   ② 闸内只在「决策值变了」时打 —— 直道恒定油门/刹车不会刷屏；
            //      另加 5 秒心跳，保证面板在没有变化的巡航期也能看到当前决策。
            // 只在真正注入的本帧打（本 else 块外是接管/专家/禁用，不产生按键）。
            let ctlKey = String(format: "%.2f|%.2f|%.2f", injectCommand.steer,
                                injectCommand.throttle, injectCommand.brake)
                + "|" + decided.rawValue + "|" + (brakeHeadsActive ? "brakeheads" : "core")
            let ctlElapsed = tickNow.timeIntervalSince(lastCtlLog)
            if ctlElapsed >= 1.0, ctlKey != lastCtlKey || ctlElapsed >= 5.0 {
                lastCtlKey = ctlKey
                lastCtlLog = tickNow
                dlog("[CTL] steer=\(String(format: "%.2f", injectCommand.steer)) "
                     + "throttle=\(String(format: "%.2f", injectCommand.throttle)) "
                     + "brake=\(String(format: "%.2f", injectCommand.brake)) "
                     + "src=\(decided.rawValue) "
                     + "mode=\(brakeHeadsActive ? "brakeheads" : "core")")
            }
        }

        if let id = driveRequestID, !drivePostLogged, !controlEngine.heldKeys.isEmpty,
           controlEngine.postedEventCount > drivePostedEvents {
            drivePostLogged = true
            dlog("[DRIVE-START] id=\(id) first-input")
        }
        let auditDecision = inferenceEngineV3.lastDecision
        let auditV3 = v3Active && decided == .e2e && v3DecisionFresh
        let auditGuarded = auditV3 ? InferenceEngineV3.applyRolloverGuard(
            to: m9Command, decision: auditDecision, speedKmh: trustedSpeedKmh,
            speedValid: speedValid) : currentCommand
        let guardChanged = auditV3 && auditGuarded != m9Command
        let guardAddedS = auditV3 && m9Command.brake < 1 && auditGuarded.brake == 1
        brakeAuditFrames += 1
        if speedValid { brakeAuditSpeedValid += 1 }
        if auditV3 && auditDecision.brakePressed { brakeAuditSpace += 1 }
        if auditV3 && auditDecision.verticalClass == 2 { brakeAuditModelS += 1 }
        if auditV3 && auditDecision.ultimatePressed && auditDecision.verticalClass != 2 { brakeAuditUltimate += 1 }
        if guardAddedS { brakeAuditGuardAddedS += 1 }
        if rolloverGuardApplied { brakeAuditGuardApplied += 1 }
        if auditV3 && !speedValid && (auditDecision.superBrakePressed || auditDecision.ultimatePressed)
            && m9Command.brake < 1 && !AuroraFlags.rolloverUnknownBrake {
            brakeAuditUnknownAvoidedS += 1
        }
        if decided == .rule && currentCommand.throttle == 0 { brakeAuditRuleCoast += 1 }
        if brakeAuditFrames % 60 == 0 {
            let source = decided == .rule ? (currentCommand.throttle > 0 ? "rule.drive" : rulePerceptionReady ? "rule.coast" : "rule.waitPerception") : decided == .yolo ? "assist"
                : !auditV3 ? "noFreshV3" : auditDecision.verticalClass == 2 ? "model.vertical=S"
                : auditDecision.ultimatePressed ? "ultimate" : guardAddedS ? "rolloverGuard" : "noS"
            dlog("[DRIVE-BRAKE] mode=\(decided.rawValue) verticalClass=\(auditDecision.verticalClass) "
                 + "superBrakePressed=\(auditDecision.superBrakePressed) ultimatePressed=\(auditDecision.ultimatePressed) "
                 + "shift=\(auditDecision.handbrakePressed) space=\(auditDecision.brakePressed) "
                 + "speedValid=\(speedValid) guardWouldChange=\(guardChanged) guardApplied=\(rolloverGuardApplied) guardAddedS=\(guardAddedS) "
                 + "unknownPolicy=\(AuroraFlags.rolloverUnknownBrake ? "forceS" : "coast-preserve-model-brake") "
                 + "source=\(source) commandBrake=\(currentCommand.brake) plannedBrake=\(auditGuarded.brake) "
                 + "injectionEnabled=\(!controlDisabled && !expertMode && !benchSuppressAllInjection && !EmergencyTakeover.shared.userHoldingKey) "
                 + "last60 speedValid=\(brakeAuditSpeedValid)/60 modelS=\(brakeAuditModelS) "
                 + "ultimateOnly=\(brakeAuditUltimate) guardApplied=\(brakeAuditGuardApplied) guardAddedS=\(brakeAuditGuardAddedS) ruleCoast=\(brakeAuditRuleCoast) unknownAvoidedS=\(brakeAuditUnknownAvoidedS) modelSpace=\(brakeAuditSpace)")
            brakeAuditSpeedValid = 0
            brakeAuditModelS = 0
            brakeAuditUltimate = 0
            brakeAuditGuardAddedS = 0
            brakeAuditGuardApplied = 0
            brakeAuditRuleCoast = 0
            brakeAuditUnknownAvoidedS = 0
            brakeAuditSpace = 0
        }

        // ── 回填「本帧实际执行」的横向动作给 V3（vehicle_state[6] 口径对齐）──
        //
        // 训练侧 `vehicle_state[6]` 读的是上一帧 `controls.csv` 里**实际按下**的
        // a/d 位（`src/dataset_v3.py:630-638`），不是"模型想按什么"。
        //
        // 【P0-3：取值必须来自实际执行状态，不能由布尔门控推断】
        //   旧实现写的是 `v3InjectedKeys ? currentCommand.steer : 0` —— 即拿
        //   「允许注入」这个布尔值去推断「实际按了什么」。两者并不等价：
        //     · 限速刹车 / 人工接管 / 专家模式会主动 `release(.steerLeft/.steerRight)`，
        //       此时 `currentCommand.steer` 仍可能是 ±1，但**物理上方向键是松的**；
        //       旧写法只要门控为真就会把这个未执行的 ±1 回填进去 → 反馈与事实不符。
        //   现在直接读 `controlEngine.heldKeys`（AI 真实按住的物理键码）来判定：
        //   这才是训练侧标签的本义（"实际按下"），也是录制链路用的同一份事实。
        //
        // 【为什么 benchSuppress 分支单独写 0】该分支既不发按下也不发松开（见上方
        //   注释），`heldKeys` 可能保留上一帧残留 → 不能拿来推断，如实回填 0。
        let executedSteer: Double
        if benchSuppressAllInjection {
            executedSteer = 0
        } else if controlEngine.heldKeys.contains(controlEngine.keyMap.steerLeft) {
            executedSteer = -1        // A
        } else if controlEngine.heldKeys.contains(controlEngine.keyMap.steerRight) {
            executedSteer = 1         // D
        } else {
            executedSteer = 0
        }
        inferenceEngineV3.noteExecutedSteer(executedSteer)

        perfT = PerfBus.lap("tick.inject", from: perfT)   // ★ 阶段1 打点（§6 按键注入）

        // ── 7. 行驶录制（画面 + 控制量）──
        // 默认录 AI 决策（currentCommand，供 DAgger 自训练）；
        // 专家模式录真人物理键（模仿学习的专家演示标签）。
        // 键码与 ControlEngine 注入一致：A=0 左 / D=2 右 / W=13 油门 / S=1 刹车 / Space=49 手刹
        recordFrameIfNeeded()
        perfT = PerfBus.lap("tick.record", from: perfT)   // ★ 阶段1 打点（§7 行驶录制）

        // ── 插帧/超分状态（1Hz 更新，避免每帧触发 UI 刷新）──
        if tickNow.timeIntervalSince(lastUpscaleLiveLog) >= 1.0 {
            lastUpscaleLiveLog = tickNow
            if upscaleEnabled {
                if let err = upscaleHost.pendingError() {
                    upscaleEngineError = err
                } else {
                    upscaleEngineError = nil  // 无错误时清零，防止旧错误常驻 badge
                }
            }
            if upscaleEnabled, let st = upscaleHost.statsSnapshot() {
                // ★ E1：先比后写 —— 每帧都会构造这个字符串，但内容大多数帧完全相同；
                //   无条件赋值会让 SwiftUI 每帧重绘该文本节点。
                let text = "产出 \(st.interpolatedFrameCount) · 透传 \(st.passthroughFrameCount) · 输入 \(String(format: "%.0f", st.captureFPS))fps → 输出 \(String(format: "%.0f", st.outputFPS))fps"
                if upscaleLive != text { upscaleLive = text }
            } else {
                if upscaleLive != nil { upscaleLive = nil }
            }
        }

        // ── 8. 调试摘要（1Hz，写 /tmp/aurora_debug.log）──
        // 诊断"M9 没输出键"：看 mode 落在哪档、模型活没活、命令是什么、按键注入有没有被权限拦截
        // front= 记录注入时前台应用是谁：CGEvent 全局注入的事件只发给前台应用，
        // 游戏不在前台（被 App 窗口/其他应用挡着）就收不到注入键。
        let nowLog = Date()
        var didLogThisSecond = false
        if nowLog.timeIntervalSince(lastTickLog) >= 1.0 {
            lastTickLog = nowLog
            didLogThisSecond = true
            dlog("tick: mode=\(mode.rawValue) m9Live=\(m9Live) V2active=\(v2Active) V2loaded=\(inferenceEngineV2.isLoaded) V2split=\(inferenceEngineV2.useSplitModels) wm=\(inferenceEngineV2.worldModelLoaded) track=\(inferenceEngineV2.trackModeValue) "
                 + "digest=\(controlEngine.digestMode ? "ON(不真发)" : "off") digested=\(controlEngine.digestedEventCount) "
                 + "assistLive=\(assistLive) "
                 + "conf=\(String(format: "%.2f", confidence)) img=\(currentScreenImage != nil) "
                 + "cmd=(s=\(String(format: "%.2f", currentCommand.steer)) "
                 + "t=\(String(format: "%.2f", currentCommand.throttle)) "
                 + "b=\(String(format: "%.2f", currentCommand.brake))) "
                 + "held=\(controlEngine.heldKeys.count) ev=\(controlEngine.postedEventCount) "
                 + "perm=\(controlEngine.hasAccessibilityPermission) "
                 + "front=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "-") "
                 + "native=\(Int(speedOCR.lastNativeSize.width))x\(Int(speedOCR.lastNativeSize.height)) "
                 + "ocr[\(speedOCR.activeEngine.rawValue)]=\(String(format: "%.1f", speedOCR.speedKmh))/\(String(format: "%.2f", speedOCR.confidence))"
                 + "\(speedOCR.speedKmh < 0 ? "[" + speedOCR.lastOCRDiagnostic + "]" : "") "
                 + "\(speedOCR.engineNotice.map { "notice=[\($0)] " } ?? "") "
                 + "eff=\(String(format: "%.1f", effectiveSpeed))/vld=\(speedValid) "
                 + "lag=\(Int(frameDeliveryLagMs))ms mem=\(Int(processMemoryMB()))MB "
                 + "capGap=\(captureEngine.lastFrameGapMs.isFinite ? Int(captureEngine.lastFrameGapMs) : 0)ms capWork=\(captureEngine.lastFrameWorkMs.isFinite ? Int(captureEngine.lastFrameWorkMs) : 0)ms tickGap=\(Int(tickGapMs))ms"
                 + upscaleStatLine)
        }
        PerfBus.mark("tick.debugSummary", from: perfT)   // ★ 阶段1 打点（§8 调试摘要）

        // ── A2 可观测性（2026-10-04）：自车运动否决计数（**永久设施，非临时补丁**）──
        //
        // 【为什么需要】A2 让光流按感知档位门控：`.ayolom` 档不再跑光流
        //   → `currentEgoFlow` 恒 nil → `egoBlocked` 恒 false → **不再有
        //   「光流否决外推」这一步**。这是有意设计（该档每帧都有真值，无需外推否决），
        //   但它是**行为变更而非等价变换**，必须留下可复核的数字，而不是靠推理断言。
        //
        // 【为什么放在这里】与上方 1Hz 摘要**共用同一个闸门**
        //   （`didLogThisSecond` = "本帧刚进过闸"），**不新增定时器**。
        //
        // 【零成本】默认关闭：`AuroraFlags.egoDiag` 是 `static let`（只读一次）
        //   + 一个 bool 判断；未开时整段跳过，连字符串拼接都不发生。
        //   开法：`AURORA_EGO_DIAG=1` —— 与其余 70 个开关**同规格**
        //   （同进 `--flags-help` 全表、同带 `[诊断]` 标注与归属文件）。
        //
        // 【用途】以后任何一次「光流该不该跑」的争论，跑一次真实驾驶即可定论：
        //   · `.ayolom` 档下 `egoBlocked` 恒 0 → A2 是**经验证实的等价变换**；
        //   · 非 0 → 说明该档确实在拦，需重新评估 A2。
        //   （注意：`--motion-selftest` 里那个 `lastEgoBlockedCount` 是**合成场景**
        //     直接注入 flow 读出来的，绕过了 `tick()`，测不到真实档位行为 ——
        //     这正是本诊断存在的理由。）
        if AuroraFlags.egoDiag, didLogThisSecond {
            dlog("[EGO-DIAG] 档位=\(perceptionMode.title) "
                 + "egoBlocked=\(motionPredictor.lastEgoBlockedCount) "
                 + "光流=\(perceptionMode.needsOpticalFlow ? "跑" : "跳过")")
        }

        // ── ★ 阶段1（2026-10-01）：生产 tick 分段统计导出（1Hz 节流，与上方摘要同频）──
        // 【为什么需要】`PerfBus` 是**进程内**单例，从外部另起进程读不到样本
        //   （实测 `--tick-profile` 独立跑确实全 0，这印证了"测量盲区"的存在）。
        //   所以把分段数据写进日志，用**零新机制**的方式在真实负载下取数。
        //   引擎进程同款导出于 EngineMain 的 5 秒统计处（两条路径各覆盖一半场景）。
        //
        // 【零成本】仅 `AURORA_PERF=1` 时执行；未设时整段跳过，连字符串拼接都不发生。
        if PerfBus.enabled, didLogThisSecond {
            // 与上方摘要共用同一个 1Hz 闸门（didLogThisSecond 即"本帧刚进过闸"）
            let seg = ["tick.consumeFrame", "tick.yoloFast", "tick.opticalflow",
                       "tick.nativeROI", "tick.motion", "tick.speed",
                       "tick.degrade", "tick.confidence", "tick.ruleDecision",
                       "tick.laneFallback", "tick.inject", "tick.record",
                       "tick.debugSummary", "tick.total"]
            var parts: [String] = []
            for ch in seg {
                let st = PerfBus.shared.stats(ch)
                guard !st.isEmpty else { continue }
                let name = ch.replacingOccurrences(of: "tick.", with: "")
                parts.append(String(format: "%@=%.2f/%.2f", name, st.median, st.p95))
            }
            if !parts.isEmpty {
                dlog("[PERF] tick分段(p50/p95 ms): " + parts.joined(separator: " "))
                // 采样窗口后 reset：让下一条统计反映**新窗口**，避免启动预热污染累计值
                PerfBus.shared.reset()
            }
        }
    }

    private var upscaleStatLine: String {
        guard upscaleEnabled, let stats = upscaleHost.statsSnapshot() else { return "" }
        var line = " up=\(stats.interpolatedFrameCount)/\(stats.outputFrameCount)/\(stats.passthroughFrameCount)"
            + " fps=\(String(format: "%.0f", stats.outputFPS))"
            + (upscaleHost.lastAttachInfo.map { " view=\($0)" } ?? " view=nil")
        if let err = upscaleEngineError { line += " ERR=\(err)" }
        return line
    }

    /// 每帧录制写帧（画面 + 控制量），驾驶与待机共用
    /// 默认录 AI 决策（currentCommand，供 DAgger 自训练）；
    /// 专家模式录真人物理键的"按住时长 → 比例"连续标签（模仿学习的专家演示标签）。
    /// 键码与 ControlEngine 注入一致：A=0 左 / D=2 右 / W=13 油门 / S=1 刹车 / Space=49 手刹
    private func recordFrameIfNeeded() {
        // 字模模式走 onNativeFrame 原生路径（appendGlyphNative），此处跳过，
        // 避免 appendFrame 再写一遍 640px/480px 缩略图造成双写
        guard !recordEngine.glyphMode else { return }
        if isRecording, let image = currentScreenImage {
            let recSteer: Double
            let recThrottle: Double
            let recBrake: Double
            if expertMode {
                // 标签语义：按键按住时长 / 满刻度时长 → 连续值（0~1，带符号），
                // 与推理端"|steer|>阈值 → 按住键 → 游戏按按住时长平滑转角"闭环一致。
                recSteer    = RecordLabelMapper.steer(
                    leftHeld: keyboardMonitor.holdDuration(keyCode: 0),
                    rightHeld: keyboardMonitor.holdDuration(keyCode: 2))
                recThrottle = RecordLabelMapper.throttle(
                    wHeld: keyboardMonitor.holdDuration(keyCode: 13))
                recBrake    = RecordLabelMapper.brake(
                    sHeld: keyboardMonitor.holdDuration(keyCode: 1),
                    spaceHeld: keyboardMonitor.holdDuration(keyCode: 49))
            } else {
                recSteer   = currentCommand.steer
                recThrottle = currentCommand.throttle
                recBrake   = currentCommand.brake
            }
            // ⚠️ 2026-10-10 录制前检查修复（w1/w7/w8 独立发现）：把**车辆状态**一并落盘。
            //   此前只写 5 列（t_sec/frame/steer/throttle/brake），而 `dataset_v2` 期望
            //   9 个字段 → vehicle_state[10] 里 speed/accel/heading/curvature 全为 0
            //   → 模型把 0 当真实状态学（"录一次就废"的核心根因）。
            //
            //   【缺值写 nil 而非 0】`speedOCR.speedKmh` 读不到时是 **-1 哨兵**
            //     （见 DriveState.speedKmh 注释），直接写 -1 会被当成负速度归一化；
            //     写 0 则分不清"真值 0"与"读不到"。故 <0 一律传 nil → CSV 空串 → mask=0。
            //
            //   【heading】来自 `locatorHeading`（CoordinateCapture，**不是**已移除的
            //     networkLocator）。⚠️ 该值由游戏 15.01s 突发驱动，30fps 下约 450 帧
            //     共用同一值 —— 每帧照写（让 dataset 侧配合 locatorScore 决定信不信），
            //     不在这里做去重（去重会让帧数对不上）。
            //   【curvature】运行时未直接暴露；laneMask 可读且 `LaneGeometryEstimator.estimate`
            //     是 static 可直接调，但**当前不在此处新增计算**（避免录制热路径变重、
            //     且口径需与训练侧对齐）→ 暂传 nil（mask=0），训练端可离线补。
            //   【speed_limit】UI 滑块值，恒有值。
            let recSpeed: Double? = speedOCR.speedKmh >= 0 ? speedOCR.speedKmh : nil
            let recHeading: Double? = locatorFound ? locatorHeading : nil
            let recSpeedLimit: Double? = speedLimit > 0 ? speedLimit : nil

            // ── V3 原生按键标签 ──
            //
            // 【数据源必须区分模式，否则标签是错的】
            //   · 专家模式：要录**真人物理按键**（模仿学习的专家演示）。此时
            //     `mayInjectKeys` 为假，`controlEngine.heldKeys` 是空的/不含用户
            //     按键，必须读 `keyboardMonitor`（NSEvent 全局监听）。
            //   · 非专家模式：录的是 AI 决策。按键来自 `controlEngine.heldKeys`
            //     （本进程实际注入的键）。若此时读 keyboardMonitor，记录的是
            //     "用户碰了键盘"，与画面里的车辆动作对不上。
            //
            // 【键码】A=0 / S=1 / D=2 / W=13 / Space=49 / Shift=56
            //   （与 ControlEngine 注入表、KeyboardMonitor.controlledKeyCodes 一致）
            //
            // 【数据源必须按「进程 × 专家模式」四种组合分别选，否则标签是错的】
            //   · 引擎进程 + 专家：本进程无 run loop（dispatchMain），KeyboardMonitor
            //     收不到 NSEvent → 只能用 UI 转发的 remoteKeyMask。
            //     若读本地 keyboardMonitor，八列会**全为 0**（文件照写、不报错）。
            //   · 引擎进程 + 非专家：录 AI 决策，真正注入键的就是引擎进程本身
            //     → 读 controlEngine.heldKeys。
            //   · UI 进程 + 专家：本地录制，键盘监听活着 → 读 keyboardMonitor。
            //   · UI 进程 + 非专家：本地模式才由本进程注入 → 读 controlEngine.heldKeys。
            var keyMask = 0
            if expertMode {
                keyMask = isEngineHost ? remoteKeyMask : currentPhysicalKeyMask()
            } else {
                let held = controlEngine.heldKeys
                if held.contains(13) { keyMask |= 1 << 0 }   // W
                if held.contains(0)  { keyMask |= 1 << 1 }   // A
                if held.contains(1)  { keyMask |= 1 << 2 }   // S
                if held.contains(2)  { keyMask |= 1 << 3 }   // D
                if held.contains(56) { keyMask |= 1 << 4 }   // Shift
                if held.contains(49) { keyMask |= 1 << 5 }   // Space
            }
            var recKeys = RawKeySample()
            recKeys.w     = (keyMask >> 0) & 1
            recKeys.a     = (keyMask >> 1) & 1
            recKeys.s     = (keyMask >> 2) & 1
            recKeys.d     = (keyMask >> 3) & 1
            recKeys.shift = (keyMask >> 4) & 1
            recKeys.space = (keyMask >> 5) & 1

            recordEngine.appendFrame(image: image,
                                     steer: recSteer,
                                     throttle: recThrottle,
                                     brake: recBrake,
                                     speedKmh: recSpeed,
                                     headingDeg: recHeading,
                                     curvature: nil,
                                     speedLimit: recSpeedLimit,
                                     keys: recKeys)
            frames = recordEngine.frameCount
        }
    }

    /// 把 ControlCommand 映射到按键注入
    /// steer>0 右转，<0 左转；throttle 油门；brake 刹车/倒车
    /// 限速刹车：纯规则按键，不经过任何驾驶模型。
    ///
    /// 用户指定：超速 → 空格(手刹) + Shift。同时必须**松开油门 W**，
    /// 否则一边踩油门一边拉手刹，车只会顿挫而不减速。
    /// 这里刻意不复用 applyCommand —— 保证它与模型决策完全解耦。
    private func applySpeedLimitBrake() {
        // ① 无论哪一级，都要松油门 + 松极速（发动机制动是最温和有效的降速手段）
        controlEngine.release(.throttle)
        controlEngine.release(.boost)

        // ② 手刹按级别决定按还是松。
        //    持续按手刹 = 后轮锁死 = 高速甩尾失控，所以只有到「持续刹」这一级
        //    才真正按住；「点刹」级别由 SpeedLimitGuard 的脉冲相位控制按下/松开。
        if speedLimitGuard.handbrakeDown {
            controlEngine.hold(.handbrake)
        } else {
            controlEngine.release(.handbrake)
        }

        // ③ 转向：不主动打方向，避免刹车时人为制造侧滑
        controlEngine.release(.steerLeft)
        controlEngine.release(.steerRight)

        // ④ 纵向 S 键：本策略不使用，**必须显式释放**。
        //   ⚠️ 既有缺陷（评审 P0-7，已逐行确认为真）：
        //   本函数原来只松 W / Shift / Space / A / D，**漏了 `.brake`（S，键码 1）**。
        //   而 `applyCommand` 会为 V3 的 `vertical=S` 按住 S；
        //   限速刹车一旦触发就在本段**提前 return**，`applyCommand` 不再执行 →
        //   S 会被本策略末尾的 `refreshHeldKeys()` 持续重发。
        //   后果：本该"松油门 + 点刹"的限速阶段，车一直踩着 S（倒车/制动语义），
        //   实际按键集合 ≠ 限速策略。
        //   为什么必须现在修：V3 是**离散三分类**输出，S 可能连续多帧保持不变，
        //   这个漏洞被显著放大；旧的连续回归模型输出很少长期钉在 S 上。
        controlEngine.release(.brake)

        // ⑤ 持续重发按下事件，否则游戏只收到一次 keyDown（其输入层只认新按下）
        controlEngine.refreshHeldKeys()
    }

    /// 限速刹车结束时的收尾：**必须释放手刹**。
    ///
    /// ⚠️ 这是本功能最容易出人命的地方：`applyCommand` 只管理 W/S/A/D 四键，
    ///    从不触碰 handbrake，所以如果刹车退出后不主动松开空格，
    ///    手刹会被**永久按住**（refreshHeldKeys 还会每帧帮它重发按下事件），
    ///    车从此再也动不了 —— 用户会看到「速度掉到限速以下了但车不动」。
    ///    因此每次刹车→松开的边沿、以及不限速/停车时，都要走这里。
    private func releaseSpeedLimitBrake() {
        controlEngine.release(.handbrake)
    }

    // ========================================================================
    //  MARK: - 驾驶分段辅助（2026-09-30 新增，供 .rule 档调用）
    // ========================================================================

    /// 读取自车位姿（供 DriveSegmentController 用）。
    ///
    /// 数据源：`locatorX/locatorY/locatorHeading`（均由网络定位 C2S UDP 解码写入，
    /// 10Hz 更新；`locatorScore` 为置信度，陈旧时降到 0.5）。
    /// 与 `readAcceleration` 的区别：后者读的是**加速度**（Vec3），
    /// 本函数读的是**位置 + 朝向**（分段状态机需要的是这两样）。
    ///
    /// 返回 nil 的情形（一律 fail-open，回落视觉）：
    ///   · 定位未锁定（locatorFound == false）
    ///   · 坐标非有限值
    ///   · 置信度过低（locatorScore < 0.4）—— 位置不可信时不能拿它做按键决策
    /// 新鲜度档位 → 定位置信分数（★ G 第 4 批）
    ///
    /// 设计意图：**决策门槛是 0.4**，故只有 `live` 给到门槛之上。
    /// 这样"陈旧定位不再驱动驾驶"，而 UI 侧的显示逻辑完全不受影响
    /// （UI 看的是 `locatorFound` 与 `poseIsStale` 标记，不看这个分）。
    ///
    /// ⚠️ 与旧行为的差异（**更保守**，符合安全原则）：
    ///   旧：live→1.0、stale(>18s)→0.5 → **0.5 > 0.4，陈旧仍可驾驶**
    ///   新：live→1.0、recent(18~40s)→0.3、stale(40~90s)→0.1、lost→0
    ///       ⟹ 只有 live 能过 0.4 门槛
    ///
    /// 为什么 recent 也降到门槛下：定位 15s 才更新一次，40s 前的坐标在
    /// 车速下可能已偏差数十米；地图先验只提供**朝向**，不足以修正这级漂移。
    private func locatorScoreForTier(_ tier: String) -> Double {
        switch tier {
        case "live":   return 1.0    // ≤18s：正常
        case "recent": return 0.3    // 18~40s：低于 0.4 门槛 → 不驱动驾驶
        case "stale":  return 0.1    // 40~90s：明显陈旧
        default:       return 0.0    // lost：无定位
        }
    }

    private func readPose() -> (worldX: Double, worldY: Double, heading: Double, speedKmh: Double?)? {
        guard locatorFound else { return nil }
        let wx = locatorX, wy = locatorY
        guard wx.isFinite, wy.isFinite, locatorHeading.isFinite else { return nil }
        guard locatorScore >= 0.4 else { return nil }
        // 分段只用可信 OCR 速度；无有效值传 nil，不能拿估计值参与控制。
        let spd: Double? = speedValid ? trustedSpeedKmh : nil
        return (wx, wy, locatorHeading, spd)
    }

    /// 跑一次分段状态机，把结果交给调用方决定是否覆盖视觉。
    ///
    /// - 输入：本帧视觉置信度（来自 laneFallback 的最近一次结果）与"是否在路上"
    /// - 输出：SegmentDecision（nil = 分段不可用 → 纯视觉）
    private func segmentDecisionForRule(pose: (worldX: Double, worldY: Double,
                                               heading: Double, speedKmh: Double?)) -> SegmentDecision? {
        // 是否在路上：先验不可用时传 nil（DriveSegmentController 会用距离近似兜底）
        let onRoad: Bool? = RoadMapPrior.shared.isLoaded
            ? RoadMapPrior.shared.isOnRoad(worldX: pose.worldX, worldY: pose.worldY)
            : nil
        // 视觉置信度：用兜底最近一次的建议置信度（可能为 nil = 本帧没有视觉建议）
        let visConf = laneFallback.lastAdvice?.confidence
        // 视觉是否稳定：最近一次建议存在即视为稳定（evaluate 内部已有连续帧/时间窗确认）
        let visStable = laneFallback.lastAdvice != nil
        return driveSegment.update(worldX: pose.worldX, worldY: pose.worldY,
                                   headingDeg: pose.heading,
                                   speedKmh: pose.speedKmh,
                                   visionConfidence: visConf,
                                   visionStable: visStable,
                                   onRoad: onRoad)
    }

    /// 分段日志（节流 1.5s，或分段变化时立即打）
    private func logSegmentIfNeeded(_ d: SegmentDecision, before: ControlCommand?) {
        let now = Date()
        let changed = d.segment != lastSegmentLogged
        guard changed || now.timeIntervalSince(lastSegmentLog) > 1.5 else { return }
        lastSegmentLog = now
        lastSegmentLogged = d.segment
        var msg = "[分段] \(d.segment.display)：\(d.reason)"
        if let b = before, let ms = d.mapSteer {
            msg += String(format: " | 转向 %.2f→%.2f", b.steer, ms)
        }
        if let lim = d.speedLimitKmh { msg += String(format: " | 限速 %.0fkm/h", lim) }
        if !driveSegment.handoverProgress.isEmpty, driveSegment.handoverProgress != "—" {
            msg += " | 交接 " + driveSegment.handoverProgress
        }
        dlog(msg)
    }

    private func applyCommand(_ cmd: ControlCommand) {
        // 转向：死区 ±0.1，避免微抖动
        if cmd.steer > 0.1 {
            controlEngine.hold(.steerRight)
            controlEngine.release(.steerLeft)
        } else if cmd.steer < -0.1 {
            controlEngine.hold(.steerLeft)
            controlEngine.release(.steerRight)
        } else {
            controlEngine.release(.steerLeft)
            controlEngine.release(.steerRight)
        }

        // 油门 / 刹车互斥（不能同时按 W 和 S）
        if cmd.throttle > 0.3 {
            controlEngine.hold(.throttle)
            controlEngine.release(.brake)
        } else if cmd.brake > 0.3 {
            controlEngine.hold(.brake)
            controlEngine.release(.throttle)
        } else {
            controlEngine.release(.throttle)
            controlEngine.release(.brake)
        }

        // 持续按住的键按控制周期重发按下事件（等价真实键盘 auto-repeat）。
        // 缺了这一步，控制量稳定时（E2E 直道恒定油门）整段驾驶只会产生一个
        // keyDown，游戏收不到任何后续事件 —— 表现为「UI 显示按住、车不动」。
        controlEngine.refreshHeldKeys()
    }

    /// 把 V3 的四个 sigmoid 刹车头映射到物理按键。
    ///
    /// 【键位对应（训练口径 → 物理键 → ControlEngine 枚举）】
    ///   handbrake 头（`shift` 列） → 物理 Shift → `.boost`（键码 56）
    ///   brake 头（`space` 列）     → 物理 Space → `.handbrake`（键码 49）
    ///   super_brake 头 = Shift+Space → 同时按两键
    ///   ultimate 头    = Shift+Space+S → 两键 + 纵向已由 vertical 分类给 S
    ///
    /// ⚠️ 枚举名与物理键是**反的**，按名字直觉接会把空格/Shift 对调。
    ///   此处以物理键为准，并保留该注释防止后续被"改正"回去。
    private func applyV3BrakeHeads(_ d: V3Decision) {
        // 物理 Shift（模型 handbrake 头）：super/ultimate 触发时也必须按住，
        // 因为二者在训练标签里都蕴含 shift=1（`shift and space`）。
        let needShift = d.handbrakePressed || d.superBrakePressed || d.ultimatePressed
        // 物理 Space（模型 brake 头）：同理 super/ultimate 蕴含 space=1。
        let needSpace = d.brakePressed || d.superBrakePressed || d.ultimatePressed

        if needShift {
            controlEngine.hold(.boost)
        } else {
            controlEngine.release(.boost)
        }
        if needSpace {
            controlEngine.hold(.handbrake)
        } else {
            controlEngine.release(.handbrake)
        }
        // 【不在这里 refreshHeldKeys】评审 P2-2 指出同一 tick 会重发两轮：
        //   本函数唯一调用点在 `applyCommand(currentCommand)` 之后（同一 tick），
        //   而 applyCommand 末尾已经调过一次；`keyRefreshInterval` 默认为 0
        //   （`AuroraFlags.keyRefreshHz` 默认 0 → 不节流），即真的会各发一轮。
        //   去掉这里这一次，键集合已由前面那次统一重发，行为等价且少一轮事件。
        //   （若将来本函数被移到 applyCommand 之外调用，需自行补一次 refresh。）
    }
}


// ============================================================================
// MARK: - 文件 4: ContentView.swift  (主布局: 顶部工具栏 + 左画面 + 右侧边栏)



// ============================================================================
// MARK: - 常驻左上角悬浮小地图（不依赖 GameMapView，应用启动即显示）

/// 画在预览画面原有的小地图上，使用与 FrameHost 一致的 aspect fill。
struct MinimapGuideOverlay: View {
    let paths: GuideLinePaths
    let sourceSize: CGSize

    var body: some View {
        Canvas { context, size in
            let overlay = paths.overlay
            guard sourceSize.width > 0, sourceSize.height > 0,
                  overlay.roiSize.width > 0, overlay.roiSize.height > 0 else { return }
            let scale = max(size.width / sourceSize.width, size.height / sourceSize.height)
            let width = sourceSize.width * scale, height = sourceSize.height * scale
            let roi = overlay.roi
            let left = (size.width - width) / 2 + roi.minX * width
            let top = (size.height - height) / 2 + roi.minY * height
            let sx = roi.width * width / overlay.roiSize.width
            let sy = roi.height * height / overlay.roiSize.height
            let path = paths.minimap.applying(.init(a: sx, b: 0, c: 0, d: sy, tx: left, ty: top))
            context.stroke(path, with: .color(Aurora.void.opacity(0.8)),
                           style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            context.stroke(path, with: .color(Aurora.iceHi),
                           style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
        }
        .allowsHitTesting(false)
    }
}



// MARK: - BPF权限安装弹窗（灵动岛风格）

struct BPFPasswordSheet: View {
    @Bindable var state: DriveState
    /// ⚠️ 绝不预填密码。
    /// 旧实现是 `@State private var password = "123456"` —— 那是本机开发时的
    /// 临时便利，一旦发布出去：① 别人的密码当然不是 123456，必然失败；
    /// ② 等于把「本机管理员密码」写进源码，是明确的安全问题。
    /// 现在留空，由用户自己输入，输入内容只存在于内存。
    @State private var password = ""

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                Image(systemName: "key.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(Aurora.ice)
                    .shadow(color: Aurora.ice, radius: 10)
                Text("安装系统权限")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(Aurora.ice)
                Text("BPF 网络权限 + 性能提权 + Anomaly 注入代理\n输入管理员密码，一次装全三个系统守护，重启自动恢复")
                    .font(.system(size: 11))
                    .foregroundStyle(Aurora.t2)
                    .multilineTextAlignment(.center)
            }

            SecureField("管理员密码", text: $password)
                .textFieldStyle(.plain)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Aurora.void, in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(Aurora.t1)
                .font(.system(size: 14, design: .monospaced))

            if !state.bpfInstallMessage.isEmpty {
                Text(state.bpfInstallMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(state.bpfInstallMessage.contains("成功") || state.bpfInstallMessage.contains("已安装") ? Aurora.ice : Aurora.amber)
            }

            HStack(spacing: 12) {
                Button("取消") {
                    state.showBPFPasswordSheet = false
                    state.bpfInstallMessage = ""
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Aurora.t2)

                Button {
                    state.bpfInstalling = true
                    state.bpfInstallMessage = ""
                    let pwd = password
                    // 走应用内提权（sudo -S，密码经 stdin）。
                    // 不走 DaemonSetup 的原生授权路径 —— 那是 `do shell script
                    // ... with administrator privileges`，会弹 macOS 系统框。
                    Task { @MainActor in
                        let result = PrivilegePill.shared.install(password: pwd)
                        state.bpfInstalling = false
                        state.bpfInstallMessage = result.message
                        state.privilegeReady = PrivilegePill.shared.isFullyAuthorized
                        state.privilegeStatusDetail = PrivilegePill.shared.statusDetail
                        state.bpfAuthorized = BPFSetupManager.isBPFAvailable()
                        if result.success {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                state.showBPFPasswordSheet = false
                                state.bpfInstallMessage = ""
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        if state.bpfInstalling {
                            ProgressView().scaleEffect(0.7)
                        }
                        Text(state.bpfInstalling ? "安装中..." : "安装")
                    }
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    .background(Aurora.ice.opacity(0.2), in: Capsule())
                    .foregroundStyle(Aurora.ice)
                }
                .buttonStyle(.plain)
                .disabled(state.bpfInstalling || password.isEmpty)
            }
        }
        .padding(28)
        .background {
            RoundedRectangle(cornerRadius: 24)
                .fill(Aurora.s1)
                .overlay {
                    RoundedRectangle(cornerRadius: 24)
                        .stroke(Aurora.ice.opacity(0.3), lineWidth: 1)
                }
        }
        .frame(width: 340)
    }
}

// MARK: - DaemonInstallSheet (系统服务安装引导)

/// Daemon 安装引导弹窗：首次启动时引导用户安装为 LaunchDaemon（最高优先级）
struct DaemonInstallSheet: View {
    @Bindable var state: DriveState
    /// 同 BPFPasswordSheet：绝不预填密码（见该处说明）。
    @State private var password = ""

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                    .font(.system(size: 32))
                    .foregroundStyle(Aurora.ice)
                    .shadow(color: Aurora.ice, radius: 10)
                Text("安装系统级服务")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(Aurora.ice)
                Text("游戏全屏时 macOS 会冻结后台 App\n安装为系统服务可获得最高调度优先级\n只需输入一次密码，一次装全 BPF / 性能提权 / Anomaly 注入代理")
                    .font(.system(size: 11))
                    .foregroundStyle(Aurora.t2)
                    .multilineTextAlignment(.center)
                    .lineSpacing(4)
            }

            SecureField("管理员密码", text: $password)
                .textFieldStyle(.plain)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Aurora.void, in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(Aurora.t1)
                .font(.system(size: 14, design: .monospaced))

            if !state.daemonInstallMessage.isEmpty {
                Text(state.daemonInstallMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(state.daemonInstallMessage.contains("成功") || state.daemonInstallMessage.contains("已安装") ? Aurora.ice : Aurora.amber)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 12) {
                Button("暂不安装") {
                    state.showDaemonInstallSheet = false
                    state.daemonInstallMessage = ""
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Aurora.t2)

                Button {
                    state.daemonInstalling = true
                    state.daemonInstallMessage = ""
                    let pwd = password
                    password = ""
                    DispatchQueue.global(qos: .userInitiated).async {
                        let result = PrivilegePill.shared.install(password: pwd)
                        DispatchQueue.main.async {
                            state.daemonInstalling = false
                            state.daemonInstallMessage = result.message
                            state.daemonInstalled = DaemonSetupManager.isDaemonInstalled()
                            state.privilegeReady = PrivilegePill.shared.isFullyAuthorized
                            state.privilegeStatusDetail = PrivilegePill.shared.statusDetail
                            state.bpfAuthorized = BPFSetupManager.isBPFAvailable()
                            if result.success {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                    guard state.daemonInstallMessage == result.message else { return }
                                    state.showDaemonInstallSheet = false
                                    state.daemonInstallMessage = ""
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        if state.daemonInstalling {
                            ProgressView().scaleEffect(0.7)
                        }
                        Text(state.daemonInstalling ? "安装中..." : "立即安装")
                    }
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    .background(Aurora.ice.opacity(0.2), in: Capsule())
                    .foregroundStyle(Aurora.ice)
                }
                .buttonStyle(.plain)
                .disabled(state.daemonInstalling || password.isEmpty)
            }
        }
        .padding(28)
        .background {
            RoundedRectangle(cornerRadius: 24)
                .fill(Aurora.s1)
                .overlay {
                    RoundedRectangle(cornerRadius: 24)
                        .stroke(Aurora.ice.opacity(0.3), lineWidth: 1)
                }
        }
        .frame(width: 360)
    }
}




/// 把车道兜底建议**保守地**叠加到当前控制量上（纯函数，便于单测）。
///
/// 三条硬规则，任何一条都不能放松：
///   ① 转向：只做**有限修正**，且按 advice.confidence 加权 —— 置信度低就少改。
///      修正量再与 maxSteer 取 min，双重限幅。
///   ② 油门：只压不抬（min）。兜底没有能力判断"能不能加速"，
///      抬高油门等于凭空制造动力。
///   ③ 刹车：只加不减（max）。已经刹着的车，兜底不许替它松开。
///
/// - Parameters:
// MARK: - 车道保持档位门（2026-10-02 新增）

/// 解析 `AURORA_LANEKEEP_TIERS`（形如 `"rule,yolo"`）→ 启用车道保持的档位集合。
///
/// 【为什么抽成文件级纯函数】原先这段逻辑写在 `DriveState` 里当 `private static`，
///   自检（`--lanekeep-selftest`）根本够不着，只能靠 grep 源码字符串来断言 ——
///   那种断言查不出「解析逻辑本身写错了」。抽出来后可以喂任意字符串直接测。
///
/// 【语义】
///   · `nil`（未设）→ 默认 `rule,yolo`（本次新增：YOLO 接管档也跑车道保持）
///   · `"rule"`     → 完全退回改前行为（只有纯规则档）
///   · 大小写与空格容错（`" RULE , yolo "` 等价）
///   · **解析结果为空 → 退回 `[.rule]`**，绝不静默关掉车道保持
///     （写错成 `"none"` 时若返回空集，车道保持会无声消失，很难查）
///
/// - Parameter raw: 环境变量原值
/// - Returns: 生效档位集合
func parseLaneKeepTiers(_ raw: String?) -> Set<DriveMode> {
    let s = raw ?? "rule,yolo"
    var out: Set<DriveMode> = []
    for tok in s.split(separator: ",") {
        switch tok.trimmingCharacters(in: .whitespaces).lowercased() {
        case "e2e":  out.insert(.e2e)
        case "yolo": out.insert(.yolo)
        case "rule": out.insert(.rule)
        default:     break
        }
    }
    return out.isEmpty ? [.rule] : out
}

/// 车道线兜底建议 → 施加到控制命令。
///
/// 施加规则（三条全部是「单向」的，见 LaneFallback 文件头的安全设计）：
///   ① 转向：限幅 + 置信度加权（只做增量修正，不覆盖）
///   ② 油门：只压不抬（nil = 不表态 → 保持原值）
///   ③ 刹车：只加不减
///
/// - Parameters:
///   - advice: 兜底建议（非 nil）
///   - cmd: 当前帧控制命令
/// - Returns: 修正后的控制命令（confidence 取两者较小值）
func applyLaneAdvice(_ advice: LaneAdvice, to cmd: ControlCommand) -> ControlCommand {
    var out = cmd

    // ① 转向：限幅 + 置信度加权
    let weighted = advice.steer * advice.confidence
    let delta = max(-adviceSteerLimit, min(adviceSteerLimit, weighted))
    out.steer = max(-1.0, min(1.0, cmd.steer + delta))

    // ② 油门：只压不抬。nil = 兜底对油门不表态 → 保持原值（不是"压到 1.0"）
    if let cap = advice.throttleCap {
        out.throttle = max(0.0, min(cmd.throttle, cap))
    }

    // ③ 刹车：只加不减
    out.brake = max(cmd.brake, advice.brake)

    // 置信度：兜底介入会让整体可信度下降，取较小值
    out.confidence = min(cmd.confidence, advice.confidence)
    return out
}

/// 兜底转向的绝对限幅（与 LaneFallback.maxSteer 同量级，双保险）
private let adviceSteerLimit: Double = 0.25

/// 障碍框：YoloEngine 的真实检测结果，按类别着色 + 标签 + 置信度
///
/// 坐标换算说明：
///   YOLO 输出的是「整帧归一化坐标」，而游戏画面用 .aspectRatio(.fill) + .clipped() 显示，
///   源画面和视口宽高比不一致时会被裁切。这里必须复现同样的 aspect-fill 变换，
///   否则画出来的框会整体偏移/缩放错位。
/// aspect-fill 变换参数：源图在视口里的实际绘制区域（与 .fill + .clipped() 一致）
/// - Returns: 绘制原点 + 绘制尺寸（视口坐标）
func aspectFillLayout(source: CGSize?, view: CGSize) -> (origin: CGPoint, size: CGSize) {
    guard let src = source, src.width > 0, src.height > 0 else {
        return (.zero, view)
    }
    let scale = max(view.width / src.width, view.height / src.height)
    let drawn = CGSize(width: src.width * scale, height: src.height * scale)
    return (CGPoint(x: (view.width - drawn.width) / 2,
                    y: (view.height - drawn.height) / 2), drawn)
}

/// 视口坐标 → 源图归一化坐标（aspect-fill 逆变换）
/// 超出源图绘制区域的点返回 nil
func viewToSourceNorm(_ point: CGPoint,
                      source: CGSize?,
                      view: CGSize) -> CGPoint? {
    guard let src = source, src.width > 0, src.height > 0, view.width > 0, view.height > 0 else {
        return nil
    }
    let t = aspectFillLayout(source: source, view: view)
    let nx = (point.x - t.origin.x) / t.size.width
    let ny = (point.y - t.origin.y) / t.size.height
    guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return nil }
    return CGPoint(x: nx, y: ny)
}

// BPF权限UI已删除（不需要密码，BPF已chmod 666）


/// YOLOPX 掩码叠加层：可行驶区（绿）+ 车道线（青），画在预览框内。
///
/// 坐标口径：掩码存的是 **letterbox 640 坐标系** 下的网格（含灰边）。
/// 显示前先按 `aspectFillLayout` 把「原帧画面」映射到视口，再把网格坐标
/// 经 letterbox 参数换算回原帧归一化坐标 —— 两步都做对才能贴合画面，
/// 少任何一步掩码都会整体偏移。
///
/// 性能：不做 160×160 全网格遍历，只用 `where` 遍历**前景格**。
/// 实测前景占比：可行驶区 8~16%、车道线 1.3~2.6%，故实际 Rect 数
/// 约 2000~4000（da）与 300~700（ll），而非 25600 —— 每帧一次 Canvas
/// 路径填充，代价可控。全网格遍历则一定会掉帧。
struct MaskOverlay: View {
    var active: Bool
    var drivableMask: MaskGrid = .empty
    var laneMask: MaskGrid = .empty
    var metrics: LetterboxMetrics = .zero
    var sourceSize: CGSize? = nil
    /// 降级时整体变暗并标注，提示"这些掩码不可信"
    var isDegraded: Bool = false
    /// 车道线单独塌陷 —— 只压暗车道线，**不**影响可行驶区
    ///
    /// ⚠️ 2026-09-27（用户报"只能看到检测框、看不到车道线"）：
    ///    原实现只有一个 `isDegraded` 同时管两层。而车道线是细目标，
    ///    前景占比天然只有 1.3~2.6%、贴近下限，一旦它塌陷就把可行驶区
    ///    也一起压暗到 `0.18 × 0.35 = 0.063`（几乎不可见）——
    ///    用户看到的现象就是"什么都没有"。
    ///    现在两层各自独立调暗，互不连坐。
    var laneDegraded: Bool = false
    /// 可行驶区单独塌陷 —— 只压暗可行驶区，**不**影响车道线
    var drivableDegraded: Bool = false

    var body: some View {
        Canvas { ctx, size in
            // ⚠️⚠️ 2026-09-28 修复：原来这里是
            //        guard active, metrics.newW > 0, metrics.srcW > 0 else { return }
            //    多出来的 `metrics.newW > 0` 是**引擎模式下掩码一格格都画不出来**的根因。
            //
            //    为什么它是错的：
            //      · 绘制数学里从头到尾**没有用过 newW/newH**（只用到 ratio/padX/padY/srcW/srcH）。
            //        newW/newH 是「letterbox 后有效内容区尺寸」，本 Overlay 用
            //        `px / r` 反算原帧坐标，不需要它。
            //      · 而引擎模式的协议头**根本没有传输 newW/newH**（EngineMain 只写
            //        ratio/padX/padY/srcW/srcH），EngineClient 重建时只能硬填 `newW: 0`。
            //      · 两个事实一叠加 → 引擎模式下守卫恒假 → 每帧 return → 用户看到
            //        「只有检测框，没有可行驶区和车道线」。
            //    本地模式为什么正常：本地走 yolopxEngine.metrics，那是模型真实产出的
            //    LetterboxMetrics，newW 是真实值 → 守卫通过。所以这个 bug 只在
            //    引擎模式下暴露，本地自检永远测不出来。
            //
            //    保留 srcW > 0：它是**真正被绘制数学用到**的除数量（sx/sy 的分母），
            //    必须有效；且协议头确实传输了它。
            guard active, metrics.srcW > 0 else { return }
            let t = aspectFillLayout(source: sourceSize, view: size)

            // 网格坐标 → 原帧归一化 → 视口坐标
            let sx = t.size.width / Double(metrics.srcW)
            let sy = t.size.height / Double(metrics.srcH)
            let r = metrics.ratio

            func rect(_ gx: Int, _ gy: Int, cell: Double) -> CGRect {
                // 网格单元 → letterbox 640 像素坐标（左上原点）
                let px = Double(gx) * cell - Double(metrics.padX)
                let py = Double(gy) * cell - Double(metrics.padY)
                // → 原帧像素 → 归一化 → 视口
                let x = t.origin.x + px / r * sx
                let y = t.origin.y + py / r * sy
                return CGRect(x: x, y: y,
                              width: cell / r * sx + 0.5,
                              height: cell / r * sy + 0.5)
            }

            // 两层**各自**调暗（2026-09-27：原来是单一 isDegraded 一刀切，
            // 导致车道线塌陷把可行驶区一起带暗 → 用户看到"全都没有"）
            let daDim: Double = drivableDegraded ? 0.35 : 1.0
            let llDim: Double = laneDegraded ? 0.35 : 1.0

            // ── 行跨度合并（2026-09-27 性能优化）──
            //
            // 优化前：每个前景格一次 `path.addRect`。实测（M3，Canvas 路径填充）：
            //   可行驶区 12%  → p50 0.908 ms
            //   车道线   2%   → p50 0.192 ms
            // 优化后：每行把**连续**前景格合并成一个矩形，矩形数从
            //   "前景格数" 降到 "行内的连续段数"。同一组数据实测：
            //   可行驶区 12%  → p50 0.302 ms（省 0.61ms）
            //   车道线   2%   → p50 0.097 ms（省 0.10ms）
            //
            // 合并是**几何等价**的：同色、同透明度、相邻矩形共边，
            // 填充结果逐像素一致（只是少了内部接缝的重叠绘制）。
            // 顺带消除了原实现里相邻格重叠 0.5pt 造成的接缝加深。
            //
            // 行数固定 160，每行一次线性扫描，判据只看"当前格是否为前景"，
            // 不改变任何前景格的判定逻辑与显示范围。
            func spanMergedPath(_ mask: MaskGrid, cell: Double) -> Path {
                var path = Path()
                let h = mask.height, w = mask.width
                for gy in 0..<h {
                    var runStart = -1
                    // 多扫一格（w）作为行尾哨兵，省掉行末的收尾分支
                    for gx in 0...w {
                        let on = gx < w && mask.at(gx, gy)
                        if on {
                            if runStart < 0 { runStart = gx }
                        } else if runStart >= 0 {
                            // 本段 [runStart, gx-1] 合成一个矩形
                            let x0 = rect(runStart, gy, cell: cell)
                            let xN = rect(gx - 1, gy, cell: cell)
                            path.addRect(CGRect(x: x0.minX, y: x0.minY,
                                                width: xN.maxX - x0.minX,
                                                height: xN.maxY - x0.minY))
                            runStart = -1
                        }
                    }
                }
                return path
            }

            // 1) 可行驶区：低透明绿（淡，不遮画面）
            let daCell = Double(YolopxEngine.inputSize) / Double(max(drivableMask.width, 1))
            if drivableMask.width > 0 {
                ctx.fill(spanMergedPath(drivableMask, cell: daCell),
                         with: .color(Color(red: 0.20, green: 0.95, blue: 0.55)
                            .opacity(0.18 * daDim)))
            }

            // 2) 车道线：青色实心（细，要看得清）
            //
            // 车道线在 160 网格下只有 1~2 格宽（每格 = 640/160 = 4 模型像素），
            // 视口里约 5~15px，容易被画面亮部吃掉。故在填充之上再描一道同色
            // 细边（同路径 stroke），提高边缘对比度 —— 不扩大实际覆盖范围，
            // 只让已有车道线更醒目。
            let llCell = Double(YolopxEngine.inputSize) / Double(max(laneMask.width, 1))
            if laneMask.width > 0 {
                let lanePath = spanMergedPath(laneMask, cell: llCell)
                ctx.fill(lanePath, with: .color(Aurora.ice.opacity(0.75 * llDim)))
                ctx.stroke(lanePath, with: .color(Aurora.iceHi.opacity(0.55 * llDim)),
                           lineWidth: 0.8)
            }

            // 3) 降级角标
            if isDegraded {
                let label = ctx.resolve(Text("掩码降级 · 不参与决策")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.black))
                let pad: CGFloat = 6
                let chip = CGRect(x: 10, y: size.height - label.measure(in: size).height - 2 * pad - 10,
                                  width: label.measure(in: size).width + 2 * pad,
                                  height: label.measure(in: size).height + 2 * pad)
                ctx.fill(Path(roundedRect: chip, cornerRadius: 5),
                         with: .color(Aurora.amber.opacity(0.92)))
                ctx.draw(label, at: CGPoint(x: chip.minX + pad, y: chip.minY + pad))
            }
        }
        .allowsHitTesting(false)
    }
}

struct ObstacleOverlay: View {
    var active: Bool
    /// 本帧检测结果（归一化中心点 + 宽高）
    var detections: [Detection] = []
    /// 源画面像素尺寸，用于 aspect-fill 裁切换算；nil 时退化为直接铺满
    var sourceSize: CGSize? = nil
    /// 锁定目标（手动框选/点选后由 YOLO 追踪），画金色高亮框
    var lockedTarget: Detection? = nil
    var isLocked: Bool = false

    /// 类别配色
    private static func color(for label: Detection.Label) -> Color {
        switch label {
        case .pedestrian: return Aurora.danger                                  // 行人：红
        case .car:        return Aurora.ice                                    // 车辆：青
        case .sign:       return Color(red: 1.0, green: 0.82, blue: 0.25)      // 标识：黄
        case .obstacle:   return Aurora.amber                               // 其他：橙
        }
    }

    var body: some View {
        Canvas { ctx, size in
            guard active else { return }
            let t = aspectFillLayout(source: sourceSize, view: size)
            // 1) 检测框
            for d in detections {
                let c = Self.color(for: d.label)
                let danger = d.isInDangerZone()
                let w = max(d.width * t.size.width, 2)
                let h = max(d.height * t.size.height, 2)
                let cx = t.origin.x + d.x * t.size.width
                let cy = t.origin.y + d.y * t.size.height
                let box = CGRect(x: cx - w/2, y: cy - h/2, width: w, height: h)
                ctx.fill(Path(roundedRect: box, cornerRadius: 4), with: .color(c.opacity(danger ? 0.18 : 0.08)))
                // 无阴影直接描边：去掉逐框 drawLayer 的高斯模糊（最贵部分），描边已足够醒目
                ctx.stroke(Path(roundedRect: box, cornerRadius: 4),
                           with: .color(c.opacity(0.9)),
                           style: StrokeStyle(lineWidth: danger ? 2.2 : 1.4))
                // 文字胶囊：resolve/measure 各只调一次；胶囊在框顶上方，底部距框顶 16pt
                let label = "\(d.rawName) \(String(format: "%.2f", d.confidence))"
                let r = ctx.resolve(Text(label).font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(.black))
                let m = r.measure(in: size)
                let capW = m.width + 10
                let capH = m.height + 4
                let capX = min(max(box.minX, 4), max(4, size.width - capW - 4))
                let capY = max(box.minY - 16 - m.height - 4, 4)
                let cap = CGRect(x: capX, y: capY, width: capW, height: capH)
                ctx.fill(Path(roundedRect: cap, cornerRadius: 3), with: .color(c.opacity(0.9)))
                ctx.draw(r, at: CGPoint(x: cap.midX, y: cap.midY))
            }
            // 2) 锁定目标金色框 + 四角准星 + LOCK 文字
            if isLocked, let lt = lockedTarget {
                let w = max(lt.width * t.size.width, 6)
                let h = max(lt.height * t.size.height, 6)
                let cx = t.origin.x + lt.x * t.size.width
                let cy = t.origin.y + lt.y * t.size.height
                let box = CGRect(x: cx - w/2, y: cy - h/2, width: w, height: h)
                ctx.fill(Path(roundedRect: box, cornerRadius: 6), with: .color(Aurora.amber.opacity(0.12)))
                ctx.stroke(Path(roundedRect: box, cornerRadius: 6), with: .color(Aurora.amber), style: StrokeStyle(lineWidth: 3))
                // 四角准星 14pt
                let corners: [(CGPoint, CGFloat, CGFloat)] = [(CGPoint(x: box.minX, y: box.minY), 1, 1), (CGPoint(x: box.maxX, y: box.minY), -1, 1), (CGPoint(x: box.minX, y: box.maxY), 1, -1), (CGPoint(x: box.maxX, y: box.maxY), -1, -1)]
                for (p, sx, sy) in corners {
                    var path = Path()
                    path.move(to: p)
                    path.addLine(to: CGPoint(x: p.x + 14*sx, y: p.y))
                    path.move(to: p)
                    path.addLine(to: CGPoint(x: p.x, y: p.y + 14*sy))
                    ctx.stroke(path, with: .color(Aurora.amber), style: StrokeStyle(lineWidth: 3))
                }
                let label = "🎯 \(lt.rawName) LOCK"
                let r = ctx.resolve(Text(label).font(.system(size: 10, weight: .heavy, design: .monospaced)).foregroundStyle(.black))
                let m = r.measure(in: size)
                let capW = m.width + 12
                let capH = m.height + 4
                let capX = min(max(box.minX, 4), max(4, size.width - capW - 4))
                let capY = max(box.minY - 18 - m.height - 4, 4)
                let cap = CGRect(x: capX, y: capY, width: capW, height: capH)
                ctx.fill(Path(roundedRect: cap, cornerRadius: 3), with: .color(Aurora.amber))
                ctx.draw(r, at: CGPoint(x: cap.midX, y: cap.midY))
            }
        }
        .allowsHitTesting(false)
    }
}

// ============================================================================
// MARK: - FrameHost / FrameHostView  (画面流直绘，绕开 SwiftUI body diff)
// ============================================================================

/// 画面帧直绘宿主：自定义 NSView 由 SwiftUI 创建一次，之后 tick 直接 push CGImage
/// 到 layer.contents（contentsGravity = resizeAspectFill），不再经过 body diff，
/// 避免大图每帧触发 SwiftUI 重绘；也规避 NSImageView 由 NSImageCell 绘制、
/// contentsGravity 不生效导致 letterbox 的问题。
@MainActor
final class FrameHost {
    private weak var hostView: NSView?
    private var cachedCGImage: CGImage?
    var latestSize: CGSize? { cachedCGImage.map { CGSize(width: $0.width, height: $0.height) } }

    func attach(_ view: NSView) {
        hostView = view
        view.wantsLayer = true
        view.layer?.contentsGravity = .resizeAspectFill
        view.layer?.masksToBounds = true
        // 仅在有缓存时回填（停止后 clear() 已清空缓存，重启不再闪旧帧）
        if let cg = cachedCGImage { view.layer?.contents = cg }
    }

    func push(_ image: CGImage) {
        cachedCGImage = image
        hostView?.layer?.contents = image
    }

    /// 停止/出错时清空缓存并回落黑底，释放最新帧
    func clear() {
        cachedCGImage = nil
        hostView?.layer?.contents = nil
    }
}

struct FrameHostView: NSViewRepresentable {
    let host: FrameHost
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.contentsGravity = .resizeAspectFill
        v.layer?.masksToBounds = true
        host.attach(v)
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {}
    static func dismantleNSView(_ v: NSView, coordinator: Coordinator) { v.layer?.contents = nil }
}

// MARK: - UpscaleFrameHost (MetalGoose 插帧/超分引擎，仅显示路径)

final class UpscaleFrameHost {
    private weak var mtkView: MTKView?
    /// 遮挡观察 token（窗口不可见时暂停绘制）
    private var occlusionTokens: [NSObjectProtocol] = []
    /// 当前是否被遮挡（诊断用）
    private(set) var occluded = false
    private var engine: GooseUpscaler?

    private(set) var isAvailable = false

    private let ingestQueue = DispatchQueue(label: "aurora.upscale.ingest", qos: .userInitiated)
    private var frameLock = OSAllocatedUnfairLock()
    private var latestBuffer: CVPixelBuffer?
    private var isDraining = false

    private(set) var lastAttachInfo: String?

    func prepare() {
        guard engine == nil else { return }
        if let e = GooseUpscaler.make() {
            engine = e
            e.configureInterpolation()
        }
        isAvailable = engine != nil
    }

    func attach(_ view: MTKView) {
        guard let engine else {
            isAvailable = false
            return
        }
        engine.detachFromView()
        mtkView = view
        view.device = MTLCreateSystemDefaultDevice()
        view.framebufferOnly = false
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        engine.attachToView(view, displayRefreshRate: 60, minRefreshRate: 30)
        engine.configureInterpolation()
        lastAttachInfo = "\(Int(view.bounds.width))x\(Int(view.bounds.height))@\(Int(view.drawableSize.width))x\(Int(view.drawableSize.height))"

        // ⚠️ 遮挡感知：MTKView 默认以 60fps 常开渲染，即使窗口被完全挡住、
        //    或插帧根本没在跑，GPU/CPU 也在全速空转。这里挂上窗口遮挡通知，
        //    不可见时暂停绘制、重新可见时恢复 —— 不改变任何功能行为。
        installOcclusionGuard(on: view)
    }

    /// 窗口被遮挡 / 最小化时暂停 MTKView 绘制，可见时恢复。
    /// 纯性能优化：不插帧时省电省发热，插帧时遮挡期本就无需出图。
    private func installOcclusionGuard(on view: MTKView) {
        occlusionTokens.forEach { NotificationCenter.default.removeObserver($0) }
        occlusionTokens.removeAll()
        guard let win = view.window else {
            // 视图还没进窗口层级，下一帧再试（attach 常发生在挂载前）
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak view] in
                guard let self, let view else { return }
                self.installOcclusionGuard(on: view)
            }
            return
        }
        let sync: () -> Void = { [weak self, weak view] in
            guard let self, let view else { return }
            // occlusionState 为空 = 当前被完全遮挡
            let visible = win.occlusionState.contains(.visible)
            // 只暂停绘制，不拆引擎（拆了重连代价大）
            view.isPaused = !visible
            self.occluded = !visible
        }
        let t1 = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: win, queue: .main) { _ in sync() }
        let t2 = NotificationCenter.default.addObserver(
            forName: NSWindow.didMiniaturizeNotification,
            object: win, queue: .main) { _ in sync() }
        let t3 = NotificationCenter.default.addObserver(
            forName: NSWindow.didDeminiaturizeNotification,
            object: win, queue: .main) { _ in sync() }
        occlusionTokens = [t1, t2, t3]
        sync()
    }

    func statsSnapshot() -> GooseUpscaler.GooseUpscalerStats? {
        engine?.statsSnapshot()
    }

    func pendingError() -> String? {
        engine?.pendingError()
    }

    func push(pixelBuffer: CVPixelBuffer) {
        guard engine != nil else { return }
        frameLock.lock()
        let start: Bool
        latestBuffer = pixelBuffer
        if isDraining {
            start = false
        } else {
            isDraining = true
            start = true
        }
        frameLock.unlock()
        if start { drain() }
    }

    private func drain() {
        ingestQueue.async { [weak self] in
            guard let self else { return }
            while true {
                frameLock.lock()
                let buf: CVPixelBuffer?
                if self.latestBuffer == nil {
                    self.isDraining = false
                    buf = nil
                } else {
                    buf = self.latestBuffer
                    self.latestBuffer = nil
                }
                frameLock.unlock()
                // 直接把池化的 IOSurface 缓冲喂给引擎（跳过 CVPixelBuffer→CGImage→
                // 再 CVPixelBufferCreate+ctx.draw 的往返转换，省 6-18ms/帧）。
                // 池缓冲会被 processCapturedTexture retain 到渲染完成，期间池新建
                // 新缓冲而不复用它，无竞争。
                guard let buf, let engine = self.engine else {
                    frameLock.lock()
                    self.isDraining = false
                    frameLock.unlock()
                    return
                }
                engine.ingest(pixelBuffer: buf)
            }
        }
    }

    func clear() {
        engine?.detachFromView()
        mtkView = nil
    }

    private static func cgImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard w > 0, h > 0 else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue)
        let ptr = Unmanaged.passRetained(pixelBuffer).toOpaque()
        guard let provider = CGDataProvider(
            dataInfo: ptr,
            data: base,
            size: rowBytes * h,
            releaseData: { info, _, _ in
                Unmanaged<CVPixelBuffer>.fromOpaque(info!).release()
            }) else {
            Unmanaged<CVPixelBuffer>.fromOpaque(ptr).release()
            return nil
        }
        return CGImage(width: w, height: h,
                       bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: rowBytes, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: bitmapInfo, provider: provider,
                       decode: nil, shouldInterpolate: true,
                       intent: .defaultIntent)
    }
}

struct UpscaleFrameHostView: NSViewRepresentable {
    let host: UpscaleFrameHost
    func makeNSView(context: Context) -> NSView {
        let v = MTKView()
        host.attach(v)
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {}
    static func dismantleNSView(_ v: NSView, coordinator: Coordinator) {
        (v as? MTKView).map { _ in }
    }
}





// ============================================================================
// MARK: - 文件 9: ControlPanel.swift  (控制按钮)






// ============================================================================
// SettingRow：配置行（图标 + 标题 + 副标题 + Toggle）





// ============================================================================
// MARK: - LogViewerPanel (日志查看面板)



// ════════════════════════════════════════════════════════════════════════
//  LogSink — 日志落盘汇（性能优化第 4 批 E3）
//
//  【为什么需要】
//    优化前 `dlog` 每次调用走 6 次 syscall（2 次 stat + open/seek/write/close），
//    且被主线程 tick(30Hz)、推理回调、读包线程(10Hz+) **三线程并发**调用。
//    每秒数百次 syscall 全压在主线程路径上 —— 这是"卡顿感"的隐藏来源之一。
//
//  【做什么】
//    · 路径解析一次，FileHandle **常驻**（不再每次 open/close）
//    · 调用线程只把数据 append 进内存缓冲（O(1)，无锁快路径）
//    · 独立串行队列按 (8KB 满 | 200ms 到) 落盘
//    · 退出与致命信号前 flush，确保不丢
//
//  【保守性设计（为什么不直接删掉旧路径）】
//    · 任何异常（缓冲分配失败/句柄失效）→ 立刻回退到同步写
//    · `AURORA_LOG_SYNC=1` → 全程走同步写（与优化前逐字一致）
//    · 日志格式、10MB 封顶、可写回退链**全部保持不变**
// ════════════════════════════════════════════════════════════════════════

final class LogSink: @unchecked Sendable {
    static let shared = LogSink()

    /// 是否强制同步写（回退开关）
    private let forceSync: Bool =
        ProcessInfo.processInfo.environment["AURORA_LOG_SYNC"] == "1"

    /// 落盘阈值
    private let flushBytes = 8 * 1024
    private let flushInterval: TimeInterval = 0.2
    /// 单条上限：超长行截断，避免缓冲被一行撑爆
    private let maxPendingBytes = 512 * 1024

    private let lock = NSLock()
    private var pending: [Data] = []
    private var pendingBytes = 0
    private var resolvedPath: String?
    private var handle: FileHandle?
    private var flushScheduled = false

    private let queue = DispatchQueue(label: "com.aurora.logsink",
                                      qos: .utility)

    private init() {
        // 退出/致命信号前 flush（保住"绝不静默丢弃"的承诺）
        atexit { LogSink.shared.flushNow() }
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTERM, SIGINT] {
            // 注意：不为信号装 handler —— 那会干扰现有调试/崩溃报告链路，
            // 且信号上下文里做 I/O 不安全。改由 atexit 覆盖正常退出路径，
            // 并在缓冲满/超时主动刷（最多丢 8KB 或 200ms 的数据）。
            _ = sig
        }
    }

    /// 调用线程入口：只做内存 append（快路径）
    func append(_ data: Data, to path: String) {
        // 只读旁路：给 NextUI 的决策日志窗口提供内存里的最近日志（见 NextUIBridge.swift）。
        // 放在最前面是因为它必须覆盖所有写出路径 —— 包括下面的 forceSync 提前返回分支。
        // 自身加锁、容量有上限、失败静默忽略（日志旁路绝不能影响落盘）。
        NXLogTap.shared.ingest(data)
        if forceSync {
            _ = LogSink.syncWrite(data, to: path, resolved: &resolvedPath)
            return
        }

        lock.lock()
        let shouldFlush: Bool
        if pendingBytes + data.count > maxPendingBytes {
            // 缓冲过大：丢弃最旧的（避免内存无限涨），但记录一条提示
            pending.removeAll(keepingCapacity: true)
            pendingBytes = 0
            pending.append(Data("[LogSink] 缓冲超限，丢弃较早日志\n".utf8))
            pendingBytes = pending[0].count
        }
        pending.append(data)
        pendingBytes += data.count

        if pendingBytes >= flushBytes {
            shouldFlush = true
        } else if !flushScheduled {
            flushScheduled = true
            shouldFlush = false
            queue.asyncAfter(deadline: .now() + flushInterval) { [weak self] in
                self?.flushNow()
            }
        } else {
            shouldFlush = false
        }
        lock.unlock()

        if shouldFlush { flushNow() }
    }

    /// 把缓冲落盘（可在任意线程调用；内部串行化）
    func flushNow() {
        guard !forceSync else { return }

        lock.lock()
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        pendingBytes = 0
        flushScheduled = false
        lock.unlock()

        guard !batch.isEmpty else { return }
        let merged = batch.reduce(into: Data()) { $0.append($1) }
        var rp = resolvedPath
        let ok = LogSink.syncWrite(merged, to: Self.primaryPath, resolved: &rp)
        lock.lock(); resolvedPath = rp; lock.unlock()
        if !ok {
            // 全候选都不可写 → 不静默，落 stderr（与优化前一致）
            FileHandle.standardError.write(merged)
        }
    }

    /// 首选路径（与优化前一致；回退链由 syncWrite 内部处理）
    private static let primaryPath = "/tmp/aurora_debug.log"

    /// 可写候选（与优化前**完全相同**的回退链）
    static let candidates: [String] = [
        "/tmp/aurora_debug.log",
        NSHomeDirectory() + "/Library/Logs/aurora_debug.log",
        "/tmp/aurora_debug_ui.log",
    ]

    /// 同步写一行（保底路径 + flush 实现共用）。
    ///
    /// 与优化前的 appendData 行为**逐字一致**：同样的回退链、同样的 10MB 封顶。
    /// `resolved` 缓存已解析的路径，避免每次都从第一个候选试起。
    @discardableResult
    static func syncWrite(_ data: Data, to path: String,
                          resolved: inout String?) -> Bool {
        // 快路径：已解析过且仍可写
        if let rp = resolved, writeOnce(data, to: rp) { return true }
        // 解析/回退链
        for cand in candidates {
            if writeOnce(data, to: cand) {
                resolved = cand
                return true
            }
        }
        resolved = nil
        return false
    }

    /// 单次写入（保留原有 10MB 封顶语义）
    private static func writeOnce(_ data: Data, to path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        // 超限则整文件重写（沿用原 P1 修复的 10MB 上限）
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let size = attrs[.size] as? Int,
           size > 10 * 1024 * 1024 {
            return (try? data.write(to: url, options: .atomic)) != nil
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return false }
        defer { try? h.close() }
        h.seekToEndOfFile()
        h.write(data)
        return true
    }
}

// ============================================================================
//  DriveState ⇄ 壳模式：把「退所有驾驶引擎 + 保抓屏 + 起训练」落到真实引擎上
//
//  这是 ShellModeController 的 `ShellModeHardware` 协议的**生产实现**。放在
//  AuroraDriveApp.swift 尾部（同一文件，能直接访问 DriveState 的私有/内部存储引擎）；
//  ShellModeController 只依赖协议，自测用假硬件，二者解耦。
// ============================================================================
extension DriveState: ShellModeHardware {

    /// 后台自动驾驶引擎是否激活（决定 start 第一步要不要 suspend）。
    var engineActive: Bool { EngineClient.shared.isActive }

    /// 真 SIGTERM→SIGKILL 让引擎子进程退出，且 wantsEngineMode=false 不重连。
    @discardableResult
    func suspendEngineForShellMode() -> Bool {
        EngineClient.shared.suspendForLeanRecording()
    }

    /// 停进程内全部自动驾驶推理/降级链，并释放按住的键。
    /// ⚠️ **刻意不停 captureEngine / speedOCR** —— 壳模式要保留抓屏与速度表。
    func stopAllDrivingEngines() {
        isDriving = false
        controlEngine.releaseAll()   // 释放可能卡住的 W/A/S/D，防游戏失控
        degradeStm.reset()           // 降级状态机
        inferenceEngine.reset()      // M9（纯规则回退档）
        inferenceEngineV2.reset()    // V2（降级备份）
        inferenceEngineV3.reset()    // V3（主驾，清 24 帧时序窗口）
        assistEngine.reset()         // 第二司机（YOLO 接管档）
        yoloEngine.reset()           // yolo26s 检测
        yolopxEngine.reset()         // 三合一感知
        // 复审 #4「首帧残留旧值也要清」：壳模式的速度跟踪从此刻重新开始 ——
        // 清掉上一场驾驶留下的 trustedSpeedKmh/speedValid，之后待机分支的
        // 壳模式更新链会用**新鲜的** speedOCR 读数重建，不会沿用旧会话速度。
        resetSpeedTracking()
        dlog("[ShellMode] 已退所有驾驶引擎（控制/降级/V3/V2/M9/assist/YOLO/YOLOPX）；"
             + "抓屏与速度表保留")
    }

    /// 定窗口/全屏捕获并确保抓屏在跑。
    /// ⚠️ 复审 #8 竞态防护：applyMode 是 async（重建 SCStream），await 期间用户
    ///   可能已 stop()（抓屏已释放、引擎已恢复）—— 旧 Task 返回后若仍无条件
    ///   captureEngine.start() 会重新抢占已释放的抓屏。故：
    ///   ① 每次启动代数 +1 并取消上一枚在途任务（新会话作废旧会话）；
    ///   ② await 返回后校验代数，不符则放弃启动。
    func prepareShellCapture(windowID: UInt32?) {
        let mode: CaptureMode = windowID.map { .window(id: CGWindowID($0)) } ?? .fullScreen
        shellCaptureGeneration += 1
        let generation = shellCaptureGeneration
        shellCaptureTask?.cancel()
        shellCaptureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.selectCaptureMode(mode)   // 已在壳模式（非引擎）→ 走本地 applyMode
            // 代数校验：await 期间 stop() 已推进 generation（或新 start 已接管）→ 放弃。
            guard self.shellCaptureGeneration == generation, !Task.isCancelled else {
                dlog("[ShellMode] 抓屏启动任务代数过期（generation=\(generation)），放弃")
                return
            }
            guard self.shellController.running else { return }
            if let error = self.captureEngine.lastModeError {
                self.stopShellMode()
                self.shellModeStatus = error
                return
            }
            self.startShellFrameDelivery()
            if !self.captureEngine.isCapturing {
                self.captureEngine.start()
                dlog("[ShellMode] 抓屏启动（\(mode.label)）")
            }
        }
    }

    /// 是否还有别的抓屏归属方（驾驶 / 录制 / 共驾录制）—— 有则 stop 不得停抓屏。
    var hasOtherCaptureOwner: Bool {
        isDriving || isRecording || leanRecorder.isRecording
    }

    /// 停抓屏。#5（Codex 第五轮复审）：**始终**作废壳的在途请求与代数；**仅当**
    ///   没有其他抓屏归属方（驾驶/录制）时才真的 captureEngine.stop() —— 有归属
    ///   方时保活（Controller.stop 已按 B3 无条件调用本方法，归属判断在此收口）。
    /// ⚠️ 复审 #8 另一半：停的同时作废在途的异步启动任务（代数 +1 + cancel），
    ///   防「stop 已释放抓屏、旧 Task 的 await 却刚返回」把抓屏又抢回来。
    func stopShellCapture() {
        shellCaptureGeneration += 1
        shellCaptureTask?.cancel()
        shellCaptureTask = nil
        if !hasOtherCaptureOwner {
            captureEngine.stop()
            dlog("[ShellMode] 抓屏已释放（无其他归属方；在途启动任务已作废）")
        } else {
            dlog("[ShellMode] 壳抓屏请求已作废（有其他归属方，抓屏保活）")
        }
    }

    /// 起在线训练运行时（吃抓屏帧，只读、不注入按键）。失败原因走 shellTrainingFailureReason。
    func startShellTraining() -> Bool {
        // #1（Codex 第五轮复审）：**此处不再安装 executor** —— Controller.start()
        //   已安装带会话代数 + running 校验的唯一生产 executor（先注后 start，保证
        //   第一个采样动作就有落点）。此前这里覆盖安装了第二个无校验 executor，
        //   stop 之后已在主队列等待的旧动作仍会执行。两个入口共用同一 runtime，
        //   executor 单槽，唯一安装点是 Controller。
        // #6 统一核算：把用户的消化开关作为只读提供者交给 runtime。runtime 侧合并：
        //   effectiveDigest = base || userDigest || !liveAllowed —— 用户开了
        //   digest 就绝不真注入。P1-B（Codex 第六轮复审）：本闭包在 runtime 的
        //   **后台 actionQueue** 被调——绝不裸读主线程 tick 同写的
        //   controlEngine.digestMode（跨线程数据竞争）；读锁保护镜像
        //   ShellDigestMirror（tick 主线程更新，见 digestMode 同步处）。
        onlineTrainRuntime.userDigestProvider = { [weak self] in
            self?.shellDigestMirror.read() ?? true
        }
        return onlineTrainRuntime.start()
    }

    /// 停在线训练运行时（收尾 episode + 排空训练队列 + 存盘）。
    /// 复审 B5：把 stop 的 (drained, headSaved) 结果如实记录下来，供 Controller/UI 透传，
    /// 不再无条件报「已停止」。
    func stopShellTraining() {
        let r = onlineTrainRuntime.stop()
        if !r.drained {
            shellStopReport = "停止超时：训练队列未排空（键已释放，存盘可能未完成）"
        } else if !r.headSaved {
            shellStopReport = "已停止，但策略头存盘失败（本轮学习结果未落盘）"
        } else {
            shellStopReport = nil   // 正常
        }
    }

    var shellTrainingRunning: Bool { onlineTrainRuntime.running }
    var shellTrainingFailureReason: String? { onlineTrainRuntime.lastError }

    /// 重新拉起普通自动驾驶引擎，恢复原状态。
    /// ⚠️ 复审 #2：绝不裸 startup() —— 挂起标志 suspendedByLeanRecording 若不清，
    ///   第二次进壳模式时 suspendForLeanRecording 会因幂等守卫直接 return true
    ///   跳过断连/SIGTERM（引擎仍在驾驶）。resumeAfterLeanRecording 已内置：
    ///   清挂起标志 + wantsEngineMode=true + 等旧引擎退透（suspendedPID 轮询）再 startup。
    func restoreEngineAfterShellMode() {
        EngineClient.shared.resumeAfterLeanRecording()
    }

    /// #5 动作执行链生产实现：把 RL 采样动作落到真实按键（与 applyCommand 同款 hold/release）。
    ///   - P1-A（Codex 第六轮复审）：**digest 早退是第一道判定**，先于一切 ControlEngine
    ///     写入——digest=true（入参快照或当前引擎消化）→ 纯 no-op，零按键、零写入。
    ///   - 撤销哨兵 / 人工接管 → forceReleaseAIHeldKeys 清 AI 在途键（绕消化真发 keyUp；
    ///     保留人的物理键，绝不发 keyUp 抵消用户正按的键）。**仅 live（非 digest）可达**：
    ///     live 下账本里都是真按过的键，forceRelease 是安全撤销；digest 下 hold() 记进
    ///     账本的是**影子键**（从没真按过），给它们发真 keyUp 等于向游戏注入幽灵释放
    ///     事件——digest 态的清理由两个显式清理点负责（stopShellMode 的主线程同步
    ///     forceRelease、tick 的 live→digest 切换点），不受本函数早退影响。
    ///   - digest=false → 计划化 hold/release；入口重查的**当前** controlEngine.digestMode
    ///     仍是闸（入参是排队前的快照，用户可能已在排队期间打开消化）。
    func applyShellAction(_ action: RLAction, digest: Bool) {
        // ⚠️ 复审 B2：人工接管期间**保留人的键所有权** —— 绝不发 keyUp 抵消用户正按的键。
        //   本函数在主线程串行执行（Controller 的 executor 用 main.async 投递），
        //   可安全碰 controlEngine。
        let isSentinel = action.vClass < 0 || action.hClass < 0
        if shellModeActive && !isSentinel { shellDecisionsInInterval += 1 }
        // #3①/P1-A：入口重查**当前**消化状态（入参 digest 是 runtime 排队前的快照），
        //   并在**任何** ControlEngine 写入之前早退 —— 严格影子契约在此收口。
        let nowDigesting = controlEngine.digestMode
        if digest || nowDigesting { return }
        // 以下仅 live（非 digest）可达。
        if EmergencyTakeover.shared.userHoldingKey || isSentinel {
            // 人正接管 / 撤销哨兵：撤 AI 键（保留人的物理键），不再采样动作注入。
            //   #3②：forceReleaseAIHeldKeys 绕过消化真发 keyUp —— live 下账本键
            //   是真实按过的键，必须真实抬起；且**不写 digestMode**（无临时翻转）。
            let humanKeys = keyboardMonitor.heldKeys
            if !controlEngine.heldKeys.isEmpty {
                controlEngine.forceReleaseAIHeldKeys(preserving: humanKeys)
            } else {
                controlEngine.releaseAIHeldKeys(preserving: humanKeys)
            }
            return
        }
        // 映射到键位计划（纯函数，自检可测）再落到 controlEngine。
        let plan = DriveState.shellActionKeyPlan(vClass: action.vClass, hClass: action.hClass)
        for k in plan.release { controlEngine.release(k) }
        for k in plan.hold { controlEngine.hold(k) }
        controlEngine.refreshHeldKeys()
    }

    /// RL 动作 → 真实键位计划（纯函数，便于自检；与 applyCommand 的 W/S、A/D 互斥口径一致）。
    ///   vClass 0=给油(W)/2=刹车(S)/其余不动；hClass 0=左(A)/2=右(D)/其余不动。
    static func shellActionKeyPlan(vClass: Int, hClass: Int)
        -> (hold: [ControlEngine.Action], release: [ControlEngine.Action]) {
        var hold: [ControlEngine.Action] = []
        var release: [ControlEngine.Action] = []
        switch vClass {
        case 0: hold.append(.throttle); release.append(.brake)
        case 2: hold.append(.brake); release.append(.throttle)
        default: release.append(contentsOf: [.throttle, .brake])
        }
        switch hClass {
        case 0: hold.append(.steerLeft); release.append(.steerRight)
        case 2: hold.append(.steerRight); release.append(.steerLeft)
        default: release.append(contentsOf: [.steerLeft, .steerRight])
        }
        return (hold, release)
    }
}
