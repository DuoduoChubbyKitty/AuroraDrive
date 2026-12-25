// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NextUIBridge.swift — NextUI ↔ DriveState 的适配器（桥接层唯一实现）
//
//  【这一层为什么存在】
//    NextUI 是独立 target、看不见 `DriveState`；`DriveState` 在主 target、
//    而主 target 是 executableTarget，NextUI 也不能反向依赖它。
//    只有本文件所在的 target 同时看得见两边，所以 adapter 只能放这里。
//
//  【这一层做什么】
//    把 `DriveState` 的真实字段翻译成 `NXDriveSource` 的形状，写操作**薄转发**
//    到 `DriveState` 已有的方法。这里**不复刻任何业务逻辑** —— 成对副作用
//    （改状态 + pushConfig）已经在 `ControlWiring.swift` / `MissionConsole.swift`
//    里写好，重写一遍必然漂移。
//
//  【这一层不做什么】
//    · 不缓存一份可观察快照（15Hz 字段会拖垮 SwiftUI，见 NXDriveSource 头注释）
//    · 不伪造数据（未上报就返回 nil，让 UI 显示 "—"）
//    · 不假装写操作成功（能力状态如实暴露，见 NXCapabilityStatus）

import AppKit
import MetalKit
import Observation
import AuroraNextUI

// MARK: - 适配器

@MainActor
final class NXDriveSourceAdapter: NXDriveSource {

    /// 进程级单例：与 `DriveState.shared` 同生命周期（每个进程一个）。
    static let shared = NXDriveSourceAdapter(state: .shared)

    private let state: DriveState

    // ── 变更指纹 ──────────────────────────────────────────────
    //
    // 【为什么用指纹而不是监听每个字段】
    //   直接在属性 get 里自增会让 SwiftUI 的多次 body 求值形成读改写循环；
    //   而给每个字段挂 didSet 又要改 DriveState（超出硬边界）。
    //   指纹方案只需一个外部低频调用 `refreshRevision()`，且只比较标量。
    //
    // 【为什么数组只比 count 不比内容】
    //   `displayDetections` 每帧都是新数组，逐元素比较成本高且无意义；
    //   `detectionCount` 变化已能覆盖"数量变了"这一低频语义。真正需要逐帧
    //   刷新的检测框由检测覆盖层自己按帧读，不走 revision。
    private struct Fingerprint: Equatable {
        let isDriving: Bool
        let mode: DriveMode
        let speedTenths: Int
        let confidencePercent: Int
        let fpsTenths: Int
        let region: String
        let isRecording: Bool
        let speedLimitTenths: Int
        let roadCondition: RoadCondition
        let takeover: Bool
        let detectionCount: Int
        let perceptionMode: PerceptionMode
        let screenW: Int
        let screenH: Int
        let logCount: Int
    }

    private var revision: UInt64 = 0
    private var lastFingerprint: Fingerprint?

    init(state: DriveState) {
        self.state = state
        // 初始指纹立刻建立：避免第一次 refresh 因 lastFingerprint == nil 而漏掉
        // "启动时就已经是非默认值"的情形。
        self.lastFingerprint = makeFingerprint()
    }

    // MARK: - 变更信号

    var stateRevision: UInt64 { revision }

    /// 由 UI 侧的低频 timer（建议 4–10Hz）调用。
    /// 只有指纹真的变了才自增版本号 —— 这是"不重绘"的全部来源。
    func refreshRevision() {
        let fp = makeFingerprint()
        guard fp != lastFingerprint else { return }
        lastFingerprint = fp
        revision &+= 1
    }

    private func makeFingerprint() -> Fingerprint {
        Fingerprint(
            isDriving: state.isDriving,
            mode: state.mode,
            // 速度按 0.1 km/h 量化：低于显示精度的抖动不值得触发重绘。
            speedTenths: Int(exactly: (state.speedKmh * 10).rounded()) ?? -1,
            confidencePercent: Int(exactly: (state.confidence * 100).rounded()) ?? 0,
            fpsTenths: Int(exactly: (state.fps * 10).rounded()) ?? 0,
            region: state.regionLabel,
            isRecording: state.isRecording,
            speedLimitTenths: Int(exactly: (state.speedLimit * 10).rounded()) ?? 0,
            roadCondition: state.roadCondition,
            takeover: EmergencyTakeover.shared.userHoldingKey,
            detectionCount: state.detectedBoxCount,
            perceptionMode: state.perceptionMode,
            screenW: Int(exactly: (state.screenSize?.width ?? 0).rounded(.towardZero)) ?? 0,
            screenH: Int(exactly: (state.screenSize?.height ?? 0).rounded(.towardZero)) ?? 0,
            logCount: NXLogTap.shared.count
        )
    }

    // MARK: - 首页 Hub

    var isDriving: Bool { state.isDriving }

    var driveMode: NXDriveMode { NXDriveMode.from(state.mode) }

    /// 后端 `speedKmh` 在引擎未上报时是 **-1 哨兵**（`DriveState.swift:4574`
    /// `remoteSpeedKmh = -1` 初值）；OCR 路径同款约定。小于 0 一律视为"无读数"。
    var speedKmh: Double? {
        let v = state.speedKmh
        return v.isFinite && v >= 0 ? v : nil
    }

    /// 后端 0 表示"引擎尚未上报"（`confidence: Double = 0 // 0~1`），
    /// 不是"置信度真的是 0%"。因此 > 0 才算有效。
    var confidence: Double? {
        state.confidence > 0 && state.confidence <= 1 ? state.confidence : nil
    }

    /// 后端 0 = 尚未测量（`fps: Double = 0`）。
    var fps: Double? {
        state.fps.isFinite && state.fps > 0 ? state.fps : nil
    }

    var regionName: String { state.regionLabel }

    var recentLogs: [NXLogEntry] { NXLogTap.shared.recentEntries }

    // MARK: - 驾驶台

    var isRecording: Bool { state.isRecording }

    var speedLimitKmh: Double { state.speedLimit }

    var roadCondition: NXRoadCondition { NXRoadCondition.from(state.roadCondition) }

    /// 应急接管是独立单例（`EmergencyTakeover`），不是 `DriveState` 的存储属性。
    /// 用 `takeoverActive`（"请接管"横幅）而不是 `userHoldingKey`（用户按住键）
    /// —— 前者才是 UI 要显示的"需要人接管"语义。
    var takeoverActive: Bool { EmergencyTakeover.shared.takeoverActive }

    var captureSourceLabel: String { state.captureModeDescription }

    // MARK: - 感知 / 画面

    var detectionCount: Int { state.detectedBoxCount }

    var detections: [NXDetection] {
        state.displayDetections.map { d in
            NXDetection(
                x: d.x, y: d.y, width: d.width, height: d.height,
                label: d.label.rawValue,
                confidence: d.confidence,
                rawName: d.rawName
            )
        }
    }

    var drivableMask: NXMaskGrid { Self.convert(state.displayDrivableMask) }
    var laneMask: NXMaskGrid { Self.convert(state.displayLaneMask) }

    /// `MaskGrid` → `NXMaskGrid`：只算尺寸与前景占比，不拷贝 cells。
    /// 空掩码（width/height 为 0）直接返回 `.empty`，避免除零。
    private static func convert(_ mask: MaskGrid) -> NXMaskGrid {
        guard mask.width > 0, mask.height > 0 else { return .empty }
        let (total, overflow) = mask.width.multipliedReportingOverflow(by: mask.height)
        guard !overflow, total > 0 else { return .empty }
        return NXMaskGrid(width: mask.width, height: mask.height,
                          positiveRatio: Double(mask.positiveCount) / Double(total))
    }

    var perceptionMode: NXPerceptionMode { NXPerceptionMode.from(state.perceptionMode) }

    /// 普通 `@Observable` 字段（源码注释明确：尺寸变化必须触发观察，
    /// 否则检测框会错位；仅在尺寸变化时写，属低频）。
    var screenSize: CGSize? {
        guard let size = state.screenSize, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return size
    }

    // MARK: - 画面宿主（第三通道）

    /// 每次访问返回**同一个** sink 实例：`makeView()` 的幂等由 sink 自己保证，
    /// 但若每次 new 一个新 sink，新 sink 的 `view` 缓存是空的，会重复 attach。
    private lazy var frameSinkImpl = FrameHostSink(host: state.frameHost)
    private lazy var upscaleSinkImpl = UpscaleHostSink(host: state.upscaleHost)

    var frameSink: (any NXFrameSink)? { frameSinkImpl }

    /// `upscaleSupported == false`（Metal 插帧引擎建不起来）时返回 nil，
    /// 让 UI 走"不可用"分支，而不是挂一个永远黑屏的视图。
    var upscaleSink: (any NXUpscaleFrameSink)? {
        state.upscaleSupported ? upscaleSinkImpl : nil
    }

    // MARK: - 写操作（全部薄转发）

    func setDriving(_ on: Bool) {
        if on { state.startDriving() } else { state.stopDriving() }
    }

    /// ⚠️ `selectGear` 内部**已含** `pushConfig`（`ControlWiring.swift:245`），
    /// 这里绝不能再包一层，否则一次点击下发两次配置。
    func selectGear(_ mode: NXDriveMode) {
        state.selectGear(mode.driveMode)
    }

    /// ⚠️ `applyRoadCondition` 内部**已含** `pushConfig`（`ControlWiring.swift:108`
    /// 用 `defer { pushConfig(...) }`）。不能再包。
    func applyRoadCondition(_ condition: NXRoadCondition) {
        state.applyRoadCondition(condition.roadCondition)
    }

    /// ⚠️ `setSpeedLimit` 内部**已含** `pushConfig`（`ControlWiring.swift:196`）。
    /// 同时它会 clamp 到 20…200 —— 桥接层不再自己 clamp，避免两处规则漂移。
    func setSpeedLimit(_ kmh: Double) {
        guard kmh.isFinite else { return }
        state.setSpeedLimit(kmh, reason: "NextUI 限速滑块")
    }

    /// ⚠️ `isRecording` 的 `didSet`（`AuroraDriveApp.swift:6376`）**自己会**向引擎
    /// 发 `record` 命令。这里只做"值变了才写"，绝不重复下发，否则录两次。
    func setRecording(_ on: Bool) {
        guard state.isRecording != on else { return }
        state.isRecording = on
    }

    /// `setUpscaleEnabled` 内部已处理引擎通知（`:8993`），薄转发即可。
    func setUpscale(_ on: Bool) {
        state.setUpscaleEnabled(on)
    }

    /// ⚠️ **必须成对**：`expertMode` 是纯存储属性，`pushConfig` 不会自动触发。
    /// 原始证据：`MissionConsole.swift:3469`（专家模式）toggle 后紧跟 pushConfig。
    func setExpertMode(_ on: Bool) {
        guard state.expertMode != on else { return }
        state.expertMode = on
        state.pushConfig(reason: "专家模式")
    }

    /// ⚠️ **必须成对**：同专家模式。原始证据：`MissionConsole.swift:3487`。
    func setGlyphMode(_ on: Bool) {
        guard state.glyphMode != on else { return }
        state.glyphMode = on
        state.pushConfig(reason: "字形模式")
    }

    /// `selectPerceptionMode` 内部会在 `changed` 时 `pushConfig`（`:7052`），
    /// 且已处理模型族切换 / yolo26s 装卸 / 预测器清空。薄转发。
    ///
    /// ⚠️ 它**不保证立即生效**：引擎侧 `applyPerceptionMode` 在应急接管或录制中
    /// 会挂起。UI 必须读 `perceptionModeCapability` 才知道当前能不能切。
    func setPerceptionMode(_ mode: NXPerceptionMode) {
        state.selectPerceptionMode(mode.perceptionMode)
    }

    func acknowledgeTakeover() {
        EmergencyTakeover.shared.noteUserKeyUp()
    }

    // MARK: - 能力状态

    /// 感知档能力判定。
    ///
    /// 【实测结论，2026-12-03】
    ///   任务书说「引擎侧无实现」，但源码里 `EngineMain.applyPerceptionMode`
    ///   （`:1002`）确实存在并被 config 分支调用（`:2327`），会写
    ///   `st.perceptionMode`（`:958`）并按档位装卸 yolo26s（`:959`）。
    ///   真正会挡住"立即生效"的是它自己的两条 guard：
    ///     ① 应急接管中 → `return (false, "应急接管进行中…")`
    ///     ② 录制中     → `return (false, "录制中…")`
    ///   所以这里如实映射这两条，而不是笼统地说"没实现"。
    var perceptionModeCapability: NXCapabilityStatus {
        if EmergencyTakeover.shared.takeoverActive {
            return .blocked(reason: "应急接管进行中：档位频率与模型切换会挂起，结束后自动恢复")
        }
        if state.isRecording {
            return .blocked(reason: "录制中：切档会挂起到录制结束（避免改变已开始会话的帧率与模型来源）")
        }
        if !EngineClient.shared.isActive {
            // 本地模式：UI 侧会切模型族，但没有引擎进程可下发 → 引擎侧开关不生效。
            return .blocked(reason: "引擎未连接：仅本地 UI 侧切换，引擎侧档位未下发")
        }
        return .available
    }

    /// `EngineClient.isActive` 是"引擎模式已激活（连接成功）"的判据。
    var engineConnected: Bool { EngineClient.shared.isActive }
}

// MARK: - 枚举桥接（集中一处，避免散落 switch）

extension NXDriveMode {
    /// UI 三档 → 后端三档。
    var driveMode: DriveMode {
        switch self {
        case .e2e:  return .e2e
        case .yolo: return .yolo
        case .rule: return .rule
        }
    }

    static func from(_ mode: DriveMode) -> NXDriveMode {
        switch mode {
        case .e2e:  return .e2e
        case .yolo: return .yolo
        case .rule: return .rule
        }
    }
}

extension NXRoadCondition {
    var roadCondition: RoadCondition {
        switch self {
        case .simple:  return .simple
        case .easy:    return .easy
        case .medium:  return .medium
        case .busy:    return .busy
        case .extreme: return .extreme
        case .off:     return .off
        }
    }

    static func from(_ condition: RoadCondition) -> NXRoadCondition {
        switch condition {
        case .simple:  return .simple
        case .easy:    return .easy
        case .medium:  return .medium
        case .busy:    return .busy
        case .extreme: return .extreme
        case .off:     return .off
        }
    }
}

extension NXPerceptionMode {
    var perceptionMode: PerceptionMode {
        switch self {
        case .ayolom: return .ayolom
        case .legacy: return .legacy
        }
    }

    static func from(_ mode: PerceptionMode) -> NXPerceptionMode {
        switch mode {
        case .ayolom: return .ayolom
        case .legacy: return .legacy
        }
    }
}

// MARK: - 画面宿主实现

/// `FrameHost` 的桥。**不是 @Observable** —— 每帧 push 不经过观察图。
@MainActor
final class FrameHostSink: NXFrameSink {
    private let host: FrameHost
    private weak var view: NSView?

    init(host: FrameHost) { self.host = host }

    func makeView() -> NSView {
        if let view { return view }
        let v = NSView()
        v.wantsLayer = true
        v.layer?.contentsGravity = .resizeAspectFill
        v.layer?.masksToBounds = true
        host.attach(v)
        view = v
        return v
    }
}

/// `UpscaleFrameHost` 的桥。内部返回 MTKView，对外仍是 NSView。
@MainActor
final class UpscaleHostSink: NXUpscaleFrameSink {
    private let host: UpscaleFrameHost
    private weak var view: NSView?

    init(host: UpscaleFrameHost) { self.host = host }

    var isAvailable: Bool { host.isAvailable }

    func makeView() -> NSView {
        if let view { return view }
        let v = MTKView()
        host.attach(v)
        view = v
        return v
    }
}

// MARK: - 日志旁路（设计文档 §6.1 方案 C）

/// `NXLogTap` — `LogSink` 的只读内存旁路。
///
/// 【为什么需要】
///   `DriveState` **没有任何日志数组**（全仓 grep 无 logs/logLines/recentLogs），
///   `dlog` 只把行交给 `LogSink` 落盘。NextUI 的决策日志窗口需要内存里的最近
///   若干条。读落盘文件有三个问题：0.2s 批量刷盘延迟、每秒读文件的 I/O 成本、
///   日志格式未被承诺稳定。
///
/// 【为什么只改 LogSink 一行而不改 DriveState】
///   `DriveState` 是驾驶主链路的核心类型（7,000+ 行），任何改动都要全链路回归。
///   在日志汇 `LogSink.append` 挂只读旁路，改动面最小且不触碰业务状态。
///
/// 【为什么必须自己加锁】
///   `LogSink` 是 `@unchecked Sendable`，`append` 会被**三个线程并发**调用
///   （主线程 30Hz tick / 推理回调 / 读包线程 10Hz+）。这里绝不能假设主线程。
///
/// 【性能边界】
///   热路径只做一次 UTF-8 解码 + 一次前缀扫描 + 环形追加；不用正则、
///   不建 DateFormatter。容量上限 200 条，超出丢最旧。
final class NXLogTap: @unchecked Sendable {
    static let shared = NXLogTap()

    /// 保留条数。旧 UI 的决策日志窗口只显示最近 11 条，留 200 条足够回溯。
    private let capacity = 200
    /// 单条最大字符数：防止一条畸形超长日志撑爆内存。
    private let maxTextLength = 300

    private let lock = NSLock()
    private var entries: [NXLogEntry] = []
    private var oldest = 0
    private var totalCount: UInt64 = 0

    private init() {}

    /// 已采集的总条数（不受容量淘汰影响）。用作 revision 指纹的一部分：
    /// 只要新日志进来，版本号就会变，UI 才会去取。
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return Int(truncatingIfNeeded: totalCount)
    }

    var recentEntries: [NXLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        guard oldest != 0 else { return entries }
        return Array(entries[oldest...]) + entries[..<oldest]
    }

    /// 清空已采集的条目。**不重置 `totalCount`**：它是给 UI 判重的版本号，
    /// 必须保持单调递增，否则清屏后新日志的 count 可能与旧值相等、被误跳过。
    func clear() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll(keepingCapacity: true)
        oldest = 0
    }

    /// 由 `LogSink.append` 在**任意线程**调用。
    func ingest(_ data: Data) {
        guard let raw = String(data: data, encoding: .utf8) else { return }
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }

        let entry = Self.parse(line, maxTextLength: maxTextLength)
        lock.lock()
        if entries.count < capacity {
            entries.append(entry)
        } else {
            entries[oldest] = entry
            oldest = (oldest + 1) % capacity
        }
        totalCount &+= 1
        lock.unlock()
    }

    /// 解析 `HH:MM:SS [tag] text`；无时间前缀时 time 留空，无 tag 时 tag = "LOG"。
    private static func parse(_ line: String, maxTextLength: Int) -> NXLogEntry {
        var time = ""
        var rest = line

        // DateFormatter can emit either H:mm:ss or HH:mm:ss.
        let prefix = line.prefix(9).prefix { $0 != " " }
        if (prefix.count == 7 || prefix.count == 8), prefix.endIndex < line.endIndex {
            let fields = prefix.split(separator: ":", omittingEmptySubsequences: false)
            if fields.count == 3, fields[1].count == 2, fields[2].count == 2,
               fields.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
                time = String(prefix)
                rest = String(line[line.index(after: prefix.endIndex)...])
            }
        }

        // 模块前缀：`[V3] `
        var tag = "LOG"
        if rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
            let afterOpen = rest.index(after: rest.startIndex)
            if afterOpen < close {
                tag = String(rest[afterOpen..<close])
            }
            let afterClose = rest.index(after: close)
            rest = afterClose < rest.endIndex ? String(rest[afterClose...]) : ""
            rest = rest.trimmingCharacters(in: .whitespaces)
        }

        let clipped = rest.prefix(maxTextLength)
        if clipped.endIndex < rest.endIndex {
            rest = String(clipped) + "…"
        }
        return NXLogEntry(time: time, tag: tag, text: rest)
    }
}

// MARK: - 定位状态 provider 注入（用户点名解冻的唯一一条数据线）

/// 把「真实定位状态文案」的读取闭包注入 NextUI 侧。
///
/// 【为什么需要这一层】`DriveState.locateStatusText` 在主 target，而设置页
///   在 `AuroraNextUI`，后者不能反向 import 前者 —— 与 `setUpscale` 等
///   钩子同一结构：主 target 在启动时把闭包写进 `NXPanelHooks`。
///
/// 【为什么闭包体用 `assumeIsolated`】槽位类型 `() -> String` 是非隔离的，
///   而 `DriveState` 是 `@MainActor`（`locateStatusText` 为其计算属性，
///   `AuroraDriveApp.swift:5264`）。显式声明「本闭包只在主线程被调用」，
///   消除跨 actor 引用的语言模式判定歧义（v5/v6 判定不同）。
///
/// 【读取成本】`locateStatusText` 是纯 switch 翻译（无 I/O、无遍历），
///   消费方每次调用都是 O(1) 字符串读取。
@MainActor
enum NXLocateHookInstaller {
    static func install() {
        NXPanelHooks.shared.locateStatusText = {
            MainActor.assumeIsolated { DriveState.shared.locateStatusText }
        }

        // ── 权限：请求安装（BPF 抓包 + 性能提权）─────────────────────
        // 点「安装」只做一件事：把主 target 的密码 sheet 置为可见。
        // 真正的安装动作由 sheet 自己的确认按钮驱动（`PrivilegePill.install`），
        // 这里绝不代用户执行任何 sudo 操作 —— 密码只能由用户在 sheet 里输入。
        NXPanelHooks.shared.requestPrivilegeInstall = {
            MainActor.assumeIsolated { DriveState.shared.showBPFPasswordSheet = true }
        }

        // ── 权限：实时状态 ───────────────────────────────────────────
        // Share the background lane with TCC and catalog reads.
        NXPanelHooks.shared.privilegeStatus = {
            let status = await PrivilegePill.shared.readStatus(on: NXMainBundleProbe.queue)
            return (status.ready, status.detail)
        }

        // ── 旧驾驶台视图宿主（嵌入主窗口内，不弹独立窗）───────────────
        // `makeConsoleView()` 首调建 `NSHostingView(rootView: ContentView())` 并
        // 缓存，后续调用返回同一实例 —— 单实例单持有，5Hz 遥测循环重复调用
        // 只是幂等取值。引擎进程（--engine）无 NSApp 时返回 nil，消费方回落占位。
        NXPanelHooks.shared.legacyConsoleView = {
            MainActor.assumeIsolated { LegacyUIPortal.shared.makeConsoleView() }
        }

        // ── 开始自动驾驶（「用 V3 开始」= e2e 档）─────────────────────
        // V3 是端到端模型的代号（InferenceEngineV3.swift:4），e2e 档背后就是它；
        // 驾驶档位枚举只有 e2e/yolo/rule 三档，不发明 V3 档。
        NXPanelHooks.shared.startDriving = {
            MainActor.assumeIsolated {
                let state = DriveState.shared
                // ⚠️ selectGear 是**切换**语义（ControlWiring.swift:245）：
                //   modeLock == .e2e 时再调一次会解锁。只在未锁 e2e 时调用，
                //   否则用户点两次「开始」会把刚锁的档解开。
                //   内部已含 pushConfig，这里绝不再包一层。
                if state.modeLock != .e2e {
                    state.selectGear(.e2e)
                }
                state.startDriving()
            }
        }

        // ── 驾驶状态文案（含 startDriving 失败原因）───────────────────
        // startDriving() 的 5 个前置检查失败**只写 driveStatus 不抛错**
        // （AuroraDriveApp.swift:8077-8098："正在连接启动器窗口"/"请先选择
        // 游戏窗口"/"需要屏幕录制权限"/"需要输入监控权限"/"输入监听未就绪"）。
        // UI 必须能读到这句，否则就是用户骂过的「点了没反应」。
        // 空串 = 当前无状态文案（启动成功/从未启动），由消费方决定显示。
        NXPanelHooks.shared.driveStatusText = {
            MainActor.assumeIsolated { DriveState.shared.driveStatus }
        }

        // ── 停止自动驾驶（无条件执行，不加任何模式守卫）─────────────────────
        // startDriving 里有 modeLock == .e2e 守卫（避免重复切档），但停止**必须无条件**：
        // 任何守卫都会重现「启动后停不下来」（用户原话「根本没办法关闭」）。
        NXPanelHooks.shared.stopDriving = {
            MainActor.assumeIsolated { DriveState.shared.stopDriving() }
        }

        // ── 驾驶状态实时查询（4Hz 轮询会反复调用）──────────────────────────
        // 驾驶态会被引擎/用户接管改变，UI 活动时每 250ms 回读，无帧待机时每 500ms。
        NXPanelHooks.shared.isDriving = {
            MainActor.assumeIsolated { DriveState.shared.isDriving }
        }

        // ── 决策日志：真实日志的内存旁路（NextUI 首页「决策日志」面板）──────────
        // 【为什么必须有这三个闭包】`NXLogTap` 就在本文件、但 NextUI 是独立 target
        //   （Package.swift 里 `AuroraNextUI` 的 dependencies 为空），看不见它；
        //   而 `NXDriveSource.recentLogs` 只在驾驶页被消费，Hub 面板拿不到。
        //   故与 `locateStatusText` 同款闭包注入，由 Hub 每拍回读。
        //
        // 【为什么 count 单独给一条】Hub 每 250ms 轮询一次，绝大多数拍没有新日志。
        //   先读一个 Int（`NXLogTap.count` 只加锁、不拷数组）判重，未变即整轮跳过，
        //   新日志来了才取一次快照 —— 避免 4Hz 无意义地拷贝 200 条数组。
        NXPanelHooks.shared.logCount = { NXLogTap.shared.count }
        NXPanelHooks.shared.recentLogs = { NXLogTap.shared.recentEntries }
        NXPanelHooks.shared.clearLogs = { NXLogTap.shared.clear() }

        // ── 预热 DriveState + 启动两个驱动器（tick 15Hz / 网络定位 10Hz）──────
        // 由 `NXHubLiveData.start()` 在 `refresh()` **之前**调用（见 NextPanels 该字段注释）。
        //
        // 【为什么预热必须在这里做 —— 已实测的死锁】
        //   `DriveState.shared` 首次触碰会同步跑 `DriveState.init()` → `PointerHeadingReader()`
        //   → `MLModel(contentsOf:)`。若这次触碰发生在 `NXDriveTickDriver` 的
        //   `DispatchQueue.main.async` 闭包里，而该闭包恰好是在
        //   `PrivilegePill.statusDetail` → `PrioritySetupManager.isDaemonRunning`
        //   → `NSConcreteTask.waitUntilExit` 的**嵌套 run loop drain** 中被重入执行的，
        //   则 `MLModel` 内部的 `_dispatch_lane_barrier_sync_invoke_and_complete` 会死锁
        //   （实测 PID 3426：存活 6 分 24 秒、CPU 仅 4.32 秒，两次 sample 100% 卡在该 barrier）。
        //   在 `NXHubView.onAppear`（NSApplication.run 已跑、主队列活着）里先预热，
        //   等价于旧 UI 的 `@State private var state = DriveState.shared` 属性初始化时机
        //   （MissionConsole.swift:6630，同样主线程、同样早于任何 timer）。
        //
        // 【耗时落盘】不写 stdout（.app 由 open 启动时 stdout/stderr 为 /dev/null），
        //   也不调 `dlog`（它是 DriveState 的 private 方法，本类型调不到）。
        NXPanelHooks.shared.bootstrapDriveRuntime = {
            MainActor.assumeIsolated {
                let __warmT0 = ProcessInfo.processInfo.systemUptime
                _ = DriveState.shared
                let __warmMs = Int((ProcessInfo.processInfo.systemUptime - __warmT0) * 1000)
                try? "[TICK] DriveState 预热完成 耗时=\(__warmMs)ms\n".data(using: .utf8)?
                    .write(to: URL(fileURLWithPath: "/tmp/aurora_tick_warm.log"))
                NXDriveTickDriver.shared.start()
                NXLocateRuntime.shared.start()
            }
        }
    }
}

// MARK: - 自动注入 Core 的钩子注入（主 target → NextUI 设置页）

/// 把「自动注入 Core」的开关与三态状态接进 NextUI 设置页。
///
/// 【结构与 `NXLocateHookInstaller` 同款】NextUI 是独立 target（dependencies
///   为空），看不见主 target 的 `AutoAttachCoordinator`；主 target 在启动时
/// 把闭包写进 `NXPanelHooks`，这是项目既有的跨 target 注入模式，不新造。
///
/// 【闭包体为什么用 `assumeIsolated`】槽位类型是非隔离的
///   （`() -> Bool` / `((Bool) -> Void)?` / `() -> String`），而
///   `AutoAttachCoordinator` 的 `isEnabled` / `lastState` 约定只在主线程
///   读写（消费方是设置页的 0.5s 主 RunLoop 定时器）。与
///   `locateStatusText` 同款显式声明，消除 v5/v6 语言模式判定歧义。
@MainActor
enum NXAutoAttachHookInstaller {
    static func install() {
        NXPanelHooks.shared.autoAttachEnabled = {
            MainActor.assumeIsolated { AutoAttachCoordinator.shared.isEnabled }
        }
        NXPanelHooks.shared.setAutoAttachEnabled = { on in
            MainActor.assumeIsolated { AutoAttachCoordinator.shared.isEnabled = on }
        }
        NXPanelHooks.shared.autoAttachStatusText = {
            MainActor.assumeIsolated { AutoAttachCoordinator.shared.lastState.displayText }
        }
    }
}

// MARK: - ESP 显示开关 + 状态 + 日志的钩子注入（主 target → NextUI 诊断面板）

/// 把 ESP 显示的运行时开关、真实通道状态与 ESP 专属日志接进 NextUI 诊断面板。
///
/// 【结构与 `NXAutoAttachHookInstaller` 同款】NextUI 是独立 target，看不见
///   主 target 的 `ESPOverlayWindow`；主 target 在启动时把闭包写进
///   `NXPanelHooks`，这是项目既有的跨 target 注入模式。
@MainActor
enum NXESPHookInstaller {
    static func install() {
        NXPanelHooks.shared.espStatusSnapshot = {
            MainActor.assumeIsolated { ESPOverlayWindow.shared.statusSnapshot() }
        }
        NXPanelHooks.shared.setESPDisplayEnabled = { on in
            MainActor.assumeIsolated { ESPOverlayWindow.shared.setDisplayEnabled(on) }
        }
        NXPanelHooks.shared.espRecentLogs = {
            MainActor.assumeIsolated { ESPOverlayWindow.shared.recentLogs }
        }
    }
}

// MARK: - NextUI 主壳的 DriveState 驱动器（task-47 缺陷修复）

/// 新 UI 模式下的 `DriveState` 驱动器：**tick（15Hz）+ 网络定位（10Hz）**两套 timer。
///
/// 【为什么必须有它 —— 这是一次真实故障的根因】
///   `DriveState.tick()` 的生产驱动原本**只有**旧 `ContentView` 的
///   `DispatchSourceTimer`（`MissionConsole.swift:6809`）；`runNetworkLocateStep()`
///   同样只在 `ContentView.bootstrap()` 的 netlocate timer 里（`:6876`）。
///   而 `AURORA_NEXT_UI=1` 时主窗口走 `NXRootView()`，`ContentView()` 不被实例化
///   （`AuroraDriveApp.swift:1631-1634`），于是两套驱动都不存在：
///   定位通道不创建、网络定位不跑、驾驶会话不推进、录制泵/遥测全停。
///   实测证据：PID 72970（`AURORA_NEXT_UI=1`）跑一分多钟后
///   `shm_open("/aurora_locate_v1")` 仍是 ENOENT、日志零 `[LOCATE-IPC]`。
///
/// 【为什么活动时用 DispatchSourceTimer 而不是 Timer】
///   main RunLoop 的 Timer 会被 App Nap 冻结（游戏全屏时 tick 掉到 8Hz）。
///   DispatchSource 在独立高优先级队列上运行，不受 App Nap 影响 ——
///   与 `MissionConsole.bootstrap()` 的既有结论一致（`:6763-6767`）。
///
/// 【线程纪律（P0）】
///   活动时的后台事件处理器只做 `DispatchQueue.main.async`；待机回调在主 RunLoop。
///   所有 `DriveState` 和 `LegacyUIPortal` 访问都在主线程闭包内。
///   绝不在后台队列调用 `MainActor.assumeIsolated`（那是断言"已在主 actor"，
///   在后台队列调用会 `precondition` 崩溃）。
///
/// 【防双 tick（最高风险项）】
///   内嵌旧驾驶台一旦入窗（`LegacyUIPortal.isConsoleEmbedded == true`），
///   其自带 `ContentView` 会起自己的 tick/netlocate timer，本驱动器必须让位，
///   否则两套同时驱动 `DriveState`（状态机双倍推进/按键双倍注入/录制帧重复）。
@MainActor
final class NXDriveTickDriver {
    static let shared = NXDriveTickDriver()
    private init() {}

    /// tick 频率：15Hz。与 `MissionConsole.bootstrap()` 精确一致
    /// （`MissionConsole.swift:6777` `repeating: 1.0 / 15.0`，2026-10-22 定档）。
    private static let tickInterval: Double = 1.0 / 15.0
    /// 网络定位频率：10Hz。与 `MissionConsole.bootstrap()` 精确一致
    /// （`MissionConsole.swift:6863` `repeating: 1.0 / 10.0`）。
    private static let netLocateInterval: Double = 1.0 / 10.0

    // ── 幂等守卫：各自独立，重复 start 不叠加 ──
    private var tickTimer: DispatchSourceTimer?
    private var netLocateTimer: DispatchSourceTimer?
    private var standbyTimer: Timer?

    private var tickBusy: Bool?
    private var networkBusy: Bool?
    private var observing = false

    // MARK: - 启动

    func start() {
        guard tickTimer == nil else { return }
        tickTimer = makeTimer(label: "com.aurora.nextui.tick") { $0.tick() }
        netLocateTimer = makeTimer(label: "com.aurora.nextui.netlocate") { $0.runNetworkLocateStep() }
        updateCadence()
        tickTimer?.resume()
        netLocateTimer?.resume()
    }

    private func makeTimer(label: String, work: @escaping @MainActor (DriveState) -> Void) -> DispatchSourceTimer {
        let queue = DispatchQueue(label: label, qos: .userInteractive)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.setEventHandler { [weak self] in
            DispatchQueue.main.async {
                guard self?.tickTimer != nil, !LegacyUIPortal.shared.isConsoleEmbedded else { return }
                work(DriveState.shared)
            }
        }
        return t
    }

    private func schedule(_ timer: DispatchSourceTimer, active: Bool, interval: Double) {
        if active {
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(1))
        } else {
            timer.schedule(deadline: .distantFuture)
        }
    }

    // Matching deadlines across GCD and RunLoop still wakes the process twice.
    // Share the HUD's run loop only for tasks that aren't running in real time.
    private func updateStandbyTimer() {
        guard tickBusy == false || networkBusy == false else {
            standbyTimer?.invalidate()
            standbyTimer = nil
            return
        }
        guard standbyTimer == nil else { return }
        let timer = Timer(fire: NXClock.nextBoundary(0.5), interval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !LegacyUIPortal.shared.isConsoleEmbedded else { return }
                if self.tickBusy == false { DriveState.shared.tick() }
                if self.networkBusy == false { DriveState.shared.runNetworkLocateStep() }
            }
        }
        standbyTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func updateCadence() {
        guard let tickTimer, let netLocateTimer else { return }
        let state = DriveState.shared
        func activity() -> (tick: Bool, network: Bool) {
            let network = state.isDriving || state.isRecording || state.leanIsRecording
            return (state.hasRealtimeWork, network)
        }
        let busy = observing ? activity() : withObservationTracking {
            observing = true
            return activity()
        } onChange: { [weak self] in
            // Observation fires on willSet. Read and re-arm after the change.
            DispatchQueue.main.async {
                self?.observing = false
                self?.updateCadence()
            }
        }
        if tickBusy != busy.tick {
            schedule(tickTimer, active: busy.tick, interval: Self.tickInterval)
            tickBusy = busy.tick
        }
        if networkBusy != busy.network {
            schedule(netLocateTimer, active: busy.network, interval: Self.netLocateInterval)
            networkBusy = busy.network
        }
        updateStandbyTimer()
    }

    // MARK: - 停止

    /// 停止两套驱动（随进程退出由系统释放；保留显式 API 供切换模式使用）。
    func stop() {
        tickTimer?.cancel()
        tickTimer = nil
        tickBusy = nil
        netLocateTimer?.cancel()
        netLocateTimer = nil
        networkBusy = nil
        updateStandbyTimer()
    }
}
