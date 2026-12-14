// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later

// ============================================================================
//  GameProcessWatcher.swift — 轮询「异环游戏本体」进程的出现 / 消失
//
//  【为什么不用 NSWorkspace.runningApplications】
//    那条路只在有窗口的应用上可靠；游戏被 LaunchServices 二次拉起、或
//    以非活跃方式驻留时可能读不到。而注入链路（anomaly-attach → 特权代理
//    → 守护进程）认的是 `proc_pidpath` 的可执行文件路径，本组件必须与它
//    **同一判据**，否则会出现「我们以为游戏在跑、注入器却拒绝目标」。
//
//  【白名单判据与 Anomaly 仓库逐字一致】
//    `Anomaly/apps/macos_attach/main.cpp:165-173` 的 AllowedGamePath：
//      路径以 "/异环.app/Contents/MacOS/异环" 或
//             "/异环_nosandbox.app/Contents/MacOS/异环" 结尾
//    用后缀而不是完整路径：游戏常装在外置卷（/Volumes/...），完整路径不固定。
//    同一判据在 `Core/PrivilegePill.swift:779-782` 也有一份（守护进程侧），
//    三处必须保持一致，改一处就要改三处。
//
//  【轮询节奏】2 秒一次。为什么不是 1 秒：注入本身要跑一个子进程、等守护进程
//    回包，秒级延迟远小于注入耗时，2 秒足够且把 syscall 成本压到可忽略。
//
//  【线程模型】与 `GameModeDefender` 同一套：定时器跑在私有串行队列，
//    结果经 `DispatchQueue.main.async` 交回主线程 —— 本项目的既有约定是
//    「后台采集、主线程发布」，不新造跨线程通道。
// ============================================================================

import Foundation
import Darwin

final class GameProcessWatcher {

    static let shared = GameProcessWatcher()
    private init() {}

    // MARK: - 对外类型

    enum Event {
        case appeared(pid: pid_t, path: String)
        case exited(pid: pid_t)
    }

    /// 事件回调。**保证在主线程调用**（后台队列不会直接碰 UI / 协调器状态）。
    /// 只允许一个订阅者（本仓当前唯一的消费者是 `AutoAttachCoordinator`）；
    /// 多订阅者需要列表，那样就变成自造事件总线了 —— 不做。
    var onEvent: ((Event) -> Void)?

    // MARK: - 白名单

    /// 与 `Anomaly/apps/macos_attach/main.cpp:165-173` 逐字一致的两个后缀。
    /// ⚠️ 新增/修改必须同时同步 `Core/PrivilegePill.swift:779-782` 与 Anomaly 侧，
    ///    否则会出现「本组件认为可注入、注入器却拒绝目标」的不一致。
    private static let gamePathSuffixes = [
        "/异环.app/Contents/MacOS/异环",
        "/异环_nosandbox.app/Contents/MacOS/异环",
    ]

    /// 纯函数：判断一个可执行文件路径是否为游戏本体。
    /// 与 C++ 侧 `value.substr(value.size() - suffix.size()) == suffix` 等价。
    static func isGamePath(_ path: String) -> Bool {
        gamePathSuffixes.contains { path.hasSuffix($0) }
    }

    // MARK: - 状态

    private let queue = DispatchQueue(label: "aurora.gamewatch", qos: .utility)
    private var timer: DispatchSourceTimer?

    /// 当前命中的游戏进程。**只在 `queue` 上读写**（`snapshot()` 例外，见其注释）。
    private var current: (pid: pid_t, path: String)?

    // MARK: - 生命周期

    /// 启动轮询（幂等）。App 退出前必须调用 `stop()`。
    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        // 首次延迟 1 秒：避开 App 启动期（模型加载 / 权限探测）的 CPU 高峰。
        t.schedule(deadline: .now() + 1, repeating: 2.0, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
        attachLog("进程观察已启动（每 2s 轮询 proc_listpids）")
    }

    /// 停止轮询（幂等）。取消 source 后不再有任何后台活动。
    func stop() {
        guard let t = timer else { return }
        timer = nil
        t.setEventHandler {}
        t.cancel()
        attachLog("进程观察已停止")
    }

    /// 当前游戏进程快照。供主线程同步读取一次。
    ///
    /// 用 `queue.sync` 而不是加锁：写入方只有 `queue` 自己，`sync` 天然互斥。
    /// 安全性前提：轮询任务**不会**同步回调主线程（下面 `publish` 走 async），
    /// 所以主线程 `sync` 到队列不会与「队列等主线程」形成环。
    func snapshot() -> (pid: pid_t, path: String)? {
        queue.sync { current }
    }

    // MARK: - 轮询

    private func poll() {
        let found = Self.findGameProcess()
        let previous = current

        switch (previous, found) {
        case (nil, nil):
            return

        case (nil, let found?):
            current = found
            attachLog("发现游戏进程 pid=\(found.pid) path=\(found.path)")
            publish(.appeared(pid: found.pid, path: found.path))

        case (let previous?, nil):
            current = nil
            attachLog("游戏进程已退出 pid=\(previous.pid)")
            publish(.exited(pid: previous.pid))

        case (let previous?, let found?) where previous.pid != found.pid:
            // 旧进程没了、新进程起来（LaunchServices 二次拉起）。先报退出再报出现，
            // 让协调器按「换进程」处理，而不是把新 pid 当成同一局的延续。
            current = found
            attachLog("游戏进程更换：\(previous.pid) → \(found.pid)")
            publish(.exited(pid: previous.pid))
            publish(.appeared(pid: found.pid, path: found.path))

        case (let previous?, let found?):
            // 同一 pid 且路径未变：稳态，不发布事件、不写日志。
            // 路径理论上不变（进程换了路径就是换了可执行文件），保守更新一次。
            if previous.path != found.path {
                current = found
                attachLog("游戏进程路径变化 pid=\(found.pid) path=\(found.path)")
                publish(.appeared(pid: found.pid, path: found.path))
            }
        }
    }

    /// 扫描全部 pid，返回第一个白名单命中的游戏进程。
    ///
    /// 用 `proc_listpids` 而不是 `sysctl`：与 Anomaly 侧
    /// （`main.cpp:180-190` 的 WaitForTarget）同一 API，行为可直接对照。
    private static func findGameProcess() -> (pid: pid_t, path: String)? {
        let requiredBytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard requiredBytes > 0 else {
            // 拿不到全表不是「没有游戏」：可能是内核拒绝/资源耗尽。
            // 这里不写日志刷屏（2 秒一次会填满日志），交给协调器的稳态显示。
            return nil
        }

        // 与 C++ 侧同样的余量策略：多留 64 个槽位，避免两次调用之间进程数增长。
        let capacity = Int(requiredBytes) / MemoryLayout<pid_t>.size + 64
        guard capacity > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: capacity)
        let receivedBytes = proc_listpids(
            UInt32(PROC_ALL_PIDS), 0, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard receivedBytes > 0 else { return nil }

        let count = Int(receivedBytes) / MemoryLayout<pid_t>.size
        for index in 0..<min(count, pids.count) {
            let pid = pids[index]
            guard pid > 0 else { continue }
            guard let path = executablePath(of: pid) else { continue }
            if isGamePath(path) { return (pid, path) }
        }
        return nil
    }

    /// 取某 pid 的可执行文件路径（只读，不碰目标状态）。
    ///
    /// ⚠️ `PROC_PIDPATHINFO_MAXSIZE` 在 Swift 里**导入不了**（它是
    /// `4 * MAXPATHLEN` 这种依赖宏展开的宏，Clang importer 会报
    /// "cannot find in scope"）。它的真实值经预处理器确认是 4096，
    /// 故直接用等价字面量，并在传入时以 buffer 长度为准。
    private static func executablePath(of pid: pid_t) -> String? {
        let capacity = 4 * 1024            // = PROC_PIDPATHINFO_MAXSIZE
        var buffer = [CChar](repeating: 0, count: capacity)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }  // 进程已退出 / 无权限读路径
        return String(cString: buffer)
    }

    // MARK: - 主线程交接

    private func publish(_ event: Event) {
        DispatchQueue.main.async { [weak self] in
            self?.onEvent?(event)
        }
    }
}

// MARK: - 日志

/// 写入项目既有的 debug 日志汇（`/tmp/aurora_debug.log`）。
///
/// 【为什么不用 `dlog`】`dlog` 是 `DriveState` 的 **private** 方法
/// （`AuroraDriveApp.swift:6316`），Core 目录的同级类型调不到。项目里
/// 跨文件写日志的既有做法是直接走 `LogSink.shared.append`
/// （先例：`App/PerfSelfTest.swift:536`）—— 同一个 target、同一份缓冲、
/// 同一条回退链，也自动进入 NextUI 的日志面板（`NXLogTap`）。
///
/// 行格式沿用 dlog 的 `HH:mm:ss [TAG] 正文`，这样 `NXLogTap.parse`
/// 能把它解析成带时间与 tag 的条目。
func attachLog(_ message: String) {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss"
    let line = "\(formatter.string(from: Date())) [AUTO-ATTACH] \(message)\n"
    LogSink.shared.append(Data(line.utf8), to: "/tmp/aurora_debug.log")
}
