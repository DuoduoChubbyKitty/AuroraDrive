// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  AnomalyShm.swift — 只读共享内存桥与新 UI 的读取工具
//
//  【只读原则】本文件只做 shm_open(O_RDONLY) + mmap(PROT_READ)，
//    不创建、不写入、不 unlink、不改名（文档 §3.2 明确禁止）。
//  【为什么用 @_silgen_name 两参数桥】Swift 把 shm_open 标成 unavailable（可变参数）。
//    只读路径不创建对象，mode 不参与，两参数签名安全（ui-channel-spec §1 方式 B 实测通过）。
//  【时间基准】心跳统一用 ProcessInfo.systemUptime（等价 mach 绝对秒）。
//    绝不用 CLOCK_MONOTONIC（计入休眠，会让 age 恒为负 → 判活失效，文档 §5.3 P0）。

import Foundation
import Darwin

@_silgen_name("shm_open")
private func nx_shm_open_readonly(_ name: UnsafePointer<CChar>, _ oflag: Int32) -> Int32

enum NXShm {
    /// 只读映射。失败返回 nil（通道不存在 / 尺寸不足 / mmap 失败）。
    /// - Parameter minSize: 协议声明的最小字节数；fstat 用 >= 校验（macOS 16KiB 页取整）。
    static func map(name: String, minSize: Int) -> UnsafeRawPointer? {
        let fd = name.withCString { nx_shm_open_readonly($0, O_RDONLY) }
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= off_t(minSize) else { return nil }
        guard let raw = mmap(nil, minSize, PROT_READ, MAP_SHARED, fd, 0),
              raw != UnsafeMutableRawPointer(bitPattern: -1) else { return nil }
        return UnsafeRawPointer(raw)
    }

    static func unmap(_ ptr: UnsafeRawPointer?, size: Int) {
        guard let ptr else { return }
        munmap(UnsafeMutableRawPointer(mutating: ptr), size)
    }
}

// Heartbeats advance independently of table contents. Never retain a mapped pointer.
struct NXTableRevision: Equatable {
    let writerPID: UInt32
    let seq: UInt64
    let generation: UInt64
    let builtAt: Double
    let count: Int
}

// MARK: - 小端读取（偏移均为 8 字节对齐处，避免 Swift 未对齐 load 崩溃）

@inline(__always) func nxU8(_ p: UnsafeRawPointer, _ o: Int) -> UInt8 { p.load(fromByteOffset: o, as: UInt8.self) }
@inline(__always) func nxU16(_ p: UnsafeRawPointer, _ o: Int) -> UInt16 { p.load(fromByteOffset: o, as: UInt16.self) }
@inline(__always) func nxU32(_ p: UnsafeRawPointer, _ o: Int) -> UInt32 { p.load(fromByteOffset: o, as: UInt32.self) }
@inline(__always) func nxI32(_ p: UnsafeRawPointer, _ o: Int) -> Int32 { p.load(fromByteOffset: o, as: Int32.self) }
@inline(__always) func nxU64(_ p: UnsafeRawPointer, _ o: Int) -> UInt64 { p.load(fromByteOffset: o, as: UInt64.self) }
@inline(__always) func nxF32(_ p: UnsafeRawPointer, _ o: Int) -> Float { p.load(fromByteOffset: o, as: Float.self) }
@inline(__always) func nxF64(_ p: UnsafeRawPointer, _ o: Int) -> Double { p.load(fromByteOffset: o, as: Double.self) }

/// 按「偏移 + 长度」读 UTF-8（协议字符串无 NUL）。
/// 截断可能落在多字节字符中间：逐字节回退到合法边界，避免整串变问号。
func nxString(_ p: UnsafeRawPointer, _ offset: Int, _ length: Int) -> String {
    guard length > 0, length < 4096 else { return "" }
    let data = Data(bytes: p.advanced(by: offset), count: length)
    if let s = String(data: data, encoding: .utf8) { return s }
    var trimmed = data
    while !trimmed.isEmpty {
        trimmed.removeLast()
        if let s = String(data: trimmed, encoding: .utf8) { return s }
    }
    return ""
}

// MARK: - 时间

package enum NXClock {
    /// 与写端同一基准（mach 绝对秒）。
    static var now: Double { ProcessInfo.processInfo.systemUptime }

    // Align independent UI timers without coupling their lifetimes or callbacks.
    package static func nextBoundary(_ period: TimeInterval) -> Date {
        let slot = (Date.timeIntervalSinceReferenceDate / period).rounded(.down) + 1
        return Date(timeIntervalSinceReferenceDate: slot * period)
    }
}

package enum NXChannelTiming {
    package static let staleAfter = 0.75
    package static let goneAfter = 1.25
    static let invalidFrameBudget = 2.0
    static let futureTolerance = 0.05

    package static func isGone(age: Double) -> Bool {
        !age.isFinite || age < -futureTolerance || age > goneAfter
    }
}

// MARK: - 通道状态（两条通道共用语义）

public enum NXChannelState: Equatable {
    case unavailable          // 通道不存在（shm_open < 0）—— 完全正常的部署状态
    case waiting              // 已连接，写端还没有任何帧
    case ready
    case stale(age: Double)   // 心跳延迟，或连续坏帧超过预算
    case dataStale(age: Double) // 心跳正常，但 built_at 超过新鲜度预算
    case gone                 // 心跳 > 1.25s / WriterGone：清空
    case incompatible         // magic / version / 几何不符
    case invalidFrame         // 本帧不可用：丢弃整帧，保留上一帧
    // 写端存活、通道在，但发布了明确的初始化失败诊断（头部 status_text ≠
    // "starting"，如 Profile 符号解析失败 / 反射服务不可用）。携带写端原文
    // 供面板如实展示——error_code 恒为 NOT_READY，与「还在初始化」同码，
    // status_text 是唯一可区分的信号。
    case initFailed(String)

    public var label: String {
        switch self {
        case .unavailable: "游戏未启动"
        case .waiting: "正在连接"
        case .ready: "已连接"
        case .stale: "数据已过期"
        case .dataStale: "已连接 · 数据未更新"
        case .gone: "核心未加载"
        case .incompatible: "版本不兼容"
        case .invalidFrame: "数据暂不可用"
        case .initFailed: "数据源初始化失败"
        }
    }

    var emptyEquipLabel: String {
        switch self {
        case .unavailable: "游戏未启动"
        case .gone: "核心未加载 · 快照为空"
        case .ready: "库存为空"
        case .waiting: "正在连接"
        case .stale: "数据已过期 · 快照为空"
        case .dataStale: "已连接 · 数据未更新"
        case .incompatible: "版本不兼容 · 快照为空"
        case .invalidFrame: "数据暂不可用"
        case .initFailed: "数据源初始化失败 · 快照为空"
        }
    }

    /// 队伍区空态文案。与 `emptyEquipLabel` 同构，但单位是「角色」不是「库存」，
    /// 且 unavailable 必须写「数据源未初始化」：用户要区分的是三件不同的事——
    /// 通道不存在（写端没建链）≠ 通道在但还没数据 ≠ 写端确认队伍为空。
    var emptyPartyLabel: String {
        switch self {
        case .unavailable: "数据源未初始化"
        case .waiting: "正在连接 · 数据源初始化中"
        case .ready: "暂无角色数据"
        case .stale: "数据已过期 · 快照为空"
        case .dataStale: "已连接 · 数据未更新"
        case .gone: "核心未加载"
        case .incompatible: "版本不兼容"
        case .invalidFrame: "数据暂不可用"
        case .initFailed: "数据源初始化失败"
        }
    }
}

enum NXESPState: Equatable {
    case missing
    case ready(count: Int)
    case stale(count: Int)
}

// 首页与详情页共用头部探测结果。失联时丢弃旧计数。
enum NXEspProbe {
    private static let name = "/aurora_esp_v1"
    private static let totalSize = 4096 + 256 * 64

    static func readState() -> NXESPState {
        guard let base = NXShm.map(name: name, minSize: totalSize) else { return .missing }
        defer { NXShm.unmap(base, size: totalSize) }

        guard base.load(fromByteOffset: 0, as: UInt32.self) == 0x4145_5350,      // "AESP"
              base.load(fromByteOffset: 4, as: UInt32.self) == 1,
              base.load(fromByteOffset: 8, as: UInt32.self) == 4096 else {
            return .missing
        }
        let capacity = Int(base.load(fromByteOffset: 12, as: UInt32.self))
        let count = Int(base.load(fromByteOffset: 24, as: UInt32.self))
        let heartbeat = base.load(fromByteOffset: 40, as: Double.self)
        let age = NXClock.now - heartbeat
        guard capacity > 0, count >= 0, count <= capacity else { return .missing }
        if NXChannelTiming.isGone(age: age) { return .missing }
        return age > NXChannelTiming.staleAfter ? .stale(count: count) : .ready(count: count)
    }
}
