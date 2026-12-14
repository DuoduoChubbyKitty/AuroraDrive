// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later

// ============================================================================
//  LegacyUIPortal.swift — 旧 UI 的二级入口门面（NextUI 侧菜单项调用）
// ============================================================================
//
//  【这个文件解决什么】
//    用户最终定案：旧自动驾驶 UI **不重写**，只做一个承接接口，把旧 UI 作为
//    NextUI 的二级菜单项呈现。本文件就是这个承接接口。
//
//  【为什么不能复用「主窗口」】
//    `AuroraDriveApp.swift:1617` 是：
//        if AuroraFlags.useNextUI { NXRootView() } else { ContentView() }
//    `AURORA_NEXT_UI=1` 时旧 `ContentView()` **根本没被实例化**，主窗口就是
//    NextUI 自己。此时「把主窗口置前」等于什么都没做。所以 NextUI 模式下
//    必须由本类型**自持一个二级 NSWindow**来承载旧 ContentView。
//
//  【为什么旧 UI 模式下不建新窗】
//    旧 UI 模式下主窗口已经是 `ContentView`，再建一个就会有两个 `ContentView`
//    实例 → 两套 15Hz tick（`bootstrap()` 已加一次性守卫兜底，但不必要时
//    不该依赖它）。故旧 UI 模式下只把已有主窗口置前。
//
//  【生命周期（谁创建 / 谁持有 / 谁释放）】
//    · 创建：`present()` 首次调用时懒创建 `NSWindow`
//    · 持有：`LegacyUIPortal.shared` 的 `legacyWindow`
//    · 释放：永不主动释放，随进程退出；`dismiss()` 只 `orderOut(nil)`
//    · 重复点击：`legacyWindow` 已存在 → 只 `makeKeyAndOrderFront`，不重复建窗
//
//  【硬红线：绝不创建全屏 / 置顶 / 遮罩窗口】
//    项目有过一次事故（用 layer=125 的全屏不透明黑窗盖住用户两块屏幕，
//    造成实际损失）。本文件的窗口必须：
//      ① 不设 `level = .floating / .screenSaver / .statusBar`
//      ② 不设 `collectionBehavior` 覆盖（不加入所有 Space、不在全屏上浮动）
//      ③ 不设 `isOpaque = false` + 全屏尺寸（那是 ESP 浮层的做法，不是这里）
//      ④ 就是普通的 `.titled + .closable + .resizable` 文档窗
//    四条缺一不可。任何人想改这里，先读这一段。
//
//  【与启动清理逻辑的时序依赖（重要）】
//    `AuroraDriveApp.swift:443` 的窗口清理白名单是**写死**的三个 ID：
//    `["AuroraAuxHUD", "AuroraAuxAnchor", CloudGameWindow.identifier]`，
//    本文件的 `AuroraLegacyPortal` 不在其中。之所以不会被误杀：
//      · 清理只在 `applicationDidFinishLaunching` 的延迟回调（2s/5s/10s）
//        里跑一次；而本窗口是**用户点菜单后才创建**，晚于那个窗口期；
//      · 本窗口 minSize 880×500、默认尺寸远大于「高<160 或 宽<300 且 高<300」
//        的退化判据，即使被扫到也不满足关闭条件。
//    若将来「主窗口重建/恢复」路径引入类似的窗口扫描，需要重新核对这一条。
//
// ============================================================================

import AppKit
import SwiftUI

/// 旧 UI 二级入口门面。
///
/// 只承载 `ContentView()`，**不加任何新 UI、不复制旧组件、不重写视觉**。
/// 所有窗口归属权仍在既有的 `MapWindowController` / AppKit，本类型只做转达。
@MainActor
final class LegacyUIPortal {

    // MARK: - 单例

    /// 进程级单例：窗口是唯一资源，必须单一持有者，避免重复建窗。
    static let shared = LegacyUIPortal()

    private init() {}

    // MARK: - 常量

    /// 窗口标识。固定值，便于日志/诊断核对。
    static let windowIdentifier = "AuroraLegacyPortal"

    // MARK: - 唯一持有物

    /// 旧 UI 的二级窗口。懒创建；`isReleasedWhenClosed = false` 保证关窗不销毁实例。
    private var legacyWindow: NSWindow?

    /// 旧驾驶台的嵌入宿主。懒创建、缓存同一实例：重复调用返回同一个
    /// `NSHostingView`，绝不新建第二个 `ContentView`。
    private var consoleHostView: NSView?

    // MARK: - 查询（供 NextUI 菜单项显示状态，只读）

    /// 旧驾驶控制台窗口是否已打开（可见）。
    var isPresented: Bool {
        legacyWindow?.isVisible ?? false
    }

    /// 旧地图窗口是否已打开。
    ///
    /// 转发既有 `MapWindowController`，本类型**不自持**地图窗口 ——
    /// 地图窗口的生命周期仍归 `MapWindowController.shared` 所有。
    var isMapWindowOpen: Bool {
        MapWindowController.shared.isOpen
    }

    /// 当前旧控制台是否处于「NextUI 的二级窗口」形态（即需要显示「返回新界面」入口）。
    ///
    /// 【判据只用 `useNextUI`，不看 `legacyWindow`】理由：
    ///   · `useNextUI == true` 时，主窗口是 `NXRootView`，任何被显示的
    ///     `ContentView` 必然就是本门面承载的那个二级窗口 —— 一定需要返回入口；
    ///   · `useNextUI == false` 时，`ContentView` 本身就是主窗口，
    ///     没有「返回」可言，不应显示该按钮。
    ///   若改用 `legacyWindow != nil` 判断，会在 `makeLegacyWindow()` 内部
    ///   构造 `NSHostingView(rootView: ContentView())` 时出现「视图已构造、
    ///   legacyWindow 尚未赋值」的瞬时窗口，导致首帧误判。故用静态开关更稳。
    var canReturnToNextUI: Bool {
        AuroraFlags.useNextUI
    }

    // MARK: - 呈现 / 关闭：旧驾驶控制台

    /// 打开或前置「旧驾驶控制台」。
    ///
    /// - `AuroraFlags.useNextUI == true`：主窗口是 NextUI，旧 `ContentView` 未被
    ///   实例化 → 创建/复用一个二级窗口承载 `ContentView()`。
    /// - `AuroraFlags.useNextUI == false`：主窗口已经是 `ContentView` → **不建新窗**，
    ///   只把已有主窗口置前（否则会出现两个 `ContentView` 实例）。
    ///
    /// - Returns: 是否处于「可见」状态。
    @discardableResult
    func present() -> Bool {
        // 引擎进程（--engine）没有 NSApplication UI 上下文，建窗会触发 AppKit 断言崩溃。
        // 与 `MapWindowController.open()` / `GameHUDWindow.install()` 同款自我保护。
        guard NSApp != nil else {
            print("[LegacyPortal] 无 NSApplication 上下文（引擎进程）→ 跳过")
            return false
        }

        // ── 模式判断：只有 NextUI 模式下才自建二级窗口 ──
        // 【为什么必须显式判断】见文件头「为什么旧 UI 模式下不建新窗」。
        // 不要隐式依赖「反正有 bootstrap 守卫」——那只是兜底，不是设计意图。
        if !AuroraFlags.useNextUI {
            return bringExistingMainWindowToFront()
        }

        // ── NextUI 模式：复用或懒创建二级窗口 ──
        if let w = legacyWindow {
            // 健壮性：窗口对象存在 ≠ 可用。用户点红点关闭后窗口会处于
            // `isVisible == false`（`isReleasedWhenClosed = false` 只保证不销毁）。
            // 此时必须重新置前，不能直接返回 true 假装已经显示。
            w.makeKeyAndOrderFront(nil)
            return w.isVisible
        }

        let w = makeLegacyWindow()
        legacyWindow = w
        w.makeKeyAndOrderFront(nil)
        print("[LegacyPortal] 已创建旧 UI 二级窗口 \(Int(w.frame.width))x\(Int(w.frame.height)) "
              + "id=\(Self.windowIdentifier)")
        return w.isVisible
    }

    /// 关闭旧驾驶控制台（只 `orderOut`，不释放；下次 `present()` 秒开）。
    ///
    /// 【为什么这里要顺手把 NextUI 主窗口置前】用户点「返回新界面」后只
    /// `orderOut` 本窗口是不够的 —— NextUI 主窗口可能仍在后台（甚至被其他
    /// App 遮挡），用户会以为「点了没反应，只能退整个 App」。所以关闭后必须
    /// 主动把主窗口置前并激活 App，形成完整的「返回」动作。
    func dismiss() {
        legacyWindow?.orderOut(nil)
        print("[LegacyPortal] 已收起旧 UI 二级窗口（实例保留）")

        // 回到 NextUI：优先复用既有的主窗口查找逻辑（只读、无清理副作用）。
        if AuroraFlags.useNextUI {
            let brought = bringExistingMainWindowToFront()
            NSApp.activate(ignoringOtherApps: true)
            print("[LegacyPortal] 已请求返回 NextUI 主窗口 success=\(brought)")
        }
    }

    // MARK: - 呈现 / 关闭：旧地图（薄转发，零新建窗口）

    /// 打开或前置旧地图窗口。
    ///
    /// 直接复用 `MapWindowController.shared.open()`（`MapWindow.swift:121`）：
    /// 幂等、`AuroraAuxMap` 标识、`isReleasedWhenClosed = false`，
    /// **不在这里新建任何窗口、不使用 NextUI 的 `NextMapOverlay`**。
    func presentMap() {
        MapWindowController.shared.open()
    }

    /// 关闭旧地图窗口（转发 `MapWindowController.close()`，只 `orderOut`）。
    func dismissMap() {
        MapWindowController.shared.close()
    }

    // MARK: - 嵌入宿主（NextUI 驾驶页用）

    /// 旧驾驶台视图宿主：给 NextUI 驾驶页嵌入用的 NSView。
    /// 懒创建、缓存同一实例：重复调用返回同一个 NSHostingView，
    /// 绝不能每次都新建一个 ContentView（didBootstrap 守卫防的是双 tick，
    /// 但实例也必须只有一个，否则状态分裂）。
    ///
    /// 【与 present() 的关系】present() 是「独立窗口」形态（当前未接线，保留）；
    /// 本方法是「主窗口内嵌」形态（用户定案）。二者互斥使用，不要同时激活，
    /// 否则进程里会出现两个 ContentView 实例。
    func makeConsoleView() -> NSView? {
        if let consoleHostView { return consoleHostView }
        // 引擎进程（--engine）没有 NSApplication 上下文，建视图会触发 AppKit
        // 断言崩溃 —— 与 present() 同款自我保护。
        guard NSApp != nil else { return nil }
        let v = NSHostingView(rootView: ContentView())
        consoleHostView = v
        return v
    }

    /// 内嵌旧驾驶台是否真正挂在窗口层级里。
    ///
    /// 【判据为什么用 `NSView.window` 而不是 `consoleHostView != nil`】
    ///   `consoleHostView` 一旦创建就被缓存，永不释放（`isReleasedWhenClosed` 同思路），
    ///   用它判断会「第一次打开后永久让位」→ 新 UI 的 tick 再也不跑。
    ///   而 `NSView.window` 只有在视图真正进入窗口层级后才非 nil，
    ///   离开驾驶页（SwiftUI 移除 `LegacyConsoleHost`）后自动变回 nil → tick 自动恢复。
    ///
    /// 【为什么需要它 —— 防双 tick（最高风险项）】
    ///   内嵌的 `ContentView` 一旦入窗，其 `onAppear` 会触发 `bootstrap()`
    ///   （`MissionConsole.swift:6698`），进而起它自己的 15Hz tick（`:6809`）。
    ///   若本驱动器的 tick 同时跑，两套会同时推进 `DriveState`：
    ///   状态机双倍推进、按键双倍注入、录制帧重复 —— 必须让位。
    ///
    /// ⚠️ 必须在主线程读（NSView.window 非线程安全）；调用点均在
    ///    `DispatchQueue.main.async` 内。
    var isConsoleEmbedded: Bool { consoleHostView?.window != nil }

    // MARK: - 私有：建窗

    /// 懒创建旧 UI 二级窗口。
    ///
    /// 【为什么是 `NSWindow` + `NSHostingView` 而不是 SwiftUI `WindowGroup`】
    /// 本项目 AppKit 生命周期下额外 `WindowGroup` 开窗不可靠
    /// （`MapWindow.swift:32-35` 已记录这条教训）。`NSWindow` + `NSHostingView`
    /// 是可控且幂等的，与 `MapWindowController` 同款做法。
    private func makeLegacyWindow() -> NSWindow {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let vis = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 760)

        // 默认尺寸：主屏可见区的 0.8，夹在 [880×500, 1400×900]。
        // 下限与 `ContentView` 的 `minWidth: 880 / minHeight: 500` 一致，
        // 避免内容被压缩到需要缩放的极端值。
        let targetW = max(880, min(1400, vis.width * 0.8))
        let targetH = max(500, min(900, vis.height * 0.8))

        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: targetW, height: targetH),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )

        w.identifier = NSUserInterfaceItemIdentifier(Self.windowIdentifier)
        w.title = "AuroraDrive · 旧控制台"
        w.minSize = NSSize(width: 880, height: 500)
        w.isReleasedWhenClosed = false     // 关窗不销毁，便于再次打开
        // ★ 绝不设置 level / collectionBehavior / isOpaque —— 见文件头硬红线。
        w.contentView = NSHostingView(rootView: ContentView())

        w.center()
        // 兜底：`center()` 在多屏下仍可能把窗口放到可见区外，夹回来。
        var f = w.frame
        if f.maxX > vis.maxX { f.origin.x = vis.maxX - f.width }
        if f.minX < vis.minX { f.origin.x = vis.minX }
        if f.maxY > vis.maxY { f.origin.y = vis.maxY - f.height }
        if f.minY < vis.minY { f.origin.y = vis.minY }
        if f.origin != w.frame.origin { w.setFrameOrigin(f.origin) }

        return w
    }

    // MARK: - 私有：旧 UI 模式下置前已有主窗口

    /// 把已有的主窗口置前（旧 UI 模式专用；不创建任何窗口）。
    ///
    /// 【为什么不复用 AppDelegate 那段挑选逻辑】
    /// `AuroraDriveApp.swift:444-476` 的挑选逻辑带「关闭退化空壳窗口」的副作用，
    /// 那是启动期才该做的事；这里只需要「找到并置前」，不应重复执行清理。
    /// 故这里是一个**只读、无副作用**的轻量查找：可见、非辅助窗口、非退化尺寸，
    /// 取面积最大者即主窗口。
    ///
    /// - Returns: 是否找到并置前。
    private func bringExistingMainWindowToFront() -> Bool {
        // 辅助窗口/本门面窗口一律排除。
        // 注意：这里列的是「不应当作主窗口」的 ID 前缀式枚举，
        // 比 AppDelegate 的白名单更宽松（那里是跳过清单，这里是候选排除清单）。
        let excludedIDs: Set<String> = [
            "AuroraAuxHUD", "AuroraAuxAnchor", "AuroraAuxMap", "AuroraAuxESP",
            CloudGameWindow.identifier, Self.windowIdentifier,
        ]

        let candidates = NSApp.windows.filter { w in
            guard w.isVisible else { return false }
            if let id = w.identifier?.rawValue, excludedIDs.contains(id) { return false }
            // 退化判据与 AppDelegate 保持一致（但不关闭它们，只排除）
            if w.frame.height < 160 { return false }
            if w.frame.width < 300 && w.frame.height < 300 { return false }
            return true
        }

        guard let main = candidates.max(by: {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }) else {
            print("[LegacyPortal] 旧 UI 模式：未找到可置前的主窗口")
            return false
        }

        main.makeKeyAndOrderFront(nil)
        print("[LegacyPortal] 旧 UI 模式：已置前已有主窗口 "
              + "\(Int(main.frame.width))x\(Int(main.frame.height))")
        return main.isVisible
    }
}
