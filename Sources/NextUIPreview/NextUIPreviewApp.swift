// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NextUIPreviewApp.swift — 新 UI 独立预览入口
//
//  只用于预览新 UI，与主工程隔离：不抓屏、不推理、不注入。
//  Anomaly 后端通道是只读的（UI 通道 / 装备通道），预览时也会尝试连接。
//  运行窗口：swift run AuroraNextUIPreview
//  离屏出图：AuroraNextUIPreview --shot /tmp/nextui.png [--drawer map] [--size 1280x800]

import SwiftUI
import AppKit
import Foundation
import Darwin
import AuroraNextUI

@main
struct NextUIPreviewApp: App {
    @NSApplicationDelegateAdaptor(NXPreviewDelegate.self) var delegate
    var body: some Scene {
        WindowGroup("AuroraDrive · 新 UI") {
            NXRootView()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
    }
}

final class NXPreviewDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = ProcessInfo.processInfo.arguments

        // 【离屏出图不得抢焦点、不得弹窗】
        // --shot 是离屏出图模式：ImageRenderer 直接渲染进内存，根本不需要窗口。
        // 之前这里无条件 NSApp.activate(ignoringOtherApps: true)，导致每次有人出图，
        // 用户屏幕上都会闪一个窗口再被 terminate 关掉（用户反馈"窗口一秒退出"）。
        // 现在：离屏模式转后台附属进程且不激活；只有普通 GUI 预览才激活到前台。
        let isHeadlessShot = args.contains("--shot")
        if !isHeadlessShot {
            // 预览程序是独立进程，没有主 target 的闭包注入。这里在启动时
            // 把「权限探测 + 提权安装」两个闭包写进 NXPanelHooks，让小药丸
            // 显示真实状态而非「预览无数据源」。
            NXPreviewPrivilege.install()
        }
        if isHeadlessShot {
            NSApp.setActivationPolicy(.accessory)
            // 仅改 activationPolicy 仍会创建 WindowGroup 的窗口（不抢焦点但用户看得见）。
            // 离屏出图完全不依赖窗口，这里把窗口全部收起，确保出图过程对用户完全无感。
            // 异步：WindowGroup 的窗口在 didFinishLaunching 之后才建出来，同步遍历会漏掉。
            DispatchQueue.main.async {
                NSApp.windows.forEach { $0.orderOut(nil) }
            }
        } else {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }

        guard let idx = args.firstIndex(of: "--shot"), args.count > idx + 1 else { return }
        let path = args[idx + 1]

        var drawer: NXDrawer? = nil
        if let di = args.firstIndex(of: "--drawer"), args.count > di + 1 {
            drawer = NXDrawer(rawValue: args[di + 1])
        }

        // --size WIDTHxHEIGHT：离屏验证不同窗口尺寸下的自适应布局，缺省保持 1280x800。
        // 非法值必须明确失败：静默回退会产出尺寸不符的图，调用方无法分辨真假。
        var shotSize = CGSize(width: 1280, height: 800)
        if let si = args.firstIndex(of: "--size") {
            guard args.count > si + 1 else {
                FileHandle.standardError.write(Data("error: --size requires WIDTHxHEIGHT (e.g. 1280x800)\n".utf8))
                exit(2)
            }
            let raw = args[si + 1]
            let parts = raw.lowercased().split(separator: "x")
            guard parts.count == 2,
                  let width = Double(parts[0]), let height = Double(parts[1]),
                  width > 0, height > 0 else {
                FileHandle.standardError.write(Data("error: invalid --size '\(raw)', expected WIDTHxHEIGHT with positive numbers\n".utf8))
                exit(2)
            }
            shotSize = CGSize(width: width, height: height)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            // --bgonly：只渲染背景层，供视觉真值做「无 UI 遮挡」的逐点比对。
            let isBackgroundOnly = args.contains("--bgonly")

            // 地图覆盖层要读真实数据；ImageRenderer 不触发 onAppear，
            // 必须在这里同步预载，否则出图会是空画布（假失败）。
            let wantsMap = args.contains("--map")
            if wantsMap && !isBackgroundOnly { NXMapPreload.run() }

            let renderedContent: AnyView
            if isBackgroundOnly {
                renderedContent = AnyView(
                    NXAuroraBackground()
                        .frame(width: shotSize.width, height: shotSize.height)
                )
            } else {
                let model = NXModel()
                model.drawer = drawer
                if args.contains("--drive") { model.page = .drive }
                if wantsMap { model.showMap = true }
                // --anomaly-full：出图验证 Anomaly 全窗口大抽屉。
                // 走与真实入口同一个 `openAnomalyFull()`，不旁路设值。
                if args.contains("--anomaly-full") { model.openAnomalyFull() }
                renderedContent = AnyView(
                    NXRootView(model: model)
                        .frame(width: shotSize.width, height: shotSize.height)
                )
            }
            let renderer = ImageRenderer(content: renderedContent)
            renderer.scale = 2.0
            if let image = renderer.nsImage,
               let tiff = image.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
                print("saved \(path)")
            } else {
                print("render failed")
            }
            NSApplication.shared.terminate(nil)
        }
    }
}
