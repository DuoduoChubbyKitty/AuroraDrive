// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NextRootView.swift — 新 UI 根视图（开始界面 ↔ 自动驾驶）
//
//  【结构】
//    开始界面（Hub）：顶栏 → 左预览 + 右决策日志（黄金分割 1.618:1）
//                     → 进入自动驾驶大按钮 → 三条功能长条 → 状态条
//    自动驾驶（Drive）：返回 + 状态 → 大画面（小地图/速度/接管）→ 控制条
//  【进入动效】点预览框或大按钮都先四向汇聚 0.72s，汇聚完再切页。
//  【边界】纯界面，数据来自 NXModel 的 Mock。

import SwiftUI

public struct NXRootView: View {
    @State private var model: NXModel
    @State private var converging = false
    @State private var entering = false

    public init(model: NXModel = NXModel()) {
        _model = State(initialValue: model)
    }

    public var body: some View {
        ZStack {
            NXAuroraBackground()

            Group {
                if model.page == .hub {
                    NXHubView(model: model, converging: converging, onEnter: enterDrive)
                        .transition(.opacity)
                } else {
                    NXDriveView(model: model, onBack: exitDrive)
                        .transition(.opacity)
                }
            }

            // 二级菜单抽屉
            // 顶部对齐：抽屉内容高度超过窗口时，默认 .center 会上下对称溢出，
            // 导致顶部「通道状态」卡被裁到窗口外（用户永远看不到）。
            if let kind = model.drawer {
                HStack(alignment: .top, spacing: 0) {
                    Spacer(minLength: 0)
                    NXDrawerPanel(model: model, kind: kind)
                        .frame(width: NXMetrics.drawerWidth)
                        .frame(maxHeight: .infinity, alignment: .top)
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
                .zIndex(20)
            }

            // 大地图
            if model.showMap {
                NXMapOverlay(model: model) { model.showMap = false }
                    .transition(.opacity)
                    .zIndex(30)
            }

            // Anomaly 大抽屉（占满整个窗口）
            //
            // 【层级】zIndex 40 > 大地图 30 > 窄抽屉 20。Anomaly 不再走窄抽屉那条
            // 链路，`openAnomalyFull()` 会先把窄抽屉与大地图都收掉，所以任一时刻
            // 最多只有一个浮层，不会叠成三层。
            //
            // 【为什么用 .move(edge: .trailing) 而不是 offset 动画】
            // offset 需要先知道窗口宽度（GeometryReader 读首帧可能是 0），
            // `.move` 由 SwiftUI 按视图自身尺寸算位移，整窗铺满时正好是「从右侧整块滑入」。
            // 进出曲线由 `NXModel.open/closeAnomalyFull()` 的事务给出
            // （NXAnim.drawerIn / drawerOut），与四向汇聚同源。
            if model.anomalyFull {
                NXAnomalyFullView(model: model) { model.closeAnomalyFull() }
                    .transition(.move(edge: .trailing))
                    .zIndex(40)
            }
        }
        .animation(.easeInOut(duration: NXMetrics.durBase), value: model.drawer)
        .animation(.easeInOut(duration: 0.18), value: model.showMap)
        .animation(.easeInOut(duration: 0.22), value: model.page)
        // maxWidth/maxHeight: 让根视图跟随窗口放大，而不是停在 ideal 尺寸留下底色死区
        //
        // 【minWidth 必须等于窗口地板 880，不能是 980】窗口的最小尺寸由
        // `App/AuroraDriveApp.swift:1714` 的 `.frame(minWidth: 880, ...)` 给出，
        // 而这里若要求 980，SwiftUI 会按 980 排版整个根视图再居中裁切：
        // 窗口缩到 880 时左右各被切掉 50pt，子视图（如 Anomaly 大抽屉的三列）
        // 即使自身宽度算得完全正确也显示不全。两者必须取同一个值，
        // 否则「布局算对了但看不见」——实测 880 下左列文字被切、右列按钮被切。
        .frame(minWidth: 880, idealWidth: 1200, maxWidth: .infinity,
               minHeight: 729, idealHeight: 800, maxHeight: .infinity)
        .preferredColorScheme(.dark)
    }

    // MARK: 进入 / 返回

    private func enterDrive() {
        guard !entering else { return }
        entering = true
        withAnimation(.timingCurve(0.35, 0, 0.25, 1, duration: NXMetrics.durConverge)) {
            converging = true
        }
        // 汇聚完成后再切页；多留 80ms 让中心爆发收尾
        DispatchQueue.main.asyncAfter(deadline: .now() + NXMetrics.durConverge + 0.08) {
            model.drawer = nil
            // 大抽屉铺满整窗且 zIndex 40，若不收掉会整块盖住四向汇聚与驾驶页。
            model.anomalyFull = false
            model.page = .drive
            converging = false
            entering = false
        }
    }

    private func exitDrive() {
        model.drawer = nil
        model.anomalyFull = false
        model.page = .hub
    }
}
