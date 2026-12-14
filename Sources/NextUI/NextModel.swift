// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NextModel.swift — 新 UI 的状态与演示数据（唯一数据源）
//
//  【边界】全部为内存 Mock，只驱动界面。不接驾驶/定位/训练/Anomaly。
//    真实接线点统一以 `// WIRE:` 标注。
//  【状态事实】档位三档 e2e/yolo/rule（脱困档已删）；黄金分割布局；
//    决策日志窗口承载模型各阶段输出（V3/STM/DET/MSK/CTL/LOC/NAV/RUL/LIM）。

import SwiftUI
import Observation

// MARK: - 页面 / 抽屉

public enum NXPage: Equatable {
    case hub, drive
}

public enum NXDrawer: String, CaseIterable, Identifiable {
    case anomaly, assist, map, nav, record, diag, settings
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .anomaly: "Anomaly · 子仓库"
        case .assist: "游戏辅助 · 技能"
        case .map: "地图与定位"
        // 【task-44】.nav 抽屉已废弃：原内容全为假数据（假终点距离/假任务目标/
        //   假诊断读数），入口按钮已删、内容分支已改为 EmptyView。
        //   此处保留 case 仅为 switch 完备性，标题置空避免任何 UI 再显示它。
        case .nav: ""
        case .record: "录制"
        case .diag: "诊断"
        case .settings: "设置"
        }
    }
    public var icon: String {
        switch self {
        case .anomaly: "square.stack.3d.up"
        case .assist: "sparkles"
        case .map: "map"
        case .nav: "flag"
        case .record: "record.circle"
        case .diag: "waveform.path.ecg"
        case .settings: "slider.horizontal.3"
        }
    }
}

// MARK: - 驾驶档位

public enum NXDriveMode: String, CaseIterable, Identifiable {
    case e2e, yolo, rule
    public var id: String { rawValue }
    public var title: String {
        switch self { case .e2e: "端到端"; case .yolo: "YOLO"; case .rule: "规则" }
    }
    public var color: Color {
        switch self { case .e2e: NXColor.accent; case .yolo: NXColor.amber; case .rule: NXColor.auroraViolet }
    }
}

// MARK: - 数据模型

public struct NXLogLine: Identifiable {
    public let id = UUID()
    public let time: String
    public let tag: String
    public let tagColor: Color
    public let text: String
}

public struct NXRegion: Identifiable, Hashable {
    public let id = UUID()
    public let name: String
    public let points: Int
}

public struct NXBarItem: Identifiable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let icon: String
    public let chips: [String]
    public let status: String
    public let statusColor: Color
}

public struct NXSkill: Identifiable {
    public let id = UUID()
    public let name: String
    public let detail: String
    public let ported: Bool
    public var enabled: Bool
}

// MARK: - 全局模型

@Observable
public final class NXModel {
    // 页面与浮层
    public var page: NXPage = .hub
    public var drawer: NXDrawer? = nil
    public var showMap = false

    /// Anomaly 大抽屉（占满整个窗口）。
    ///
    /// 【为什么不复用 `drawer`]】`drawer` 驱动的是 336pt 窄抽屉浮层
    /// （`NXRootView` 里 `.frame(width: NXMetrics.drawerWidth)` + `.transition(.move)`），
    /// 那套几何对 6 个抽屉共用。Anomaly 改成整窗大抽屉后若仍写 `drawer = .anomaly`，
    /// 会被硬套成 336pt 窄条 —— 正是本次要拆掉的东西。故独立成第二个浮层状态，
    /// 窄抽屉那条链路一行不改。
    public var anomalyFull = false

    // 驾驶
    /// ⚠️ 仅供预览/演示。真实驾驶态请读 `NXHubLiveData.isDriving`
    /// （由主 target 注入的 `NXPanelHooks.isDriving` 每 250ms 实时回读 `DriveState.isDriving`）。
    /// 本字段与引擎无关：真实启动后它仍为 false，用它会显示错误的「已停止」。
    public var driving = false
    public var mode: NXDriveMode = .e2e
    public var modeLocked = false
    /// nil = 无有效读数（真实模式下由 NXDriveSource 提供；UI 显示 "—"）。
    /// 预览模式（无 source）仍以 0/42 的 Mock 值驱动，保证视觉基线不变。
    public var speed: Int? = 0
    public var speedLimit = 60
    // 健康度：**本模型不设该字段**。引擎侧没有真实 health 通道 ——
    //   帧通道 header（偏移 0–132）无 health 字段，引擎 status JSON 也没有，
    //   `DriveState.health` 是主 target 进程内字段，跨进程读不到。
    //   因此 UI 如实显示「—」（见 NextHubView 顶栏），不保留任何看起来像真实值的默认数字。
    // 帧率：**本模型不设该字段**。NextUI 的帧率显示全部走
    //   `NXFrameProbe` / `source.fps`（见 NextHubView、NextDriveView），
    //   本模型的 Mock 值无人读取，故删除，避免出现「看起来像真实帧率」的默认数字。
    public var takeover = false
    public var recording = false
    /// 捕获源描述。**默认空态 "—"**，不再硬编码窗口尺寸。
    ///
    /// 【真实来源】主 target 的 `DriveState.captureModeDescription`
    ///   （`AuroraDriveApp.swift:7342`）：它读真实的 `captureMode`
    ///   （fullScreen / window(id)）、`capturableWindows` 的 `displayLabel`
    ///   与 `captureEngine.excludedOwnWindowCount`，是**真实检测结果**。
    ///   接线后由 `NXDriveSourceAdapter.captureSourceLabel` 提供；
    ///   未接线时本字段只是预览占位，故给空态而不是伪造的窗口尺寸。
    public var captureSource = "—"
    // 定位锁定：**本模型不设该字段**。全 NextUI 无任何引用，
    //   保留一个恒为 true 的默认值只会让读者误以为存在真实定位状态。
    public var region = "新赫兰德"

    // 设置
    public var devMode = false
    public var showDetBoxes = true
    public var espDiag = false
    public var equipDiag = false
    public var logLevel = "INFO"
    public var upscale = true
    public var perfGuard = true

    /// 决策日志。**初始为空** —— 不再预置任何 Mock 行。
    ///
    /// 【为什么清空】旧版这里硬编码了 10 条带时间戳、定位坐标、推理数值的假日志，
    ///   看起来像真实遥测，与「清零假值」的验收口径直接冲突，故整组删除。
    ///   真实日志由主 target 的 `NXLogTap` 旁路提供（见 NextUIBridge.swift）；
    ///   未接线时就是空数组，视图各自显示空态/「—」。
    public var logs: [NXLogLine] = []

    // 首页三条长条
    public var bars: [NXBarItem] = [
        .init(id: "assist", title: "游戏辅助", subtitle: "自动化技能", icon: "sparkles",
              chips: ["3 / 18 已启用", "自动拾取", "副本", "出租车", "抓娃娃"],
              status: "就绪", statusColor: NXColor.ok),
        .init(id: "anomaly", title: "Anomaly", subtitle: "子仓库 · 插件平台 · 下一阶段重点", icon: "square.stack.3d.up",
              chips: ["40 内建插件", "库存 2,860", "空幕配装", "已连接"],
              status: "已连接 · 3 启用", statusColor: NXColor.ok),
        .init(id: "esp", title: "实体 ESP", subtitle: "游戏画面浮层 · 重要功能", icon: "viewfinder",
              chips: ["最大距离 120m", "危险目标高亮", "不吃鼠标 · 不遮画面"],
              status: "已关闭", statusColor: NXColor.textTertiary)
    ]

    // 地图
    public var regions: [NXRegion] = [
        .init(name: "新赫兰德", points: 455),
        .init(name: "绘空町", points: 492),
        .init(name: "米尔格", points: 457),
        .init(name: "桥间地", points: 416),
        .init(name: "泊暮区", points: 378),
        // 全地图 = `models/map_locations.json` 的 `locations` 实际条数（实测 2860）。
        // 其余五个区域点数与 JSON 的 district 统计逐一吻合（455/492/457/416/378）。
        .init(name: "全地图", points: 2860)
    ]
    public var selectedRegion: String? = "新赫兰德"

    // 技能
    public var skills: [NXSkill] = [
        .init(name: "自动登录", detail: "启动到进游戏", ported: true, enabled: false),
        .init(name: "车况报告", detail: "读速度/档位/定位", ported: true, enabled: true),
        .init(name: "开始录制", detail: "抽帧录制", ported: true, enabled: false),
        .init(name: "规划路线", detail: "地图选点", ported: true, enabled: false),
        .init(name: "自动拾取", detail: "资源点", ported: true, enabled: true),
        .init(name: "粉爪战利品", detail: "macOS 侧待移植", ported: false, enabled: false),
        .init(name: "节奏大师", detail: "macOS 侧待移植", ported: false, enabled: false)
    ]

    /// 录制片段列表。**初始为空** —— 不再硬编码片段名。
    ///
    /// 【为什么清空】`recordings/` 目录实测 **0 个文件**，原有两个片段名
    ///   在任何位置都不存在，属编造数据。真实片段应由录制目录实际扫描后填充；
    ///   未实现前保持空数组，视图（NextPanels 的 ForEach）自然显示空态。
    public var clips: [String] = []

    /// Anomaly 后端（只读）：UI 通道 + 装备通道。轮询运行时。
    public let anomaly = NXAnomalyRuntime()

    public init() {
        anomaly.start()
        // `--anomaly-full`：启动即打开 Anomaly 大抽屉。
        //
        // 【为什么需要】装备树状面板只在 Anomaly 大抽屉里（`NextRootView.swift:70`
        // 的 zIndex 40 浮层），正常路径要点「Anomaly」长条才进得去。验收/出图时
        // 若必须人工点击，既无法自动化、也会抢占用户当前的鼠标。
        // 预览程序（`AuroraNextUIPreview`）早已支持同名参数；这里把它补到主程序，
        // 让「真实窗口 + 真实数据」也能一次启动直达，不必模拟点击。
        // 与 `AuroraFlags` 无关：纯启动期一次性状态，不新增任何持久开关。
        if ProcessInfo.processInfo.arguments.contains("--anomaly-full") {
            anomalyFull = true
        }
    }

    deinit {
        anomaly.stop()
    }

    // MARK: 动作（只改 Mock）

    public func log(_ tag: String, _ color: Color, _ text: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        logs.append(NXLogLine(time: f.string(from: Date()), tag: tag, tagColor: color, text: text))
        // 容量与采集端 NXLogTap 的 200 条对齐（原 60 条会让决策日志过早截断）。
        if logs.count > 200 { logs.removeFirst(logs.count - 200) }
    }

    public func toggleDriving() {
        driving.toggle()
        speed = driving ? 42 : 0
        log("STM", driving ? NXColor.ok : NXColor.textTertiary,
            driving ? "开始自动驾驶 · \(mode.title)" : "停止自动驾驶")
    }

    public func selectMode(_ m: NXDriveMode) {
        mode = m
        log("STM", m.color, "手动切换档位 → \(m.title)")
    }

    public func openDrawer(_ d: NXDrawer) {
        // 与大抽屉互斥：两者都是整窗级浮层，同屏会叠成两层。
        // 大抽屉开着时走不到窄抽屉入口（它盖住了首页），
        // 这里只是把「程序化打开」这条路径也堵上。
        if anomalyFull { closeAnomalyFull() }
        drawer = d
    }

    // MARK: Anomaly 大抽屉

    /// 打开大抽屉。窄抽屉与大地图都收掉 —— 三者都是 zIndex 浮层，
    /// 同屏会出现「窄抽屉 + 大地图 + 大抽屉」三层叠加（已知坑），
    /// 故任一时刻最多留一个浮层。
    public func openAnomalyFull() {
        drawer = nil
        showMap = false
        withAnimation(NXAnim.drawerIn) { anomalyFull = true }
    }

    /// 关闭大抽屉：向右滑出后回到首页。
    ///
    /// 【为什么必须包在 withAnimation 里】大抽屉是 `if model.anomalyFull { … }`
    /// 条件挂载 + `.transition(.move(edge: .trailing))`。transition 只在
    /// **带动画事务**的结构变化里才会表现；裸赋值 `anomalyFull = false`
    /// 是无事务变更，视图立刻从层级摘掉 = 硬切。包进 `drawerOut` 事务后，
    /// 卸载动作本身就会播放滑出。
    public func closeAnomalyFull() {
        guard anomalyFull else { return }
        withAnimation(NXAnim.drawerOut) { anomalyFull = false }
    }

    public func toggleRecording() {
        recording.toggle()
        log("REC", NXColor.amber, recording ? "开始录制 · 抽帧 6:1" : "停止录制")
    }
}
