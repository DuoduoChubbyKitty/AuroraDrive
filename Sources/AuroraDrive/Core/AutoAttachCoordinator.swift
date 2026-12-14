// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later

// ============================================================================
//  AutoAttachCoordinator.swift — 游戏进程出现时自动注入 Core 的协调器
//
//  【为什么需要】`GameProcessWatcher` 只负责“发现进程”，本组件负责“决策与
//    执行注入”：判断该 pid 是否已注入、启动已部署的 anomaly-attach、解析
//    stdout、失败退避。两件事分开，watcher 可以在别的场景复用。
//
//  【为什么不重新编译 anomaly-attach】它的 CDHash 必须保持
//    669aa389d45cd9b16a2cb4069e5198c1cc4ce424（本机 codesign 实测一致），
//    否则守护进程会拒绝。所以只调用已部署的钉死路径二进制。
//
//  【注入检测的可靠来源】`--check` 只做静态预检（dylib 存在/白名单/架构），
//    **不报告“是否已注入”**（见 Anomaly/apps/macos_attach/main.cpp:378-381），
//    故不用它做判据。改读 Core 运行期 state 目录的 `pak-mods.json`：其 `pid`
//    字段由运行期进程写入 `GetCurrentProcessId()`（pak_mod_runtime.cpp:1182），
//    注入成功后运行期就活在目标游戏进程里，故两者相等；再用 `kill(pid, 0)`
//    校验存活，排除「文件是上次遗留、进程早已退出」的误报。
//
//  【线程模型】事件回调在主线程（watcher 的约定），主线程只做决策与状态发布；
//    会阻塞的注入子进程放在私有串行队列执行。
//      · `isEnabled` / `lastState` / `started` —— 只在主线程读写；
//      · `injectedPids` / `failureCountByPath` —— 只在 `queue` 上读写。
//
//  【防重复】内存 Set + state 文件双层。同一 pid 只注入一次。
//  【换进程】pid 消失由 watcher 报 exited，本组件移除记录；watcher 每 2 秒
//    重新扫描，游戏被 LaunchServices 二次拉起时会再次报 appeared。
//  【失败退避】失败后不再干等下一次 `appeared`，而是主动用指数退避排下一次
//    重试：第 N 次重试前等待 `基准间隔 × 2^(N-1)`（封顶单次上限，累计等待
//    封顶总预算，尝试次数封顶 maxRetries），三重上限保证不会无限重试。
//    宿主刚启动、dyld 映像尚未就绪时，快速重试只会持续失败，退避把重试节奏
//    拉宽，等运行环境稳定后再试；三重上限任一触发即落失败终态日志，永久放弃
//    该路径，直到 App 重启。
// ============================================================================

import Foundation
import Darwin

final class AutoAttachCoordinator {

    static let shared = AutoAttachCoordinator()
    private init() {}

    // MARK: - 对外状态

    /// 三态：等待游戏启动 / 已注入 / 注入失败。
    enum AttachState {
        case waiting
        case attached(pid: pid_t)
        case failed(reason: String)

        /// 设置页状态行文案。
        var displayText: String {
            switch self {
            case .waiting:
                return "等待游戏启动"
            case .attached(let pid):
                return "已注入（PID \(pid)）"
            case .failed(let reason):
                return "注入失败：\(reason)"
            }
        }
    }

    /// 状态变化回调。**保证在主线程调用**（UI 只读）。
    var onStateChange: ((AttachState) -> Void)?

    /// 最近一次状态。**只在主线程写**（`publish` 里 `DispatchQueue.main.async`），
    /// 设置页在主线程序读一次 —— 与写入方同一线程，无需加锁。
    ///
    /// 【为什么不只靠 `onStateChange`】UI 是轮询读取，回调只在新状态出现时
    /// 触发；首次渲染与「状态未变」的持续显示都需要一个可同步读的快照。
    private(set) var lastState: AttachState = .waiting

    /// 自动注入开关（**默认开**，持久化到 UserDefaults）。只在主线程读写。
    ///
    /// 关闭后不再发起新注入；已注入的 Core 无法被本组件卸载（那是 Anomaly
    /// 侧的职责），状态行如实保留「已注入」。
    var isEnabled: Bool {
        get { enabled }
        set {
            guard enabled != newValue else { return }
            enabled = newValue
            UserDefaults.standard.set(newValue, forKey: Self.enabledDefaultsKey)
            attachLog("自动注入开关 → \(newValue ? "开" : "关")")
        }
    }

    private var enabled: Bool = {
        // 未写过 key = 首次运行 → 默认开；写过则尊重用户选择。
        UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }()

    private static let enabledDefaultsKey = "auroradrive.autoAttach.enabled"

    // MARK: - 内部状态

    private let queue = DispatchQueue(label: "aurora.autoattach", qos: .utility)

    /// 本次 App 会话内已成功注入的 pid（只在 `queue` 上读写）。
    private var injectedPids = Set<pid_t>()

    /// 同一 bundle 路径的连续失败计数（只在 `queue` 上读写）。
    private var failureCountByPath: [String: Int] = [:]

    /// 已排好、等待退避到点的重试路径（只在 `queue` 上读写）。
    /// 有调度时同一路径的后续 `appeared` 直接跳过，避免并发发起多次注入。
    private var retryScheduledPaths = Set<String>()

    /// 同一路径已累计的退避等待秒数（只在 `queue` 上读写）。成功即清零。
    private var backoffBudgetUsedByPath: [String: Double] = [:]

    /// 连续失败（尝试）上限。达到后停止重试，避免无脑轰炸。
    private static let maxRetries = 3

    /// 指数退避基准间隔（秒）。第 1 次重试前等这么久。
    private static let baseBackoffInterval: Double = 1.0

    /// 单次退避间隔上限（秒）。指数增长封顶，防止间隔无限膨胀。
    private static let maxBackoffInterval: Double = 30.0

    /// 同一路径累计退避等待的总预算（秒）。超出即落失败终态，不再重试。
    private static let maxTotalBackoffBudget: Double = 120.0

    /// 已部署的钉死路径二进制。绝对不要在 Swift 侧重编译/重签，也不要改成相对路径。
    private static let attachBinaryPath =
        ("~/Library/Application Support/AuroraDrive/observation-runtime/bin/anomaly-attach"
            as NSString).expandingTildeInPath

    /// Core dylib 的绝对路径，按 anomaly-attach 实际所在目录推导。
    ///
    /// 【为什么不省略 --dylib 让工具自己推导】`main.cpp:59-68` 的默认值是
    /// 「自身旁边再进一层 bin/Anomaly/」——那是构建树布局
    /// （build-macos/anomaly-attach → build-macos/bin/Anomaly/…）。部署包里
    /// attach 已经在 bin/ 内（bin/anomaly-attach → bin/Anomaly/…），默认值
    /// 会多算一层 bin，真机实测 `[x] dylib not found` 退出码 3（2026-12-06）。
    private static func coreDylibPath(forAttachBinary attachBinary: String) -> String {
        let directory = (attachBinary as NSString).deletingLastPathComponent
        if (directory as NSString).lastPathComponent == "bin" {
            // 部署包：bin/anomaly-attach → bin/Anomaly/Anomaly.Core.dylib
            return directory + "/Anomaly/Anomaly.Core.dylib"
        }
        // 构建树：build-macos/anomaly-attach → build-macos/bin/Anomaly/Anomaly.Core.dylib
        return directory + "/bin/Anomaly/Anomaly.Core.dylib"
    }

    /// Core 运行期 state 文件（含 pid 字段）。
    private static let stateFilePath =
        ("~/Library/Application Support/AuroraDrive/observation-runtime/bin/Anomaly/state/pak-mods.json"
            as NSString).expandingTildeInPath

    // MARK: - 生命周期

    /// 启动协调器（幂等）。App 退出前必须调用 `stop()`。
    func start() {
        guard !started else { return }
        started = true
        GameProcessWatcher.shared.onEvent = { [weak self] event in
            self?.handle(event)
        }
        GameProcessWatcher.shared.start()
        publish(.waiting)
        attachLog("自动注入协调器已启动（开关=\(isEnabled ? "开" : "关")）")
    }

    /// 停止协调器（幂等）。退出路径调用，确保后台轮询干净停下。
    func stop() {
        guard started else { return }
        started = false
        GameProcessWatcher.shared.onEvent = nil
        GameProcessWatcher.shared.stop()
        attachLog("自动注入协调器已停止")
    }

    /// 是否已启动（主线程）。
    private var started = false

    // MARK: - 事件处理

    /// 由 watcher 在主线程调用。
    private func handle(_ event: GameProcessWatcher.Event) {
        switch event {
        case .appeared(let pid, let path):
            guard isEnabled else { return }
            queue.async { [weak self] in
                self?.attachIfNeeded(pid: pid, path: path)
            }
        case .exited(let pid):
            queue.async { [weak self] in
                self?.injectedPids.remove(pid)
            }
        }
    }

    /// 决策并执行注入。只在 `queue` 上跑（可以阻塞等子进程）。
    private func attachIfNeeded(pid: pid_t, path: String) {
        // ① 防重复：本次会话已注入过。
        if injectedPids.contains(pid) { return }

        // ② 已有退避重试排队：同一路径不并发发起多次注入，等调度到点再跑。
        if retryScheduledPaths.contains(path) { return }

        // ③ 跨会话检测：state 文件记录同一 pid 且进程存活 → 视为已注入。
        if isInjected(pid: pid) {
            injectedPids.insert(pid)
            attachLog("游戏进程 pid=\(pid) 已在运行期注入，跳过")
            publish(.attached(pid: pid))
            return
        }

        // ④ 失败退避闸门：尝试次数 / 总预算双上限，任一触顶即落失败终态，
        //    只在刚触顶时落日志与上屏，之后静默 —— 进程再出现也不刷屏。
        let failures = failureCountByPath[path] ?? 0
        guard failures < Self.maxRetries else {
            if failures == Self.maxRetries {
                failureCountByPath[path] = failures + 1
                let reason = "同一路径连续失败 \(failures) 次，已达重试次数上限，停止重试"
                attachLog("\(reason)（path=\(path)）")
                publish(.failed(reason: reason))
            }
            return
        }
        guard (backoffBudgetUsedByPath[path] ?? 0) < Self.maxTotalBackoffBudget else {
            failureCountByPath[path] = failures + 1
            let reason = "同一路径退避总预算 \(Self.maxTotalBackoffBudget)s 已耗尽，停止重试"
            attachLog("\(reason)（path=\(path)，已失败 \(failures) 次）")
            publish(.failed(reason: reason))
            return
        }

        // ⑤ 执行注入。
        let outcome = runAttach(pid: pid)
        switch outcome {
        case .success:
            injectedPids.insert(pid)
            failureCountByPath[path] = 0
            backoffBudgetUsedByPath[path] = 0
            retryScheduledPaths.remove(path)
            attachLog("注入成功 pid=\(pid)")
            publish(.attached(pid: pid))
        case .alreadyInjected:
            injectedPids.insert(pid)
            failureCountByPath[path] = 0
            backoffBudgetUsedByPath[path] = 0
            retryScheduledPaths.remove(path)
            attachLog("注入器报告 already-injected，按已注入处理 pid=\(pid)")
            publish(.attached(pid: pid))
        case .failure(let reason):
            let next = failures + 1
            failureCountByPath[path] = next
            attachLog("注入失败 pid=\(pid) 第\(next)次：\(reason)")
            publish(.failed(reason: reason))
            scheduleRetry(for: path, pid: pid)
        }
    }

    // MARK: - 指数退避重试

    /// 为刚才失败的路径排一次退避重试。只在 `queue` 上调用。
    ///
    /// 【为什么再排一次而不是等下一次 `appeared`】同一 pid 的 `appeared`
    /// 只会在进程首次出现时发一次，干等等于不重试；宿主刚启动时 dyld 映像
    /// 未就绪，隔一小段再试才是有效重试。
    private func scheduleRetry(for path: String, pid: pid_t) {
        let attempts = failureCountByPath[path] ?? 0
        // 次数上限已由调用方把关，这里再守一次，防止将来新增调用点绕过闸门。
        guard attempts < Self.maxRetries else { return }

        let usedBudget = backoffBudgetUsedByPath[path] ?? 0
        // 第 N 次重试前的间隔 = 基准 × 2^(N-1)，封顶单次上限。
        let rawDelay = Self.baseBackoffInterval * pow(2.0, Double(attempts - 1))
        let delay = min(rawDelay, Self.maxBackoffInterval)
        let remainingBudget = Self.maxTotalBackoffBudget - usedBudget

        guard remainingBudget > 0 else {
            let reason = "同一路径退避总预算 \(Self.maxTotalBackoffBudget)s 已耗尽，停止重试"
            attachLog("\(reason)（path=\(path)，已失败 \(attempts) 次）")
            publish(.failed(reason: reason))
            return
        }
        // 本次等待不超过剩余预算：宁可缩短最后一次间隔，也不越过总预算。
        let waitSeconds = min(delay, remainingBudget)

        backoffBudgetUsedByPath[path] = usedBudget + waitSeconds
        retryScheduledPaths.insert(path)
        attachLog(
            "注入失败 pid=\(pid) 第\(attempts)次，退避 \(Self.formatSeconds(waitSeconds)) 秒后重试"
                + "（累计退避 \(Self.formatSeconds(usedBudget + waitSeconds))s"
                + " / 预算 \(Self.formatSeconds(Self.maxTotalBackoffBudget))s）")

        queue.asyncAfter(deadline: .now() + waitSeconds) { [weak self] in
            guard let self else { return }
            guard self.started else {
                // 协调器已停止（App 退出）：撤销调度标记，不再发起注入。
                self.retryScheduledPaths.remove(path)
                return
            }
            guard self.isEnabled else {
                self.retryScheduledPaths.remove(path)
                attachLog("自动注入已关闭，取消 pid=\(pid) 的第\(attempts)次重试")
                return
            }
            self.retryScheduledPaths.remove(path)
            // 重试前复核进程是否还活着：pid 可能已被系统复用，或游戏已退出。
            guard kill(pid, 0) == 0 else {
                self.failureCountByPath[path] = 0
                self.backoffBudgetUsedByPath[path] = 0
                attachLog("重试前发现 pid=\(pid) 已退出，放弃本次重试")
                return
            }
            self.attachIfNeeded(pid: pid, path: path)
        }
    }

    /// 退避秒数的日志格式：整数不带小数点，小数保留一位。
    private static func formatSeconds(_ seconds: Double) -> String {
        if seconds == seconds.rounded() { return String(Int(seconds)) }
        return String(format: "%.1f", seconds)
    }

    // MARK: - 注入检测

    /// 读 Core 运行期 state 文件，判断该 pid 是否已注入。
    private func isInjected(pid: pid_t) -> Bool {
        guard let data = FileManager.default.contents(atPath: Self.stateFilePath) else {
            return false
        }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              let recordedPid = dictionary["pid"] as? Int else {
            return false
        }
        guard pid_t(recordedPid) == pid else { return false }
        return kill(pid, 0) == 0      // 进程须仍存活，否则是陈旧文件
    }

    // MARK: - 执行注入

    private enum AttachOutcome {
        case success
        case alreadyInjected
        case failure(String)
    }

    /// 启动已部署的 anomaly-attach（只调用，不重编译/重签）。
    private func runAttach(pid: pid_t) -> AttachOutcome {
        guard FileManager.default.isExecutableFile(atPath: Self.attachBinaryPath) else {
            return .failure("注入器不存在：\(Self.attachBinaryPath)")
        }

        // 显式给 --dylib：不传就会落到 `main.cpp:59-68` 的默认推导，部署包会
        // 多算一层 bin 并报 `[x] dylib not found`（退出码 3，真机实测）。
        let corePath = Self.coreDylibPath(forAttachBinary: Self.attachBinaryPath)

        let task = Process()
        task.executableURL = URL(fileURLWithPath: Self.attachBinaryPath)
        // 契约：绝对路径、--wait-seconds 0（不等待游戏，由 watcher 负责发现）。
        task.arguments = [
            "--pid", String(pid),
            "--dylib", corePath,
            "--wait-seconds", "0",
        ]

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe

        do {
            try task.run()
        } catch {
            return .failure("注入器启动失败：\(error.localizedDescription)")
        }

        // 先读到 EOF 再等退出：输出很小（几行），但反过来写会在大输出时死锁。
        let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let output = String(decoding: outputData, as: UTF8.self)

        if output.contains("already-injected") {
            return .alreadyInjected
        }
        guard task.terminationStatus == 0 else {
            return .failure(Self.userReadableFailure(from: output))
        }
        // 退出码 0 但没看到最终确认行也不能算成功：`--check` 也会打 `[ok] static
        // preflight passed`（main.cpp:375-377），只有验证阶段的这行才证明 Core
        // 真的进了目标 dyld 镜像列表（main.cpp:401）。判据收紧，防协议变化静默。
        guard output.contains(Self.verifiedCoreMarker) else {
            return .failure("注入器返回成功但缺少最终确认：\(Self.firstErrorLine(in: output))")
        }
        return .success
    }

    /// 注入成功的唯一判据（`main.cpp:401` 的最终一行）。
    private static let verifiedCoreMarker = "[ok] Core is in target dyld image list"

    /// 把 anomaly-attach 的 stdout 失败原因映射成用户可读中文。
    ///
    /// 工具会打印 `[1/4]`..`[4/4]` 阶段与 `[x]` 分类（main.cpp:338-400）；
    /// 取第一条 `[x]` 行做映射，找不到就退回最后一行。
    private static func userReadableFailure(from output: String) -> String {
        let errorLine = firstErrorLine(in: output)
        if errorLine.isEmpty { return "未知原因（注入器无输出）" }

        if errorLine.contains("dylib not found") { return "运行库缺失（dylib not found）" }
        if errorLine.contains("cannot resolve the default dylib path") { return "运行库路径无法解析" }
        if errorLine.contains("outside the game bundle whitelist") { return "目标不在游戏白名单" }
        if errorLine.contains("Core image verification failed") { return "核心镜像校验失败" }
        if errorLine.contains("RunDlopen failed") { return "注入器加载失败" }
        if errorLine.contains("target-unavailable") { return "目标进程不可用" }
        if errorLine.contains("target rejected by preflight") { return "目标预检未通过" }
        if errorLine.contains("--pid requires a positive process id") { return "PID 无效" }

        // 兜底：去掉 `[x] ` 前缀保留原文，便于定位（不吞原始错误）。
        return errorLine
            .replacingOccurrences(of: "[x] ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func firstErrorLine(in output: String) -> String {
        let lines = output.split(separator: "\n").map(String.init)
        if let line = lines.first(where: { $0.contains("[x]") }) { return line }
        return lines.last ?? ""
    }

    // MARK: - 主线程交接

    private func publish(_ state: AttachState) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lastState = state
            self.onStateChange?(state)
        }
    }
}

// 日志：本文件的 `attachLog` 调用指向 `GameProcessWatcher.swift` 的同一份实现
// （同 target 内的全局函数，重复定义会被编译器判 invalid redeclaration）。
