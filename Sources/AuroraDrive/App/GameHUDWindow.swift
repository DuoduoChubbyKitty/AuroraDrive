// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later

// ============================================================================
//  GameHUDWindow.swift — 游戏画面左上角帧率 HUD（绿色字、两行对齐）
//
//  用途（双重）：
//   1) 实用：游戏全屏时实时显示「辅助帧率（AuroraDrive 处理帧率）」与
//      「游戏帧率（ScreenCaptureKit 实际捕获到的合成帧率）」两行数据，
//      用来判断 Game Mode 是否在压制本进程（掉到个位数 = 被压制）。
//   2) 对抗 Game Mode：一个持续可见的真实窗口比 1×1 隐形锚点更难被
//      gamepolicyd 归入「无可见窗口的纯后台」桶（Game Mode 会压制后台任务）。
//
//  关键实现：
//    · window level = .screenSaver —— 压过游戏全屏窗口
//    · collectionBehavior 含 .fullScreenAuxiliary —— 游戏进全屏 Space 后依然可见
//    · ignoresMouseEvents = true —— 绝不拦截游戏操作
//    · 绿色等宽字 + 左上角小底板 —— HUD 风格且在任何画面上可读
//
//  【2026-12-19：ESP 框并入同一窗口】
//  用户要求把 ESP 实体框画在「帧率浮层同一层」，不要再另开一个全屏透明窗口。
//  因此本类支持把 ESP 画布作为**同一 NSWindow 的透明子层**挂进来：
//    · 无 ESP 数据时：窗口仍是左上角 168×46 的小块（行为与改动前一致）。
//    · 收到 ESP 帧时：窗口扩到主屏尺寸，透明背景上画框；帧率文字仍留在
//      左上角的小底板上，可读性不变。
//    · 通道断开/数据过期：窗口收回 168×46，不残留任何透明全屏层。
//  ⚠️ 红线：窗口 backgroundColor 必须是 .clear（不是半透明黑）—— 展开成全屏时
//     半透明黑底等于给整块屏幕蒙一层灰。底板只属于左上角那一小块。
// ============================================================================

import AppKit
import AuroraNextUI

/// 永不成为 key window 的无边框窗口。
///
/// 为什么需要显式覆写：NSWindow 的 `canBecomeKey` 默认对无边框窗口是 true，
/// 只要某处误调 `makeKey`/`makeKeyAndOrderFront`，它就会抢走游戏键盘输入。
/// 本 HUD/ESP 层只负责显示，绝不能接收键盘或焦点，因此直接钉死 false。
final class PassThroughHUDWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 帧率 HUD 浮层（游戏画面上方），可选承载 ESP 框画布。
@MainActor
final class GameHUDWindow {

    private var window: NSWindow?
    private var label: NSTextField?
    /// 左上角帧率文字的小底板（半透明黑只在它上面，不在整窗上）。
    private var plate: NSView?
    /// 由 ESP 浮层挂进来的透明画布（无 ESP 时为 nil）。
    private var espContent: NSView?
    private var updateTimer: Timer?
    /// Space 切换通知观察者：macOS 27.0.1 上 canJoinAllSpaces 窗口可能
    /// 不自动加入新激活的全屏 Space（实测：游戏全屏后 HUD onscreen=-1）。
    /// 监听 Space 变化，在切换后重设 collectionBehavior 并重新置顶。
    private var spaceObserver: NSObjectProtocol?

    /// HUD 紧凑尺寸：够放两行等宽字。
    static let compactSize = NSSize(width: 168, height: 46)
    /// 左上角内缩（点）。
    static let screenInset: CGFloat = 8

    /// 两行数据的取值闭包（由调用方提供，避免此处依赖具体引擎内部）
    var fpsProvider: (() -> (assist: Double, game: Double))?

    /// HUD 是否已安装
    var isInstalled: Bool { window != nil }
    /// 供 ESP 浮层把画布挂到同一窗口（不新建窗口）。
    var hostWindow: NSWindow? { window }
    /// 是否已挂 ESP 画布。
    var hasESPContent: Bool { espContent != nil }
    /// 窗口当前是否因 ESP 展开成全屏尺寸。
    private(set) var isESPExpanded = false

    /// 当前窗口可见性（诊断用）
    var debugState: String {
        guard let w = window else { return "未安装" }
        return "visible=\(w.isVisible) level=\(w.level.rawValue) frame=\(w.frame) "
            + "espExpanded=\(isESPExpanded) espContent=\(espContent != nil)"
    }

    /// 安装 HUD（幂等：重复调用只更新一次）
    /// - Parameter corner: 屏幕角（默认左上角，符合用户要求）
    func install() {
        if window != nil { return }
        // 自我保护：没有 NSApplication UI 上下文时绝不创建窗口。
        // 引擎进程（--engine）会创建 DriveState，若在其内建窗会崩 AppKit
        // （NSViewSetCurrentlyBuildingLayerTreeForDisplay assertion）。
        guard NSApp != nil else {
            print("[HUD] 无 NSApplication 上下文（引擎进程）→ 跳过 HUD 安装")
            return
        }

        let size = Self.compactSize
        let win = PassThroughHUDWindow(contentRect: NSRect(x: 0, y: 0, width: size.width, height: size.height),
                                       styleMask: [.borderless, .nonactivatingPanel],
                                       backing: .buffered,
                                       defer: false)
        // 标识为「有意创建的辅助窗口」：主窗口置前逻辑会跳过所有带此标识的窗口，
        // 避免把 HUD 误判成退化空壳而关掉。
        win.identifier = NSUserInterfaceItemIdentifier("AuroraAuxHUD")
        win.isOpaque = false
        // ★ 整窗必须透明：ESP 展开时窗口会铺满主屏，半透明黑底会蒙住整块屏幕。
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true          // 绝不拦截游戏点击
        win.isMovable = false
        // NSPanel 必须：不因 app 失活而隐藏（游戏全屏时我们的 app 不是前台）
        win.hidesOnDeactivate = false
        win.becomesKeyOnlyIfNeeded = true
        win.isFloatingPanel = true
        win.level = .screenSaver               // ★ 压过全屏游戏
        win.collectionBehavior = [.canJoinAllSpaces,
                                  .stationary,
                                  .ignoresCycle,
                                  .fullScreenAuxiliary]   // ★ 跟随游戏全屏 Space

        // 内容容器：ESP 画布铺满（在下），帧率底板固定左上角（在上）。
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.autoresizingMask = [.width, .height]

        // 左上角小底板：半透明黑只在这里，保证绿字在任何画面上可读。
        let plate = NSView(frame: NSRect(origin: .zero, size: size))
        plate.wantsLayer = true
        plate.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        plate.layer?.cornerRadius = 4
        plate.autoresizingMask = []

        // 绿色等宽两行
        let tf = NSTextField(labelWithString: "辅助帧率  --\n游戏帧率  --")
        tf.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .bold)
        tf.textColor = NSColor(calibratedRed: 0.20, green: 1.0, blue: 0.35, alpha: 1.0)  // 荧光绿
        tf.backgroundColor = .clear
        tf.drawsBackground = false
        tf.isBordered = false
        tf.isEditable = false
        tf.isSelectable = false
        tf.alignment = .left
        tf.maximumNumberOfLines = 2
        tf.frame = NSRect(x: 6, y: 4, width: size.width - 12, height: size.height - 8)
        plate.addSubview(tf)
        container.addSubview(plate)

        win.contentView = container
        Self.placeWindowCompact(win)
        Self.placePlate(plate, in: container.bounds)

        win.orderFrontRegardless()
        window = win
        label = tf
        self.plate = plate

        // 2Hz 刷新（HUD 数字不需要更快；低刷新也顺带减少自身唤醒）
        let t = Timer(fire: NXClock.nextBoundary(0.5), interval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(t, forMode: .common)
        updateTimer = t

        // ── Space 切换自愈（macOS 27.0.1 实测必需）──
        // canJoinAllSpaces + fullScreenAuxiliary 在 Apple 文档里应该让窗口
        // 出现在其他 app 的全屏 Space 里，但 macOS 27.0.1 实测（2026-12-20，
        // 游戏 1.6.1 全屏后 HUD onscreen=-1）表明窗口不会自动加入。
        // 修复：在 Space 切换后重设 collectionBehavior（触发 WindowServer
        // 重新评估该窗口的 Space 成员资格）并 orderFrontRegardless 强制置顶。
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reassertSpaceMembership()
            }
        }
        refresh()
    }

    /// 卸载（停止定时器并关窗）
    func uninstall() {
        updateTimer?.invalidate()
        updateTimer = nil
        if let observer = spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            spaceObserver = nil
        }
        window?.orderOut(nil)
        window = nil
        label = nil
        plate = nil
        espContent = nil
        isESPExpanded = false
    }

    // MARK: - ESP 画布嵌入（同一窗口，不新建）

    /// 把 ESP 画布挂到本窗口的透明子层（在帧率底板之下）。
    ///
    /// 这是「ESP 框与帧率浮层同一层」的实现点：只有一个 NSWindow，
    /// 画布是它的子视图，因此不存在第二个全屏透明窗口。
    @discardableResult
    func attachESPContent(_ view: NSView) -> Bool {
        guard let win = window, let container = win.contentView else { return false }
        espContent?.removeFromSuperview()
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view, positioned: .below, relativeTo: plate)
        espContent = view
        return true
    }

    /// 移除 ESP 画布并收回紧凑尺寸（通道断开/功能关闭时调用）。
    func detachESPContent() {
        // 顺序很重要：先收回窗口尺寸，再移除画布。
        // `setESPExpanded` 以 `espContent != nil` 作为「可展开/可收回」的前提；
        // 若先把 espContent 置空，收回会被 guard 拦掉，窗口就永远停在
        // 全屏尺寸 —— 那正是「一个常驻透明全屏窗」的红线状态。
        setESPExpanded(false)
        espContent?.removeFromSuperview()
        espContent = nil
        // 兜底：即使 setESPExpanded 因状态已同步而提前返回，也强制回到紧凑尺寸。
        if let win = window { Self.placeWindowCompact(win) }
        isESPExpanded = false
    }

    /// 展开/收回窗口：展开时铺满主屏（透明背景），收回时回到左上角 168×46。
    ///
    /// 只在**真正有 ESP 帧**时展开；无数据时保持原来的小 HUD，
    /// 这样不会出现「一个透明全屏窗口一直挂着」的状态。
    func setESPExpanded(_ expanded: Bool) {
        guard let win = window, espContent != nil else { return }
        guard expanded != isESPExpanded else { return }
        if expanded {
            let display = CGDisplayBounds(CGMainDisplayID())
            win.setFrame(display, display: false)
            if let container = win.contentView, let plate {
                Self.placePlate(plate, in: container.bounds)
            }
            isESPExpanded = true
        } else {
            Self.placeWindowCompact(win)
            if let container = win.contentView, let plate {
                Self.placePlate(plate, in: container.bounds)
            }
            isESPExpanded = false
        }
        // 展开/收回后仍要保证置顶且不拦截鼠标。
        win.orderFrontRegardless()
    }

    /// 展开态下显示器分辨率/热插拔变化时重新贴边（每帧 O(1) 比较）。
    ///
    /// 为什么需要：展开后窗口覆盖主屏；若用户改分辨率或换显示器，
    /// 旧 frame 会让画布与 CGDisplayBounds 错位（框整体偏半屏）。
    func syncExpandedFrameIfNeeded() {
        guard isESPExpanded, let win = window else { return }
        let display = CGDisplayBounds(CGMainDisplayID())
        guard win.frame != display else { return }
        win.setFrame(display, display: false)
        if let container = win.contentView, let plate {
            Self.placePlate(plate, in: container.bounds)
        }
    }

    /// Space 切换后重新断言窗口的全屏 Space 成员资格。
    ///
    /// macOS 27.0.1 实测：`canJoinAllSpaces + fullScreenAuxiliary` 不会自动把
    /// 窗口放进新激活的全屏 Space（游戏 1.6.1 全屏后 HUD onscreen=-1）。
    /// 立即重设一次不够 —— 通知可能在 Space 过渡完成之前到达；这里在
    /// +0s / +0.3s / +1.0s 三个时点各重设一次，覆盖过渡窗口期。
    /// 同时移除 `.stationary`（实测候选：stationary 可能把窗口"钉"在
    /// 切换前的 Space 坐标系上，阻止它加入新 Space）。
    private func reassertSpaceMembership() {
        guard let win = self.window else { return }
        let reapply = { [weak self] (tag: String) in
            guard let self, let w = self.window else { return }
            w.collectionBehavior = []
            w.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle, .fullScreenAuxiliary]
            w.orderFrontRegardless()
            if AuroraFlags.espDiag {
                print("[HUD] Space 重设(\(tag)) frame=\(w.frame) level=\(w.level.rawValue)")
            }
        }
        reapply("immediate")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { reapply("+0.3s") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { reapply("+1.0s") }
    }

    /// 紧凑窗口放到主屏左上角（用 CGDisplay 取主屏全尺寸，不受 app 激活状态影响）。
    private static func placeWindowCompact(_ win: NSWindow) {
        let b = CGDisplayBounds(CGMainDisplayID())
        win.setFrame(NSRect(x: b.minX + screenInset,
                            y: b.maxY - compactSize.height - screenInset,
                            width: compactSize.width,
                            height: compactSize.height),
                     display: false)
    }

    /// 底板固定在内容区左上角（NSView 原点在左下，故 y 用高度换算）。
    ///
    /// 注意：内缩量只在**内容区**内算一次 —— 紧凑窗口本身已经整体放在
    /// 「屏幕左上角 + 8pt」处，若这里再加 8pt 会让底板被窗口裁掉下沿。
    private static func placePlate(_ plate: NSView, in bounds: NSRect) {
        let inset: CGFloat = isExpandedBounds(bounds) ? screenInset : 0
        plate.frame = NSRect(x: inset,
                             y: bounds.height - compactSize.height - inset,
                             width: compactSize.width,
                             height: compactSize.height)
    }

    /// 内容区是否处于「全屏展开」尺寸（紧凑窗口是 168×46）。
    private static func isExpandedBounds(_ bounds: NSRect) -> Bool {
        bounds.width > compactSize.width + 1 || bounds.height > compactSize.height + 1
    }

    /// 刷新两行文本（等宽对齐：左列标签同宽，右侧数字同宽）
    private func refresh() {
        // 层级自愈：窗口被系统移出（Space 切换 / 游戏全屏后层级被压 / 被其他
        // app 强占）时补回置顶。旧独立 ESP 浮层每帧做同样的事（ESPOverlayWindow
        // .refresh 的 `if !win.isVisible { win.orderFrontRegardless() }`，其注释
        // 即为此场景写的）；2026-12-19 起 ESP 画布并入本窗口，自愈责任随之
        // 并到这里。先比后写：窗口可见时零窗口操作。
        if let w = window, !w.isVisible { w.orderFrontRegardless() }
        guard let label, let provider = fpsProvider else { return }
        let v = provider()
        let a = v.assist >= 0 ? String(format: "%5.1f", v.assist) : "  -- "
        let g = v.game >= 0 ? String(format: "%5.1f", v.game) : "  -- "
        // 两行结构完全一致 → 天然左对齐
        let text = "辅助帧率 \(a)\n游戏帧率 \(g)"
        if label.stringValue != text { label.stringValue = text }
    }
}
