// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  AnomalyUIChannel.swift — `/aurora_ui_v1` 只读解析（通用控件原语）
//
//  【契约来源】Anomaly/.local/ui-channel-spec.md（653 行）+ include/anomaly/ui_channel.h
//  【核心性质】协议只有「插件 ID + 窗口 + 控件类型 + 标签 + 值」，没有具体插件字段。
//    本读端不认识任何插件；任何插件按原语描述界面即可被渲染。
//  【第一阶段只读】交互类控件一律渲染成只读态（按钮置灰、滑块不可拖）。
//  【容错】未知控件 kind 跳过单条（向前兼容）；坏窗口/坏控件单条跳过；整帧问题整帧丢弃。

import Foundation

// MARK: - 协议常量

enum NXUIProto {
    /// 生产通道名。
    static let name = "/aurora_ui_v1"

    /// 自检/多实例通道名覆盖（与写端 `ResolveChannelName()` 同一语义）。
    ///
    /// 【为什么读端也要认这个变量】`ui_channel.h` 的 `kChannelNameEnvironment`
    /// 是通道名覆盖的契约：写端认它，读端不认就只能连生产名。而生产名上跑模拟
    /// 数据源会污染真实写端（写端 Open 时会探测并拒绝接管活通道）。读端支持覆盖
    /// 后，`/aui_test_*` 夹具的数据才能被**同一份生产解析代码**读到。
    /// 【为什么非法值静默回落】与写端一致：非法覆盖不改变行为，回落生产名。
    static let channelNameEnvironment = "ANOMALY_UI_CHANNEL_NAME"

    static let resolvedName: String = {
        guard let configured = ProcessInfo.processInfo.environment[channelNameEnvironment],
              isValidChannelName(configured) else {
            return name
        }
        return configured
    }()

    /// POSIX shm 名字规则（与写端 `IsValidChannelName` 逐条对应）：
    /// 以 '/' 开头、不含其它 '/'、总长 2...31（含前导 '/'）。
    static func isValidChannelName(_ candidate: String) -> Bool {
        let utf8 = candidate.utf8
        guard utf8.count >= 2, utf8.count <= 31 else { return false }
        guard candidate.hasPrefix("/") else { return false }
        return !candidate.dropFirst().contains("/")
    }

    static let magic: UInt32 = 0x41554930
    static let version: UInt32 = 1
    static let headerSize = 4096
    static let controlCapacity = 2048
    static let controlStride = 192
    static let controlOffset = 4096
    static let windowCapacity = 64
    static let windowStride = 384
    static let windowOffset = 397_312
    static let totalSize = 421_888

    // header flags
    static let flagInvalid: UInt32 = 0x1
    static let flagTruncated: UInt32 = 0x2
    static let flagWindowsTruncated: UInt32 = 0x4
    static let flagLabelsTruncated: UInt32 = 0x8
    static let flagWriterGone: UInt32 = 0x10
    static let flagNoFrame: UInt32 = 0x20

    // window flags
    static let windowHidden: UInt32 = 0x4
}

// MARK: - 模型

public struct NXWidgetColor: Equatable {
    public let r: Double, g: Double, b: Double, a: Double
    public init(rgba: UInt32) {
        r = Double(rgba & 0xFF) / 255
        g = Double((rgba >> 8) & 0xFF) / 255
        b = Double((rgba >> 16) & 0xFF) / 255
        a = Double((rgba >> 24) & 0xFF) / 255
    }
    public var hex: String {
        String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }
}

public struct NXWidget: Identifiable {
    public let id: Int              // 控件在原始数组中的下标
    public let kind: Int
    public let label: String
    public let disabled: Bool
    public let valueInt: Int32
    public let valueFloat: Float
    public let valueMin: Float
    public let valueMax: Float
    public let valueDouble: Double
    public let valueText: String
    public let color: NXWidgetColor

    /// 滑块位置：max <= min 时按 0（固定值滑块是合法配置，不做除法）
    public var sliderFraction: Double {
        guard valueMax > valueMin else { return 0 }
        let f = (Double(valueFloat) - Double(valueMin)) / (Double(valueMax) - Double(valueMin))
        return min(max(f, 0), 1)
    }
}

public struct NXPluginWindow: Identifiable {
    public let id: String           // pluginID|title|rawIndex
    public let pluginID: String
    public let title: String
    public let widgets: [NXWidget]

    /// plugin_id 美化：去 anomaly. 前缀、连字符转空格、首字母大写
    public var pluginDisplay: String {
        var s = pluginID
        if s.hasPrefix("anomaly.") { s.removeFirst("anomaly.".count) }
        s = s.replacingOccurrences(of: "-", with: " ")
        return s.isEmpty ? pluginID : s.prefix(1).uppercased() + s.dropFirst()
    }
}

public struct NXUISnapshot {
    public let windows: [NXPluginWindow]
    public let state: NXChannelState
    public let droppedControls: Int
    public let droppedWindows: Int
    public let heartbeatAge: Double

    /// 内容静置时长：距 built_at（本帧内容组装时刻）的秒数，即「内容有多久没变过」。
    ///
    /// 【与 heartbeatAge 是两件正交的事，不能互相替代】
    ///   · heartbeatAge 回答「写端还活着吗」——写端 50Hz 刷新，超 1.25s 即判失联。
    ///   · dataAge 回答「内容有多久没变了」——写端走零拷贝去重
    ///     （Anomaly/src/ui/ui_channel_writer_macos.cpp:445 的 content_same 分支），
    ///     内容未变时只刷心跳、**不推进 seq / frame_serial / built_at**
    ///     （built_at 只在 :483 真正写新内容时落盘）。
    ///   所以「心跳新鲜 + dataAge 很大」是**健康静止态**（插件界面本来就静止），
    ///   不是故障；面板据此显示「数据已 N 秒未变化」，绝不据此降级连接状态。
    ///
    /// nil 表示 built_at 不可用（通道刚建、写端还没发布过内容帧）：此时无从
    /// 计算静置时长，显示层必须给出中性文案，不能把 0 或巨大数值当成真实年龄。
    public let dataAge: Double?

    /// 静置时长的展示文案。集中一处，面板与诊断导出共用，避免两处措辞漂移。
    ///
    /// nil（built_at 不可用）给「暂不可知」而不是 0 秒：刚建链时写端还没发布
    /// 内容帧，此时「0 秒」会被读成「刚刚变过」，与事实相反。
    public static func dataAgeText(_ age: Double?) -> String {
        guard let age else { return "暂不可知" }
        if age < 1 { return "刚刚变化" }
        if age < 60 { return "数据已 \(Int(age)) 秒未变化" }
        if age < 3600 {
            let m = Int(age) / 60, s = Int(age) % 60
            return s == 0 ? "数据已 \(m) 分钟未变化" : "数据已 \(m) 分 \(s) 秒未变化"
        }
        let h = Int(age) / 3600, m = (Int(age) % 3600) / 60
        return m == 0 ? "数据已 \(h) 小时未变化" : "数据已 \(h) 小时 \(m) 分未变化"
    }
}

public enum NXUIReadOutcome {
    case frame(NXUISnapshot)
    case drop(NXChannelState)       // 保留上一帧；无上一帧则空状态
}

// MARK: - 读端

public enum NXUIReader {

    public static func read() -> NXUIReadOutcome {
        guard let base = NXShm.map(name: NXUIProto.resolvedName,
                                  minSize: NXUIProto.totalSize) else {
            return .drop(.unavailable)
        }
        defer { NXShm.unmap(base, size: NXUIProto.totalSize) }

        // ── 头部几何：必须等于常量（不是小于上限，防伪造）──
        guard nxU32(base, 0) == NXUIProto.magic,
              nxU32(base, 4) == NXUIProto.version,
              nxU32(base, 8) == UInt32(NXUIProto.headerSize),
              nxU32(base, 12) == UInt32(NXUIProto.controlCapacity),
              nxU32(base, 16) == UInt32(NXUIProto.controlStride),
              nxU32(base, 48) == UInt32(NXUIProto.windowCapacity),
              nxU32(base, 56) == UInt32(NXUIProto.windowStride) else {
            return .drop(.incompatible)
        }

        // 心跳独立于 seq 更新，写端可能停在奇数 seq 或首帧之前。
        let age = NXClock.now - nxF64(base, 40)
        if NXChannelTiming.isGone(age: age) { return .drop(.gone) }

        // ── 撕裂：先读 seq，必须偶数 ──
        let seqBefore = nxU64(base, 32)
        guard seqBefore % 2 == 0 else { return .drop(.invalidFrame) }

        let flags = nxU32(base, 20)
        let controlCount = Int(nxU32(base, 24))
        let windowCount = Int(nxU32(base, 52))
        let droppedControls = Int(nxU32(base, 60))
        let droppedWindows = Int(nxU32(base, 96))
        let frameSerial = nxU64(base, 64)
        // built_at（header@72，见 ui_channel.h 的 kOffBuiltAt）：内容组装时刻。
        // 内容未变时写端不刷新它，所以它度量的是「内容静置了多久」，不是写端死活。
        let builtAt = nxF64(base, 72)

        guard controlCount <= NXUIProto.controlCapacity,
              windowCount <= NXUIProto.windowCapacity else {
            return .drop(.invalidFrame)
        }

        // ── flags 决策（WriterGone 必须优先于 Invalid）──
        if flags & NXUIProto.flagWriterGone != 0 { return .drop(.gone) }
        if flags & NXUIProto.flagInvalid != 0 { return .drop(.invalidFrame) }
        if flags & NXUIProto.flagNoFrame != 0 || frameSerial == 0 { return .drop(.waiting) }

        // ── 解析窗口（含 hidden，用于 controlFirst 区间对齐）──
        struct RawWindow {
            let rawIndex: Int
            let flags: UInt32
            let pluginID: String
            let title: String
            let first: Int
            let count: Int
        }
        var rawWindows: [RawWindow?] = Array(repeating: nil, count: windowCount)
        for i in 0..<windowCount {
            let rec = NXUIProto.windowOffset + i * NXUIProto.windowStride
            let wflags = nxU32(base, rec + 0)
            let titleLen = Int(nxU32(base, rec + 4))
            let ctlFirst = Int(nxU32(base, rec + 8))
            let ctlCount = Int(nxU32(base, rec + 12))
            let pidLen = Int(nxU32(base, rec + 16))
            let dnLen = Int(nxU32(base, rec + 20))

            guard titleLen <= 168, pidLen <= 96, dnLen <= 96,
                  ctlFirst >= 0, ctlCount >= 0,
                  ctlFirst + ctlCount <= controlCount else { continue }

            rawWindows[i] = RawWindow(
                rawIndex: i, flags: wflags,
                pluginID: nxString(base, rec + 24, pidLen),
                title: nxString(base, rec + 216, titleLen),
                first: ctlFirst, count: ctlCount
            )
        }

        // ── 解析控件（全量，按原始下标存放，保证区间对齐）──
        var widgets: [NXWidget?] = Array(repeating: nil, count: controlCount)
        for i in 0..<controlCount {
            let rec = NXUIProto.controlOffset + i * NXUIProto.controlStride
            let kind = Int(nxU32(base, rec + 0))
            let cflags = nxU32(base, rec + 4)
            let windowIndex = Int(nxU32(base, rec + 8))
            let labelLen = Int(nxU32(base, rec + 12))
            let valueTextLen = Int(nxU32(base, rec + 40))

            guard labelLen <= 96, valueTextLen <= 48,
                  windowIndex >= 0, windowIndex < windowCount else { continue }
            // 未知 kind：跳过单条，不崩（协议向前兼容）
            guard (1...12).contains(kind) else { continue }

            widgets[i] = NXWidget(
                id: i, kind: kind,
                label: nxString(base, rec + 96, labelLen),
                disabled: cflags & 0x4 != 0,
                valueInt: nxI32(base, rec + 16),
                valueFloat: nxF32(base, rec + 20),
                valueMin: nxF32(base, rec + 24),
                valueMax: nxF32(base, rec + 28),
                valueDouble: nxF64(base, rec + 32),
                valueText: nxString(base, rec + 48, valueTextLen),
                color: NXWidgetColor(rgba: nxU32(base, rec + 44))
            )
        }

        // ── 复读 seq：变了说明读的过程中被写 ──
        let seqAfter = nxU64(base, 32)
        guard seqAfter == seqBefore else { return .drop(.invalidFrame) }

        // ── 组装可见窗口 ──
        var visible: [NXPluginWindow] = []
        for i in 0..<windowCount {
            guard let raw = rawWindows[i] else { continue }
            if raw.flags & NXUIProto.windowHidden != 0 { continue }
            let lower = raw.first
            let upper = min(raw.first + raw.count, controlCount)
            guard lower < upper else {
                visible.append(NXPluginWindow(id: "\(raw.pluginID)|\(raw.title)|\(i)",
                                              pluginID: raw.pluginID, title: raw.title, widgets: []))
                continue
            }
            let list = widgets[lower..<upper].compactMap { $0 }
            visible.append(NXPluginWindow(id: "\(raw.pluginID)|\(raw.title)|\(i)",
                                          pluginID: raw.pluginID, title: raw.title, widgets: list))
        }

        return .frame(NXUISnapshot(
            windows: visible,
            state: age > NXChannelTiming.staleAfter ? .stale(age: age) : .ready,
            droppedControls: droppedControls,
            droppedWindows: droppedWindows,
            heartbeatAge: age,
            dataAge: nxUIDataAge(builtAt: builtAt)
        ))
    }

    /// 由 built_at 推导内容静置时长。
    ///
    /// 【为什么无效时给 nil 而不是 0 或兜底值】通道刚建立、写端尚未发布内容帧时
    /// built_at 为 0；若直接相减会得到「自开机以来的秒数」这种巨大年龄，
    /// 把「还没数据」误报成「数据极旧」。未来时间戳（时钟异常）同理不可信。
    /// 【为什么按帧判定而非丢弃整帧】built_at 无效只说明年龄未知，帧内容本身
    /// 已经通过 magic/几何/seq 校验，没有理由因此丢掉整帧。
    private static func nxUIDataAge(builtAt: Double) -> Double? {
        guard builtAt > 0 else { return nil }
        let raw = NXClock.now - builtAt
        guard raw.isFinite, raw >= -NXChannelTiming.futureTolerance else { return nil }
        return max(0, raw)
    }
}
