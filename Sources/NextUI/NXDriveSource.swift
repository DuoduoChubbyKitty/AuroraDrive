// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NXDriveSource.swift — NextUI ↔ 真实驾驶状态的桥接协议
//
//  【为什么需要这一层】
//    NextUI 是独立 target（`dependencies` 为空），而真实状态 `DriveState`
//    在主 target 里、且主 target 是 executableTarget —— 两边互相看不见。
//    所以把"UI 需要什么"定义成协议放在 NextUI 侧，由主 target 的 adapter
//    实现（见 `Sources/AuroraDrive/App/NextUIBridge.swift`）。
//
//  【为什么不直接用 @Observable 快照对象】
//    `DriveState` 里 `fps`/`speed`/`frameHost` 是 15Hz 级字段。若把整个快照
//    做成 `@Observable`，每个字段变化都会触发整棵 SwiftUI 树重绘 —— 旧 UI
//    的「349 次刷新 / 69 秒」事故就是这样来的。因此这里用**低频版本号**
//    `stateRevision` 作为唯一变更信号，由 UI 侧定时读、变了才重绘。
//
//  【画面帧为什么不走这个协议】
//    `frameHost` / `upscaleHost` 在 `DriveState` 里标了 `@ObservationIgnored`，
//    每帧 push 一次 CGImage。帧本身绝不能让观察图看见，只能通过
//    `NXFrameSink` 拿到一个 NSView 挂上去，由主 target 直接写 layer.contents。

import Foundation
import CoreGraphics
import AppKit

// MARK: - 驾驶档位
//
// `NXDriveMode` 已存在于 NextModel.swift（UI 自己的三档），此处**不重复声明** ——
// 桥接层直接复用，避免同一个 target 里出现两个同名类型。

// MARK: - 路况
//
// `NXRoadCondition` 与后端 `RoadCondition` 的 6 个 case 一一对应。
// 不复用后端类型是因为 NextUI 看不见主 target 的任何类型。

/// 路况 6 档（由松到紧）。顺序与后端 `RoadCondition` 一致。
public enum NXRoadCondition: String, CaseIterable, Identifiable, Sendable {
    case simple, easy, medium, busy, extreme, off

    public var id: String { rawValue }

    /// 与后端 `RoadCondition.shortName` 逐字一致的短名。
    /// 【为什么在这里重复一遍】桥接层不能 import 主 target；若 UI 需要显示，
    /// 只能由 NextUI 侧提供同义文案。**不作为真实来源** —— 真实来源永远是
    /// 后端的 `shortName`，adapter 若要显示应走协议暴露的字符串。
    public var shortName: String {
        switch self {
        case .simple:  return "不限速"
        case .easy:    return "快速通行"
        case .medium:  return "稳健通行"
        case .busy:    return "谨慎通行"
        case .extreme: return "等待介入"
        case .off:     return "已关闭"
        }
    }
}

// MARK: - 感知档
//
// `NXPerceptionMode` 与后端 `PerceptionMode` 的两档一一对应。
// ⚠️ 语义诚实性（实测取证，2026-12-03）：
//    任务书里提到「引擎侧无实现」，但当前源码 `EngineMain.swift:1002`
//    已有 `applyPerceptionMode(_:isRecording:)`，`:2327` 在 config 分支调用，
//    并在 `:958` 写 `st.perceptionMode`、`:959` 按档位装卸 yolo26s。
//    也就是说**后端已经实现了**，只是有两条挂起路径会让它"没立即生效"：
//      ① 应急接管中（`guard !takeoverActive`）
//      ② 录制中（延迟到 flushPendingTickHz）
//    因此桥接层不做"假装生效"，而是如实把「是否真的生效」暴露给 UI。

public enum NXPerceptionMode: String, CaseIterable, Identifiable, Sendable {
    case ayolom, legacy

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ayolom: return "A 模型"
        case .legacy: return "26S + 光流 + YOLOPX"
        }
    }
}

// MARK: - 值类型

/// 检测框的 UI 形状。归一化坐标，与后端 `Detection` 字段同名同义。
///
/// 【为什么 id 用 UUID 而不是后端 index】后端 `Detection` 没有稳定 id，
/// 每次推理都是一批新实例。UI 侧需要 Identifiable 才能 ForEach，用一次性
/// UUID 即可 —— 但这也意味着**同一目标跨帧不保证同 id**，若将来要做选中态
/// 需要另行设计稳定标识。
public struct NXDetection: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double
    public let label: String
    public let confidence: Double
    public let rawName: String

    public init(id: UUID = UUID(), x: Double, y: Double, width: Double,
                height: Double, label: String, confidence: Double, rawName: String) {
        self.id = id
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.label = label
        self.confidence = confidence
        self.rawName = rawName
    }
}

/// 掩码的 UI 形状。
///
/// ⚠️ **不复制 cells 数组**：后端 `MaskGrid.cells` 典型 160×160 = 25,600 字节，
/// 每次跨 target 拷贝 + 每次重绘都传，成本不可接受。掩码绘制必须走专用的
/// 绘制宿主通道（类似 `NXFrameSink`），本协议只回答"有没有掩码、前景占比多少"。
public struct NXMaskGrid: Equatable, Sendable {
    public let width: Int
    public let height: Int
    /// 前景像素占比 0…1。空掩码为 0。
    public let positiveRatio: Double

    public init(width: Int, height: Int, positiveRatio: Double) {
        self.width = width
        self.height = height
        self.positiveRatio = positiveRatio
    }

    public static let empty = NXMaskGrid(width: 0, height: 0, positiveRatio: 0)
}

// MARK: - 日志

/// 日志条目的 UI 形状（纯数据，**不含 Color**）。
///
/// 【为什么不让主 target 传 Color】`Color` 虽然是 public 类型，但把 UI 主题
/// 色板耦合进日志格式后，改配色就要动主 target。这里只给 tag 文本，
/// 由 NextUI 侧按 tag 自行映射颜色。
///
/// 【为什么 id 是 let UUID】日志是只增流，UI 用它做 ForEach 稳定标识；
/// 每条日志在采集侧（`NXLogTap`）分配一次，跨重绘保持不变。
public struct NXLogEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let time: String
    public let tag: String
    public let text: String

    public init(id: UUID = UUID(), time: String, tag: String, text: String) {
        self.id = id
        self.time = time
        self.tag = tag
        self.text = text
    }
}

// MARK: - 能力状态（诚实暴露后端缺陷）

/// 某一项写操作在**后端**是否真的可落地。
///
/// 【为什么需要】
///   后端的写方法大量返回 `Void`，且存在"静默失败"：`startDriving()` 权限不足
///   只设 `driveStatus` 就 return；`pushConfig` 在引擎未连接时静默丢弃；
///   `applyPerceptionMode` 在应急/录制中会挂起。
///   桥接层不能把这些伪装成成功 —— 那会重演 2026-10-02「日志写成功但实际没发」
///   的事故。UI 需要看到"为什么没生效"。
public enum NXCapabilityStatus: Equatable, Sendable {
    /// 后端已实现，且当前前置条件满足。
    case available
    /// 后端已实现，但当前有前置条件挡住（例：引擎未连接、应急接管中、录制中）。
    case blocked(reason: String)
    /// 后端确实没有落地实现（不是"暂时失败"，是"没写"）。
    case notImplemented(reason: String)
}

// MARK: - 画面宿主（第三通道）

/// 画面宿主：**不是 @Observable**，也**不暴露帧数据**。
///
/// NextUI 只负责把 `makeView()` 返回的 NSView 挂到视图上；帧由主 target 的
/// `FrameHost` 每帧直接写进 `layer.contents`，中间不过 SwiftUI diff。
///
/// 返回 `NSView` 而非 `MTKView`：让 NextUI 不必依赖 MetalKit。
@MainActor
public protocol NXFrameSink: AnyObject {
    /// 返回一个可挂载的 NSView。同一 sink 多次调用必须返回同一个视图（幂等）。
    func makeView() -> NSView
}

/// 插帧/超分宿主，同上。
@MainActor
public protocol NXUpscaleFrameSink: AnyObject {
    func makeView() -> NSView
    var isAvailable: Bool { get }
}

// MARK: - 主协议

/// NextUI 侧对"真实驾驶状态"的全部需求面。
///
/// 实现方：主 target 的 `NXDriveSourceAdapter`（包装 `DriveState.shared`）。
/// 所有成员均为 `@MainActor`，因为唯一的真实实现运行在主线程。
@MainActor
public protocol NXDriveSource: AnyObject {

    // ── 变更信号 ──────────────────────────────────────────────
    /// 低频状态版本号。实现方在检测到字段真的变化时自增；
    /// UI 侧以 4–10Hz 的节奏读它，只在版本变化时同步 + 重绘。
    ///
    /// 【为什么不在每个属性 get 里自增】SwiftUI 会对 body 多次求值，
    /// 在 get 里写状态会形成「读 → 改 → 再读」的循环。
    var stateRevision: UInt64 { get }

    // ── 首页 Hub ──────────────────────────────────────────────
    var isDriving: Bool { get }
    var driveMode: NXDriveMode { get }

    /// nil = 无有效读数（UI 显示 "—"）。
    /// 后端 `speedKmh` 在引擎未上报时是 **-1 哨兵**，不能当真实速度显示。
    var speedKmh: Double? { get }

    /// nil = 引擎未上报（UI 显示 "—"）。
    /// 后端 `confidence` 为 0 表示"还没量到"，不是"置信度真的是 0"。
    var confidence: Double? { get }

    /// nil = 尚未测量（UI 显示 "—"）。后端 0 = 未测量。
    var fps: Double? { get }

    /// 未定位时后端返回 "未知区域"（不是空串）。
    var regionName: String { get }

    /// 决策日志。后端 `DriveState` **没有**日志数组，由 `LogSink` 旁路采集
    /// （见 `NXLogTap`）。采集未就绪时返回空数组，不返回假数据。
    var recentLogs: [NXLogEntry] { get }

    // ── 驾驶台 ────────────────────────────────────────────────
    var isRecording: Bool { get }

    /// 限速。**采用后端真实范围 20…200**（`ControlWiring.swift:185`
    /// `speedLimitRange`），而不是 NextUI 原有的 20…120 ——
    /// 否则用户在 121…200 区间的既有设置会被 UI 显示成拖不到的值。
    var speedLimitKmh: Double { get }

    var roadCondition: NXRoadCondition { get }
    var takeoverActive: Bool { get }
    var captureSourceLabel: String { get }

    // ── 感知 / 画面（低频描述，不含帧本身）─────────────────────
    var detectionCount: Int { get }
    var detections: [NXDetection] { get }
    var drivableMask: NXMaskGrid { get }
    var laneMask: NXMaskGrid { get }
    var perceptionMode: NXPerceptionMode { get }

    /// 源画面尺寸。可进观察图（低频、仅尺寸变化时写）。
    var screenSize: CGSize? { get }

    // ── 画面宿主（第三通道）───────────────────────────────────
    /// 游戏画面宿主。**不是 @Observable**，帧数据不经过协议。
    var frameSink: (any NXFrameSink)? { get }

    /// 插帧/超分宿主。后端 `upscaleSupported == false` 时返回 nil。
    var upscaleSink: (any NXUpscaleFrameSink)? { get }

    // ── 写操作（具名方法，不是通用 setter）─────────────────────
    //
    // 【为什么必须是具名方法】见设计文档 §4.3：
    //   ① 类型安全：每个字段合法范围不同（限速 20…200、路况 6 档）
    //   ② 能表达成对副作用：专家模式/字形模式改完必须 pushConfig
    //   ③ 与现有代码风格一致：`ControlWiring.swift` 本来就是具名方法
    //
    // 【为什么有些方法内部不能再包 pushConfig】见实现处逐条注释。

    func setDriving(_ on: Bool)
    func selectGear(_ mode: NXDriveMode)
    func applyRoadCondition(_ condition: NXRoadCondition)
    func setSpeedLimit(_ kmh: Double)
    func setRecording(_ on: Bool)
    func setUpscale(_ on: Bool)
    func setExpertMode(_ on: Bool)
    func setGlyphMode(_ on: Bool)
    func setPerceptionMode(_ mode: NXPerceptionMode)

    /// 用户确认接管（释放应急让位）。
    func acknowledgeTakeover()

    // ── 能力状态（诚实暴露，见 NXCapabilityStatus）──────────────
    /// 感知档切换当前是否**真的**能立即生效。
    var perceptionModeCapability: NXCapabilityStatus { get }

    /// 引擎连接状态。`false` 时所有 pushConfig 类写操作都是"本地改、下发丢"。
    var engineConnected: Bool { get }
}
