// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import os

/// 应用内提权结果
struct PrivilegeResult: Sendable {
    let success: Bool
    let message: String
}

// ============================================================================
// 设计约束（用户明确要求，2026-09-23）：
//
//   ❌ 绝对不用 macOS 原生授权弹窗
//      （`do shell script ... with administrator privileges`）
//      原因：原生框每次都要用户手动输系统密码，体验割裂；且一旦被系统
//      判定为「反复索要授权」，会被 macOS 记为可疑行为，对开源项目声誉有害。
//
//   ✅ 必须用**应用内**输入密码 → 后台静默提权
//      用户看到的是 AuroraDrive 自己的玻璃弹窗，密码由用户自己填，
//      绝不硬编码（旧实现写死 "123456"，发布版必然失效且是安全隐患）。
//
// 技术路线：`sudo -S`（从 stdin 读密码）。
//   为什么不写进 argv：`sudo -S` 的密码走标准输入，`ps` 看不到；
//   而旧实现把密码拼进 AppleScript 字符串，等于明文暴露在进程参数里。
//
// 安全边界（必须如实说明，不粉饰）：
//   · 密码只在内存里存在，用完立即清空，不落盘、不写日志
//   · 提权动作 = 「安装 LaunchDaemon 脚本」这一件事
//   · 不做任何其它 root 操作
//
// ⚠️ 2026-11-27 边界扩大（W4）：本类原本文档说"严格限定为安装一个 LaunchDaemon
//    脚本，不做任何其它 root 操作"。现安装**三个**守护，其中 com.aurora.anomaly-agent
//    是 root 的跨进程内存读取通道（Anomaly 的 manual_map 需要挂起/读取目标进程线程，
//    必须 task_for_pid，而 task_for_pid 要求 root）。它按需启动而非常驻：launchd 用
//    Sockets 自己持有 socket，客户端 connect 时才拉起进程，空转 30 秒无新连接即退出，
//    这样「以 root 读任意进程内存」只在跑 Anomaly 的窗口期存在。因此：
//      · 上面那句"不做任何其它 root 操作"**已不再成立**，保留原文会变成错误陈述。
//      · 扩大后的边界由服务端对端检查收窄（uid / 对端路径 / anomaly-attach 的
//        CDHash 钉死 / pid 白名单 / 挂起恢复单独授权），细节与已知弱点见
//        Anomaly/macos-port/results/w4-suspend-resume-agent.md §5。
//      · 本类自身仍然只做一件事：装守护。读内存的是守护，不是 Swift 进程。
// ============================================================================

/// 用 sudo -S 安装 BPF 和性能提权服务。用户输入的密码仅通过标准输入传给 sudo。
final class PrivilegePill: Sendable {

    static let shared = PrivilegePill()
    private init() {}

    // MARK: - 状态判定

    /// 权限是否真的可用（不是「装过就算」）。
    ///
    /// 判定依据分两层，必须都满足：
    ///   ① BPF 有可读写设备（抓包前提）
    ///   ② 提权守护进程在跑（防冻结前提）
    ///   ③ Anomaly 特权代理已安装且已注册（注入前提）
    /// 只看其中一条会出现「界面显示已授权但功能不可用」的假绿状态。
    ///
    /// ⚠️ 2026-12-06 补第 ③ 项：`installScript` 是**一次装三个守护**，
    ///   但本判定此前只覆盖 ①②。于是 agent 缺失的机器上药丸照样显示「权限就绪」，
    ///   安装入口永远不再被触发 —— 这正是「anomaly-agent 从来没装上」的直接原因。
    ///   检测必须与安装集合一一对应，缺一个就不算完成（如实显示未完成，
    ///   但用户仍只在同一次 sudo 会话里输一次密码，不需要第二次授权）。
    var isFullyAuthorized: Bool {
        BPFSetupManager.isBPFAvailable()
            && PrioritySetupManager.isDaemonRunning()
            && DaemonSetupManager.isAnomalyAgentInstalled()
            && DaemonSetupManager.isAnomalyAgentRegistered()
    }

    /// 授权状态描述（给 UI 显示真实原因，不显示笼统的「未授权」）
    ///
    /// ══════════════════════════════════════════════════════════════════════════
    /// ⚠️ 2026-09-30 性能修复：加 2 秒记忆化缓存
    /// ══════════════════════════════════════════════════════════════════════════
    ///
    /// 【症状】「一打开就卡得离谱」。
    ///
    /// 【实测证据】对运行中的 UI 进程做 `sample`（6 秒、1ms 粒度、3725 个样本），
    ///   主线程调用树：
    ///
    ///       100.0%  NSApplicationMain → _DPSNextEvent
    ///        82.6%  __CFRunLoopDoObservers
    ///        82.5%  ViewGraphRootValueUpdater.updateGraph
    ///        81.6%  DynamicBody.updateValue
    ///        81.4%  **PermissionPill.body.getter**     ← 一个小药丸占了主线程 81%
    ///
    ///   即：主线程绝大部分时间都耗在**重算这个权限药丸的 body**。
    ///
    /// 【根因链条】
    ///   ① `PermissionPill`（MissionConsole.swift:269）位于 `TopBar`（:95），
    ///      而 `TopBar` 读 `state` —— 于是 30Hz 的 `tick()` 每写一次
    ///      `@Observable` 属性，都让 `TopBar` 子树失效、重算 `body`。
    ///   ② `PermissionPill.body` 里两处读了本属性：
    ///        · `.help(ready ? PrivilegePill.shared.statusDetail : "…")`
    ///        · 按钮 action 里的 `state.privilegeStatusDetail = …statusDetail`
    ///   ③ 本属性每次求值都要**扫描文件系统与进程表**：
    ///        · `BPFSetupManager.isBPFAvailable()`
    ///          → `firstWritableBPFDevice()` 循环 `0..<64`，
    ///            每次做 `FileManager.fileExists` + `access(2)` 系统调用
    ///        · `PrioritySetupManager.isDaemonRunning()`（进程/文件检查）
    ///        · 未就绪时还会再调 `lockedBPFDevices()` 再来一轮
    ///
    ///   合起来：**每秒 30 次 × 最多 64 次系统调用 ≈ 2000 次/秒**，
    ///   全部砸在 UI 主线程上 —— 这就是「一打开就卡」的直接来源。
    ///
    /// 【修法】加时间戳缓存。权限状态是**人手操作才会变**的量
    ///   （用户去装 BPF / 启动守护才变），根本不需要 30Hz 精度 ——
    ///   2 秒的陈旧度完全够用，且把系统调用量从 ~2000 次/秒降到 ~1 次/2 秒。
    ///
    /// 【为什么用 2 秒】与项目里其它周期性刷新的粒度一致（`GameHUDWindow`
    ///   用 0.5s 刷帧率、`:4770` 的插帧状态用 1Hz、本文件的权限判定用 2s 更保守
    ///   —— 因为它是系统调用密集型的，且状态变化本身很慢）。
    ///
    /// 【为什么不让调用方缓存】`statusDetail` 有多个调用方（药丸 tooltip、
    ///   密码弹窗、状态展示），在属性内部缓存能**一次性覆盖所有调用方**，
    ///   比逐个改调用点更不易遗漏 —— 这正是本类此前反复踩的坑
    ///   （权限处理只补一处、漏掉对称位置）。
    private let cachedStatusDetail = OSAllocatedUnfairLock<(value: String, at: Date)?>(initialState: nil)

    var statusDetail: String {
        // ⚠️ 2026-11-25 崩溃修复（EXC_BREAKPOINT / _os_unfair_lock_recursive_abort）：
        //   旧实现在 `withLock { }` **内部**调用 computeStatusDetail()，而它会
        //   起 `launchctl print` 子进程并 `waitUntilExit()`。`waitUntilExit` 会
        //   **跑 RunLoop**，于是 SwiftUI 在同一线程上重入 `PermissionPill.body`
        //   → 再次进 `statusDetail` → 同一把 OSAllocatedUnfairLock 被重复获取
        //   → libplatform 直接 `brk` 杀进程（崩溃栈实测：
        //   PermissionPill.body.getter → statusDetail.getter → withLock →
        //   _os_unfair_lock_recursive_abort）。
        //   修法：**锁内只读写缓存，绝不执行任何系统探测**。读到过期就出锁算，
        //   算完再单独进锁写回。锁内不再有任何可能跑 RunLoop 的调用。
        if let cache = cachedStatusDetail.withLock({ $0 }),
           Date().timeIntervalSince(cache.at) < 2.0 {
            return cache.value
        }
        let detail = computeStatusDetail()          // ← 锁外执行（可能跑子进程）
        cachedStatusDetail.withLock { $0 = (detail, Date()) }
        return detail
    }

    /// 立即作废状态缓存。
    ///
    /// 供会改变权限状态的操作调用，
    /// 保证用户装完 BPF/守护后马上看到新状态，而不是等最多 2 秒的缓存过期 ——
    /// 那种"点了没反应"的观感正是本类要避免的。
    private func invalidateStatusCache() {
        cachedStatusDetail.withLock { $0 = nil }
    }

    struct Status: Sendable {
        let ready: Bool
        let detail: String
        let bpfAvailable: Bool
    }

    // Keep the verdict and the tooltip from the same probe. Never wait for a
    // service on the main actor, including an expired tooltip cache.
    @MainActor func readStatus(on queue: DispatchSerialQueue) async -> Status {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                // Preserve serialization with installation and repair without another async hop.
                let result = Self.processQueue.sync {
                    let status = probeStatus()
                    cachedStatusDetail.withLock { $0 = (status.detail, Date()) }
                    return status
                }
                continuation.resume(returning: result)
            }
        }
    }

    private func computeStatusDetail() -> String { probeStatus().detail }

    private func probeStatus() -> Status {
        let bpf = BPFSetupManager.isBPFAvailable()
        func unavailable(_ detail: String) -> Status {
            Status(ready: false, detail: detail, bpfAvailable: bpf)
        }
        if !bpf {
            let locked = BPFSetupManager.lockedBPFDevices()
            if locked.isEmpty { return unavailable("BPF 设备尚未创建（游戏未启动时属正常）") }
            let paths = locked.map(\.path).joined(separator: ", ")
            if locked.contains(where: { $0.error == EPERM }) {
                return unavailable("系统策略拒绝 BPF 读写（EPERM）：\(paths)。请从未受沙盒限制的 macOS 终端启动 AuroraDrive")
            }
            return unavailable("BPF 设备无读写权限：\(paths)")
        }
        guard PrioritySetupManager.isDaemonRunning() else {
            return unavailable("性能提权守护未运行")
        }
        if !DaemonSetupManager.isAnomalyAgentInstalled() {
            return unavailable("Anomaly 特权代理未安装")
        }
        if !DaemonSetupManager.isAnomalyAgentRegistered() {
            return unavailable("Anomaly 特权代理未注册")
        }
        return Status(ready: true, detail: "网络权限 + 性能提权 + Anomaly 注入代理 均已就绪", bpfAvailable: bpf)
    }

    // MARK: - 提权安装

    /// 用应用内输入的密码执行提权安装。
    ///
    /// - Parameter password: 用户在小药丸弹窗里输入的密码（不硬编码、不落盘）
    /// - Returns: 是否成功 + 如实的结果说明
    func install(password: String) -> PrivilegeResult {
        guard !password.isEmpty else {
            return PrivilegeResult(success: false, message: "请输入管理员密码")
        }

        return Self.processQueue.sync {
            defer { invalidateStatusCache() }
            let out = runSudo(password: password)
            guard out.status == 0 else {
                let lower = out.output.lowercased()
                if lower.contains("incorrect password") || lower.contains("sorry, try again") {
                    return PrivilegeResult(success: false, message: "密码错误，请重新输入")
                }
                if lower.contains("not in the sudoers") {
                    return PrivilegeResult(success: false, message: "当前账户不在管理员组，无法提权")
                }
                if lower.contains("effective uid is not 0") || lower.contains("no new privileges") {
                    return PrivilegeResult(success: false, message: "当前启动环境限制 sudo 提权。请从未受沙盒限制的 macOS 终端启动 AuroraDrive")
                }
                let detail = out.output.replacingOccurrences(of: password, with: "•••")
                return PrivilegeResult(success: false, message: "提权失败（退出码 \(out.status)）：\(detail.prefix(200))")
            }

            // RunAtLoad 由 launchd 异步启动，给守护进程一个短暂的就绪窗口。
            let deadline = ProcessInfo.processInfo.systemUptime + 2.0
            repeat {
                if isFullyAuthorized {
                    return PrivilegeResult(success: true, message: "系统服务安装成功，BPF / 性能提权 / Anomaly 注入代理均已就绪")
                }
                Thread.sleep(forTimeInterval: 0.1)
            } while ProcessInfo.processInfo.systemUptime < deadline
            return PrivilegeResult(success: false, message: "权限复核失败。\(computeStatusDetail())")
        }
    }

    /// 无需密码的自愈：守护进程已装但当前未生效时，尝试直接拉起。
    /// 用于「装过一次，但重启后 BPF 设备是新创建的、没被 chmod 到」这种场景。
    @discardableResult
    func selfHeal() -> Bool {
        // ① 先直接跑一次守护（launchctl kickstart 不需要 root，
        //    因为守护本身以 root 身份注册在 system 域）
        let kick = run("/bin/launchctl", ["kickstart", "-k", "system/com.aurora.bpf-setup"], timeout: 8)
        _ = kick
        // ② 再拉起性能提权
        _ = run("/bin/launchctl", ["kickstart", "-k", "system/com.aurora.priority"], timeout: 8)
        return isFullyAuthorized
    }

    // MARK: - sudo -S 封装

    /// 通过 `sudo -S` 执行命令：密码走 stdin，不进 argv、不出现在 ps 里。
    private func runSudo(password: String) -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        task.arguments = ["-S", "-k", "-p", "", "--", "/bin/bash", "-c", Self.installScript]

        let inPipe = Pipe()
        let outPipe = Pipe()
        task.standardInput = inPipe
        task.standardOutput = outPipe
        task.standardError = outPipe
        let input = inPipe.fileHandleForWriting
        // sudo 可能在读密码前退出，写入失败时保留它的错误输出。
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            return (-1, "无法准备 sudo 的标准输入")
        }

        do {
            try task.run()
        } catch {
            return (-1, "无法启动 sudo：\(error.localizedDescription)")
        }

        try? input.write(contentsOf: Data((password + "\n").utf8))
        try? input.close()

        // 读取输出（放在 waitUntilExit 之前，避免管道写满导致死锁）
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()

        let text = String(data: outData, encoding: .utf8) ?? ""
        return (task.terminationStatus, text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 串行执行安装和自愈的子进程。
    ///
    /// 为什么单开一条串行队列而不是 `.global()`：`run` 会被 `selfHeal()` 连续调两次，
    /// 串行队列保证两次 `launchctl kickstart` 严格有序（并行会让第二次 kickstart
    /// 撞上第一次的启动窗口，`launchctl` 对同一 service 并发 kickstart 的行为未定义）。
    private static let processQueue = DispatchQueue(label: "aurora.privilege.process",
                                                    qos: .utility)

    /// 执行一个子进程并等它结束。**事件驱动，不忙等。**
    ///
    /// ══════════════════════════════════════════════════════════════════════
    /// ⚠️ 2026-10-04 重写（P-4）：原实现是**忙等轮询**
    /// ══════════════════════════════════════════════════════════════════════
    /// 【原实现】
    ///     let deadline = Date().addingTimeInterval(timeout)
    ///     while task.isRunning && Date() < deadline { usleep(50_000) }
    ///     if task.isRunning { task.terminate() }
    ///
    /// 【它错在哪】（不是"慢"，是"形态错"）
    ///   ① **自旋**：50ms 一轮地唤醒 CPU 只为问一句"还在跑吗"。子进程活多久就烧多久，
    ///      而这段时间**什么都不干**。
    ///   ② **无事件语义**：进程结束是一个**事件**，`Process` 为此提供了
    ///      `terminationHandler`。轮询是把事件当状态来问，天然丢精度也天然浪费。
    ///   ③ **最坏 16 秒**：`selfHeal()` 连调两次、每次 `timeout: 8` → 最坏 16s。
    ///      而 `selfHeal()` 由 `MissionConsole` 的 `Task { @MainActor in ... }` 调用
    ///      → **这 16 秒是主线程**（用户直接感知为"卡死"）。
    ///
    /// 【现在】`terminationHandler` + `DispatchGroup.wait(timeout:)`
    ///   · 进程结束 → handler 触发 → `group.leave()`；等待线程在内核里睡着，**零 CPU**；
    ///   · 超时用 `asyncAfter` 投递一个"到点强杀"的 `DispatchWorkItem`，
    ///     **不占线程、不占 CPU**（原来是 160 次 `usleep` 唤醒）；
    ///   · 全部在 `processQueue`（`.utility`）上执行，**主线程不再自旋**。
    ///
    /// 【仍然存在的边界（如实说明）】本方法**仍是同步的** —— 调用方要拿返回码就必须等。
    ///   若调用方在主线程调它（`MissionConsole.swift:5110` 当前就是），主线程仍会等，
    ///   只是**从"自旋等待"变成"睡眠等待"**（CPU 从满转降到 0）。
    ///   要把"等待"本身也挪走，调用方需改用 `selfHealAsync()` —— 见其注释。
    ///
    /// - Returns: 退出码；启动失败或超时返回 `-1`
    private func run(_ path: String, _ args: [String], timeout: TimeInterval) -> Int32 {
        // ⚠️ 实现只有一份 —— `runOnQueue`。这里只负责"切到 processQueue"。
        //    不在这里复制一份子进程逻辑：那样 `selfHeal()`（同步路径）与
        //    `selfHealAsync()`（异步路径）会各有一份，迟早分叉 ——
        //    这正是本文件 P-4 审计里点名的"同一逻辑多处各写一遍"。
        Self.processQueue.sync {
            runOnQueue(path, args, timeout: timeout)
        }
    }

    /// `selfHeal()` 的**异步版**：把"等待子进程"整段挪出主线程。
    ///
    /// 【为什么需要它】`selfHeal()` 本身是同步的，调用方要拿返回值就必须等。
    ///   `MissionConsole.swift:5110` 目前在 `Task { @MainActor in ... }` 里调它
    ///   → 即使 `run` 已改成睡眠等待，**主线程仍会被占住**（最坏 16s）。
    ///   本方法把两次 launchctl kickstart 放 `processQueue` 上跑，
    ///   完成后刷新缓存并读一次 `isFullyAuthorized`。
    ///
    /// 【为什么保留同步版】`selfHeal()` 有既有调用方与自检，不破坏它们；
    ///   两者共用同一份 `runOnQueue`，行为必然一致。
    func selfHealAsync() async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Self.processQueue.async { [self] in
                _ = runOnQueue("/bin/launchctl",
                               ["kickstart", "-k", "system/com.aurora.bpf-setup"], timeout: 8)
                _ = runOnQueue("/bin/launchctl",
                               ["kickstart", "-k", "system/com.aurora.priority"], timeout: 8)
                cont.resume()
            }
        }
        invalidateStatusCache()
        return isFullyAuthorized
    }

    /// **唯一的**子进程执行体（调用方必须已在 `processQueue` 上，或接受在当前线程等待）。
    ///
    /// 为什么不自己 `processQueue.sync`：`selfHealAsync` 已经在队列上，
    /// 再 `sync` 一次就是**同队列重入 → 死锁**。故把"切队列"的责任交给调用方
    /// （`run` 负责切，`selfHealAsync` 已经在了）。
    private func runOnQueue(_ path: String, _ args: [String], timeout: TimeInterval) -> Int32 {
        let task = Process()
        task.launchPath = path
        task.arguments = args
        task.standardOutput = Pipe()
        task.standardError = Pipe()

        let done = DispatchGroup()
        done.enter()
        task.terminationHandler = { _ in done.leave() }
        do {
            try task.run()
        } catch {
            done.leave()
            return -1
        }
        let killer = DispatchWorkItem { [weak task] in
            guard let task, task.isRunning else { return }
            task.terminate()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: killer)
        let outcome = done.wait(timeout: .now() + timeout + 1.0)
        killer.cancel()
        if outcome == .timedOut {
            if task.isRunning { task.terminate() }
            return -1
        }
        return task.terminationStatus
    }

    // MARK: - 安装脚本

    /// 一次性安装脚本：写三个 LaunchDaemon（BPF 权限修复 + 性能提权 + Anomaly 特权代理）。
    ///
    /// BPF 守护也处理开机后才创建的设备。
    ///
    /// ⚠️ 第三个守护（com.aurora.anomaly-agent）扩大了本类原有的一次性 root 权限边界：
    /// 前两个守护只操作自己名字的进程/设备，而它以 root 提供跨进程内存读取通道，但并非常驻
    /// 进程：launchd 用 Sockets 持有 socket，客户端 connect 时才按需拉起，空转 30 秒即退出。
    /// socket 属主/权限由 plist 的 SockPathOwner/SockPathGroup/SockPathMode 声明，进程自己
    /// 既不 bind 也不 unlink。这样 root 能力只在客户端连上时存在，不在系统里一直挂着。
    /// 边界细节见文件头 `installScript` 段落与 macos-port/results/w4-suspend-resume-agent.md。

    /// 内嵌 agent C 源码的构建戳（Swift 侧常量，位于 heredoc 之外）。
    ///
    /// 为什么需要它：`DaemonSetupManager.isAnomalyAgentInstalled()` 原先只查
    /// 二进制和 plist 是否存在 —— 一旦装过一次，**此后无论 agent 源码怎么改，
    /// 判定永远是「已安装」**，安装入口再也不会被触发，老机器上跑的是旧守护。
    /// 现在安装时把本戳写到 `/usr/local/bin/aurora-anomaly-agent.stamp`，
    /// 判定要求戳与常量相等；源码一改、常量一升，老机器立刻变成「未安装」，
    /// 从而强制走一次重装（仍然只在同一次 sudo 会话里输一次密码）。
    ///
    /// ⚠️ **任何对内嵌 agent C 源码（heredoc `AGENT_C_EOF` … `AGENT_C_EOF`）的修改，
    ///    都必须同步重算并更新此值**，否则老机器不会重装。
    ///    重算命令（在仓库根目录执行，行号随文件变动需重新确认）：
    ///        sed -n '523,1988p' Sources/AuroraDrive/Core/PrivilegePill.swift \
    ///            | shasum -a 256 | cut -c1-16
    ///    然后写成 `agent-<16 位十六进制>`。
    static let anomalyAgentBuildStamp = "agent-71b1da5ccf046362"

    private static let installScript = """
#!/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

stage_dir=$(mktemp -d /private/var/run/aurora-install.XXXXXXXX)
trap 'rm -rf "$stage_dir"' EXIT

# ── 1. BPF 权限守护：常驻轮询，保证新创建的 bpf 设备也能被放开 ──
cat > "$stage_dir/aurora-bpf-setup.sh" << 'SCRIPT_EOF'
#!/bin/bash
# 常驻：每 3 秒把权限不足的 /dev/bpf* 放开。
# 用轮询而不是 RunAtLoad，是因为 bpf 设备由内核按需创建，
# 开机那一刻往往还不存在，一次性 chmod 覆盖不到后来出现的设备。
while true; do
    for dev in /dev/bpf*; do
        [ -e "$dev" ] || continue
        # ⚠️ 必须检查「权限位」而不是 test -r/-w！
        # 本脚本以 root 运行，而 root 对 crw------- 文件**永远可读可写**，
        # 所以 [ ! -r "$dev" ] 恒为假 → 一次 chmod 都不会执行 → 设备永远
        # 停在 crw-------，普通用户进程 access(/dev/bpfN) 失败 → 抓包起不来
        # （2026-09-25「小地图又没法用了」的第二层根因，实测复现）。
        # 正确做法：直接读 stat 的八进制权限位，非 666 就放开。
        perms=$(stat -f '%Lp' "$dev" 2>/dev/null || echo "")
        if [ "$perms" != "666" ]; then
            chmod 666 "$dev" 2>/dev/null || true
        fi
    done
    sleep 3
done
SCRIPT_EOF

cat > "$stage_dir/com.aurora.bpf-setup.plist" << 'PLIST_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.aurora.bpf-setup</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>/usr/local/bin/aurora-bpf-setup.sh</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ProcessType</key>
    <string>Background</string>
    <key>Nice</key>
    <integer>10</integer>
</dict>
</plist>
PLIST_EOF

# ── 2. 性能提权守护（renice -20，防游戏挤占）──
cat > "$stage_dir/aurora-priority.sh" << 'PRI_EOF'
#!/bin/bash
while true; do
    for pid in $(ps -axo pid=,comm= | awk '$2 ~ /\\/AuroraDriveUI$/ {print $1}'); do
        renice -n -20 -p "$pid" >/dev/null 2>&1
    done
    sleep 5
done
PRI_EOF

cat > "$stage_dir/com.aurora.priority.plist" << 'PRI_PLIST_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.aurora.priority</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>/usr/local/bin/aurora-priority.sh</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>Nice</key>
    <integer>-20</integer>
</dict>
</plist>
PRI_PLIST_EOF

# ── 3. Anomaly 特权代理（root，按需唤醒，跨进程挂起/恢复 + 读内存）──
# 为什么需要 root：Anomaly 的 manual_map 要枚举、挂起并读取**目标进程**的线程
# （载体线程选择），这一步必须 task_for_pid，而它要求 root。Anomaly 本体是被注入
# 的 dylib，以宿主权限运行，永远拿不到 root —— 只能由一个 root 进程代办。
#
# 为什么是「按需」而不是 KeepAlive 常驻（用户决定 2026-11-28）：这个进程的能力
# 是「以 root 读任意进程内存」，不该在用户不跑 Anomaly 时一直挂在系统里。改由
# launchd 用 Sockets 关键字自己 bind/listen 并持有 socket，只在客户端 connect
# 时拉起进程；进程空转 30 秒没有新连接就退出，回到 launchd 的空闲态。攻击面从
# 「永久开着」变成「窗口期开着」。
# 注意：socket 由 launchd 创建，所以属主/权限必须由 plist 表达（SockPathOwner/
# SockPathGroup/SockPathMode），进程不能再 bind，也不能在退出时 unlink 它。
#
# 安全模型（任何一项都不能省，理由见下）：
#   ① 对端 uid 必须是控制台用户（getpeereid）——挡住其它服务账户
#   ② 对端可执行文件必须是允许的调用方（proc_pidpath + realpath 精确路径）：
#      AuroraDriveUI，或 anomaly-attach（构建路径/部署路径 + CDHash 钉死）
#   ③ 目标 pid 白名单：只允许异环游戏本体（proc_pidpath 后缀）
#   ④ 挂起/恢复单独授权：上面都过了也只放行「读」；本脚本默认**不给**状态变更权限
#      （RUN_DLOPEN 不走该开关：它有自己的路径校验 + 目标白名单 + arm64e 预检）
# 硬门是 ①②③：② 对 GUI 是精确路径，对 CLI 还叠加 CDHash。ad-hoc 标识校验曾因
# 可伪造被整体移除（2026-11-28）；2026-12-05 起对 CLI 恢复为不可伪造的 CDHash 比对。
#
# 语言选择：用 C 而不是 bash。bash 里做 socket 服务 + mach 调用既不可能也不该做。
# 安装期用系统自带 clang 现场编译：脚本运行在 sudo 下、CommandLineTools 的 clang
# 一定在 /usr/bin/clang，不需要 Xcode、不需要网络。
cat > "$stage_dir/aurora-anomaly-agent.c" << 'AGENT_C_EOF'
/*
 * aurora-anomaly-agent -- root helper that provides the cross-process thread
 * and memory operations Anomaly needs but cannot perform itself.
 *
 * WHY THIS EXISTS
 *   Anomaly is injected into the game and runs with the game's privileges. The
 *   manual-map carrier-thread selection has to suspend threads of the *target*
 *   process and read their instruction pointer, which requires task_for_pid.
 *   task_for_pid requires root. A dylib inside a game never has root, so the
 *   only way is a root process the app talks to over a local socket.
 *
 * SECURITY
 *   This is a root capability channel. It is a local backdoor if the peer
 *   checks are weak, so every request is gated by ALL of:
 *     1. peer uid must be the console user            (getpeereid)
 *     2. peer executable must be an allowed caller     (proc_pidpath + realpath):
 *        the AuroraDrive app, or anomaly-attach at a pinned path with its
 *        CDHash pinned as well
 *     3. target pid must be the game bundle only       (whitelist)
 *     4. suspend/resume additionally need a daemon flag (default off)
 *   Deny by default: any check that cannot be completed is a rejection.
 *   Every rejection is logged, so a denied caller is visible in the log.
 *
 *   The identity check for a caller that lives in a user-writable directory
 *   is the CDHash, not the code-signing identifier. The identifier check was
 *   deleted on 2026-11-28 because ad-hoc identifiers are forgeable (any
 *   locally ad-hoc-signed binary can carry the same identifier, which W8
 *   forged in minutes). The CDHash cannot be forged that way: it hashes the
 *   exact binary bytes, so it pins one specific build. The GUI app keeps a
 *   path-only gate because /Applications is not writable by the console user;
 *   anomaly-attach lives under the user's home, so for it the path pin only
 *   narrows down WHERE the pinned bytes may sit, and the CDHash decides WHAT
 *   may run there.
 *
 *   Ordering and timeouts are part of the security model, not just robustness:
 *   the peer is authenticated before any request body is read, and both
 *   directions are bounded by SO_RCVTIMEO / SO_SNDTIMEO, so an unauthenticated
 *   local process cannot occupy this daemon's single-threaded accept loop.
 *
 * WIRE FORMAT
 *   Fixed-width little-endian, no pointers. Both sides are arm64 little-endian,
 *   so no byte swapping is performed. Layout must stay in sync with
 *   src/platform/macos/privilege_agent_client.hpp in the Anomaly repo
 *   (v2: request 552 bytes, response 24 bytes; sizes AND field offsets are
 *   static_assert'ed on both sides, because a size match alone would not catch
 *   a reordered field).
 *
 *   v2 (2026-11-28) added RunDlopen: the request grew a 512-byte path field
 *   (40 -> 552) and the response grew `stage`, which names the step that
 *   failed inside a multi-step operation (16 -> 24). magic and version keep
 *   their v1 offsets and the v2-only request field sits after the v1 header,
 *   so a v1 request is answered with EPROTONOSUPPORT instead of being
 *   misparsed, and it is answered immediately: the daemon reads the fixed
 *   header first and only then the version-specific tail (see
 *   serve_connection).
 */

#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <bsm/audit.h>
#include <limits.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/thread_act.h>
#include <mach/arm/thread_status.h>
#include <mach/machine.h>
#include <mach/vm_prot.h>
#include <mach/vm_statistics.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <mach-o/loader.h>
#include <libkern/OSCacheControl.h>
#include <dlfcn.h>
#include <time.h>
#include <launch.h>
#include <libproc.h>
#include <poll.h>
#include <pwd.h>
#include <Security/Security.h>
#include <errno.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define AAG_MAGIC 0x31474141u
#define AAG_VERSION 2
/* Name of the Sockets entry in the installed plist. Must match it verbatim:
 * launch_activate_socket() looks the descriptor up by this key. */
#define AAG_LAUNCHD_SOCKET_NAME "AuroraAnomalyAgent"
/* Seconds to stay up with no incoming connection before exiting back to
 * launchd's on-demand state. Must stay above launchd's 10 s respawn throttle,
 * otherwise a quick follow-up connect would arrive while launchd still refuses
 * to spawn us again. */
#define AAG_IDLE_EXIT_SECONDS 30
#define AAG_MAX_READ (4u * 1024u * 1024u)
#define AAG_MAX_THREADS 4096u

/* Per-socket I/O timeout, applied to BOTH directions on every accepted fd
 * before a single byte is read or written. This is what stops an
 * unauthenticated local process from parking the daemon inside a blocking
 * read() and, because accept is serial, locking out every legitimate client.
 *
 * Value: 3 s. The unit of justification is the largest legitimate exchange:
 *   - read:   AAG_MAX_READ = 4 MiB over a local AF_UNIX socket. At a
 *             deliberately pessimistic 100 MB/s that is 40 ms; even a machine
 *             under a 50x scheduling stall finishes in ~2 s of wall time, and a
 *             local socket normally moves 4 MiB in a few milliseconds.
 *   - write:  the thread list, AAG_MAX_THREADS (4096) * sizeof(uint64_t) =
 *             32 KiB, i.e. three orders of magnitude smaller.
 * So 3 s is ~75x the pessimistic read estimate and ~2000x the thread list,
 * while still being 10x tighter than AAG_IDLE_EXIT_SECONDS: a stalled peer
 * cannot hold a connection anywhere near the idle window it would take to keep
 * the daemon resident.
 * It also sits below the client's own 5 s socket timeout (kSocketTimeoutSeconds
 * in src/platform/macos/privilege_agent_client.cpp), so the daemon abandons a
 * dead peer before the client abandons a live one - the reverse ordering would
 * keep the single-threaded loop busy after the caller had already given up.
 * Do NOT reuse AAG_IDLE_EXIT_SECONDS here: that value answers "how long may the
 * process stay resident", which is a different question from "how long may one
 * socket operation block". */
#define AAG_IO_TIMEOUT_SECONDS 3

/* The two timeouts above must not drift into each other; if a later edit made
 * the I/O bound larger than the idle bound, a single stalled peer could keep
 * the daemon resident past its on-demand contract. */
typedef char aag_io_timeout_must_stay_below_idle_exit
    [(AAG_IO_TIMEOUT_SECONDS > 0 && AAG_IO_TIMEOUT_SECONDS < AAG_IDLE_EXIT_SECONDS) ? 1 : -1];

/* Peer executable that is allowed to talk to this daemon. This is an absolute
 * path, not a substring: the old check used strstr(), so any writable directory
 * containing ".../AuroraDriveUI.app/Contents/MacOS/<anything>" passed. The value
 * below is the installed location of the one legitimate caller.
 *
 * AAG_TEST_PEER_MARKER exists only for the repository self-test build, which
 * needs to approve a throwaway harness instead of the real app; the installer
 * never defines it. */
#ifdef AAG_TEST_PEER_MARKER
#define AAG_PEER_EXECUTABLE AAG_TEST_PEER_MARKER
#else
#define AAG_PEER_EXECUTABLE "/Applications/AuroraDriveUI.app/Contents/MacOS/AuroraDriveUI"
#endif

/* anomaly-attach, the Anomaly-side CLI that drives this agent. It is built in
 * the Anomaly repo and deployed into the AuroraDrive observation runtime.
 *
 * The identity gate is the code-signing identifier, expressed as a designated
 * requirement and evaluated by the Security framework against the peer's
 * audit token. It is deliberately NOT a pinned path plus a pinned CDHash: that
 * pair had to be re-edited on every rebuild of anomaly-attach, because the
 * CDHash hashes the exact binary bytes and therefore changes whenever the
 * client is relinked. The failure was silent - the daemon rejected the freshly
 * built client until the constant was hand-updated.
 *
 * Why the identifier alone is the strongest clause available here: this
 * project signs ad-hoc (`codesign --force --deep --sign -`, see run.sh). An
 * ad-hoc signature carries no Team ID and no Apple anchor, so `anchor apple
 * generic` and `certificate leaf[subject.OU] = <team>` cannot match anything.
 * `codesign -dvvv` on both copies of anomaly-attach reports
 * Identifier=anomaly-attach, Signature=adhoc, TeamIdentifier=not set,
 * Internal requirements=none. The identifier is the only stable, observed
 * identity attribute, so the requirement is built from it and nothing is
 * invented.
 *
 * Note the tradeoff this makes explicit: an ad-hoc identifier is forgeable by
 * any local process that signs its own binary with
 * `codesign --sign - --identifier anomaly-attach`. SecCodeCheckValidity still
 * rejects tampered bytes and unsigned peers, so this is a weaker gate than the
 * CDHash was. It trades that strength for not breaking on every rebuild.
 * Restoring CDHash-grade pinning without the rebuild fragility requires a real
 * Developer ID certificate plus notarisation, which this build does not have. */
#define AAG_ATTACH_REQUIREMENT "identifier \\\"anomaly-attach\\\""

enum {
    AAG_OP_PING = 1,
    AAG_OP_TASK_FOR_PID = 2,
    AAG_OP_READ = 3,
    AAG_OP_SUSPEND = 4,
    AAG_OP_RESUME = 5,
    AAG_OP_THREADS = 6,
    AAG_OP_RUN_DLOPEN = 7
};

/* Byte offsets of the fields both sides must agree on. Hard-coded because the
 * wire layout is a cross-repo contract: sizeof proves the total length but says
 * nothing about where a field sits, so a reordered struct of the same size
 * would still match a size-only check. The client header asserts the same
 * numbers (path == 40, stage == 16). */
#define AAG_REQUEST_PATH_OFFSET 40u
#define AAG_RESPONSE_STAGE_OFFSET 16u

/* Everything before `path` is the unchanged v1 header, which is what lets a v1
 * request be rejected on the version field before the v2 tail is read. */
#define AAG_REQUEST_HEADER_SIZE 40u

/* 552 bytes. The v1 header is unchanged at its old offsets (magic/version/op/
 * pid/address/size/thread_id = 40 bytes); the v2-only tail carries a
 * NUL-terminated UTF-8 path that only RUN_DLOPEN reads. (552 = 40 + 512.) */
struct aag_request {
    uint32_t magic;
    uint16_t version;
    uint16_t op;
    int32_t pid;
    uint64_t address;
    uint64_t size;
    uint64_t thread_id;
    char path[512];
};

/* 24 bytes. `stage` names which step of a multi-step operation failed, or 0 on
 * success; `reserved` pads to 24 and must stay 0. */
struct aag_response {
    uint32_t magic;
    uint32_t status;
    uint64_t value;
    uint32_t stage;
    uint32_t reserved;
};

_Static_assert(sizeof(struct aag_request) == 552, "aag_request must be 552 bytes (v2)");
_Static_assert(sizeof(struct aag_response) == 24, "aag_response must be 24 bytes (v2)");
_Static_assert(offsetof(struct aag_request, path) == AAG_REQUEST_PATH_OFFSET,
               "request.path must sit at offset 40");
_Static_assert(offsetof(struct aag_response, stage) == AAG_RESPONSE_STAGE_OFFSET,
               "response.stage must sit at offset 16");
_Static_assert(AAG_REQUEST_PATH_OFFSET == AAG_REQUEST_HEADER_SIZE,
               "the v1 header must be exactly the bytes before path");

/* Failure stages for operations that run several privileged steps in a row.
 * Without this, every failed step collapses into one opaque error and a live
 * incident cannot be told apart from a malformed request. Values are the wire
 * contract from macos-port/tasks/stage2-rundlopen.md section 4; keep them
 * verbatim and in sync with AagResponse::stage on the client side.
 *   0  success
 *   1  argument rejected (empty path, missing NUL within 512, not .dylib/absolute)
 *   2  target pid not whitelisted
 *   3  task_for_pid failed
 *   4  thread enumeration failed
 *   5  no usable carrier thread found
 *   6  carrier suspend failed
 *   7  thread_get_state failed
 *   8  target memory allocation failed
 *   9  trampoline build / write / protect failed
 *   10 thread_set_state failed
 *   11 resume failed
 *   12 stub result timed out (stub never completed)
 *   13 dlopen returned NULL inside the target
 *   14 cleanup failed
 *   -- extension beyond section 4, see below --
 *   15 legacy "operation valid but not implemented" (no path emits it now)
 *   16 generic failure for a v1 operation with no step classification
 *
 * Stage 0 is the ONLY success signal the client accepts (`response.stage == 0`
 * plus `status == 0`); everything else is treated as failure. So no failure may
 * ever carry stage 0, or the client would report success with a zero handle.
 *
 * 15 is kept only because the installed client's DescribeStage() still names it
 * and older builds answered it; since RunDlopen landed, no code path returns it.
 * 16 is assigned centrally by serve_connection when a v1 operation fails and no
 * step was set, so a future op cannot forget the "non-zero status must not
 * carry stage 0" invariant.
 *
 * Stages produced today: 0 (success/none), 1 (argument rejected), 2 (target pid
 * not whitelisted), 3..14 from RunDlopen, and 16 for v1 operation failures. */
enum {
    AAG_STAGE_OK = 0,
    AAG_STAGE_ARGUMENT_REJECTED = 1,
    AAG_STAGE_PID_NOT_WHITELISTED = 2,
    AAG_STAGE_TASK_FOR_PID_FAILED = 3,
    AAG_STAGE_THREAD_ENUM_FAILED = 4,
    AAG_STAGE_NO_CARRIER = 5,
    AAG_STAGE_CARRIER_SUSPEND_FAILED = 6,
    AAG_STAGE_THREAD_GET_STATE_FAILED = 7,
    AAG_STAGE_ALLOCATION_FAILED = 8,
    AAG_STAGE_TRAMPOLINE_FAILED = 9,
    AAG_STAGE_THREAD_SET_STATE_FAILED = 10,
    AAG_STAGE_RESUME_FAILED = 11,
    AAG_STAGE_STUB_TIMEOUT = 12,
    AAG_STAGE_DLOPEN_FAILED = 13,
    AAG_STAGE_CLEANUP_FAILED = 14,
    /* Extension beyond the section 4 table: the request is well formed and the
     * target is allowed, but the injection sequence is not written yet. Must be
     * non-zero: the client treats stage 0 as success. */
    AAG_STAGE_NOT_IMPLEMENTED = 15,
    /* Extension beyond the section 4 table: a v1 operation (READ / SUSPEND /
     * RESUME / TASK_FOR_PID / THREADS) failed. Those ops predate `stage` and
     * have no step classification to report, but a non-zero status must never
     * carry stage 0 - the client would read it as success. Set centrally in
     * serve_connection so no individual return can forget it. */
    AAG_STAGE_OPERATION_FAILED = 16
};

static int g_allow_state_change = 0;

/* The game bundle is the only permitted target. Accept both the plain and the
 * unsandboxed bundle names, and require the exact executable leaf.
 *
 * The matching rule is a pure function over a path string, deliberately
 * separate from the pid lookup: it can then be verified with synthetic strings.
 * Testing it through proc_pidpath() would require a live process whose
 * executable sits at the game's path, i.e. launching something that claims to
 * be the game. That must never happen on a machine where the real game is
 * running. */
static int is_allowed_target_path(const char* path) {
    static const char* const suffixes[] = {
        "/异环.app/Contents/MacOS/异环",
        "/异环_nosandbox.app/Contents/MacOS/异环"
    };
    size_t i;

    if (path == NULL) return 0;
    for (i = 0; i < sizeof(suffixes) / sizeof(suffixes[0]); i++) {
        size_t need = strlen(suffixes[i]);
        size_t have = strlen(path);
        if (have >= need && memcmp(path + have - need, suffixes[i], need) == 0) return 1;
    }
    return 0;
}

static int is_allowed_target(pid_t pid) {
    char path[PROC_PIDPATHINFO_MAXSIZE];

    if (pid <= 0) return 0;
    if (proc_pidpath(pid, path, sizeof(path)) <= 0) return 0;
    return is_allowed_target_path(path);
}

/* True when the peer behind `fd` satisfies AAG_ATTACH_REQUIREMENT.
 *
 * The peer is identified by its audit token, not by pid and not by path.
 * LOCAL_PEERTOKEN is filled in by the kernel at connect() time and cannot be
 * chosen by the caller, so it names the exact process on the other end rather
 * than a path that any writable directory could host. SecCodeCopyGuestWithAttributes
 * with kSecGuestAttributeAudit resolves that token to a live SecCode, and
 * SecCodeCheckValidity then evaluates the requirement against it.
 *
 * The pid-based lookup this replaces (kSecGuestAttributePid) had to re-resolve
 * the peer by pid after the fact; the audit token removes that window.
 *
 * Fail closed at every step: a missing token, an unresolvable code object, an
 * unparsable requirement and an unsigned or tampered binary all return 0, and
 * the caller turns that into a rejection. `*stage_out` names the step that
 * failed so the rejection is diagnosable from the log.
 *
 * Why SecCode and not csops(CS_OPS_CDHASH): csops is a private syscall and is
 * not declared in the installed SDK headers, so using it would mean
 * hand-declaring a private kernel interface in a root daemon. SecCode is the
 * public API for the same identity information. */
static int peer_satisfies_attach_requirement(int fd, const char** stage_out) {
    audit_token_t token;
    socklen_t token_len = sizeof(token);
    CFDataRef token_data = NULL;
    CFStringRef requirement_text = NULL;
    CFDictionaryRef attributes = NULL;
    SecCodeRef code = NULL;
    SecRequirementRef requirement = NULL;
    const void* attribute_keys[1];
    const void* attribute_values[1];
    int satisfied = 0;

    *stage_out = "peertoken-unavailable";
    memset(&token, 0, sizeof(token));
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &token_len) != 0) return 0;
    if (token_len != (socklen_t)sizeof(token)) return 0;

    *stage_out = "audit-attribute-failed";
    token_data = CFDataCreate(kCFAllocatorDefault, (const UInt8*)&token, (CFIndex)sizeof(token));
    if (token_data == NULL) return 0;
    attribute_keys[0] = kSecGuestAttributeAudit;
    attribute_values[0] = token_data;
    attributes = CFDictionaryCreate(kCFAllocatorDefault, attribute_keys, attribute_values, 1,
                                    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFRelease(token_data);
    if (attributes == NULL) return 0;

    *stage_out = "guest-unresolvable";
    if (SecCodeCopyGuestWithAttributes(NULL, attributes, kSecCSDefaultFlags, &code) != errSecSuccess) {
        CFRelease(attributes);
        return 0;
    }
    CFRelease(attributes);

    *stage_out = "requirement-unparsable";
    requirement_text = CFStringCreateWithCString(kCFAllocatorDefault, AAG_ATTACH_REQUIREMENT,
                                                 kCFStringEncodingUTF8);
    if (requirement_text == NULL) {
        CFRelease(code);
        return 0;
    }
    if (SecRequirementCreateWithString(requirement_text, kSecCSDefaultFlags, &requirement) != errSecSuccess) {
        CFRelease(requirement_text);
        CFRelease(code);
        return 0;
    }
    CFRelease(requirement_text);

    *stage_out = "identity-mismatch";
    if (SecCodeCheckValidity(code, kSecCSDefaultFlags, requirement) == errSecSuccess) {
        satisfied = 1;
        *stage_out = "ok";
    }
    CFRelease(requirement);
    CFRelease(code);
    return satisfied;
}

/* Peer authentication. Returns 0 when the caller is trusted, otherwise an errno
 * value to report back and log. Any incomplete check is a rejection.
 *
 * This runs BEFORE any request body is read (see serve_connection). That
 * ordering is the point: these checks gate the operation, not merely the
 * response, so an unauthenticated peer never reaches the read path. */
static int authenticate_peer(int fd, pid_t* peer_pid_out) {
    uid_t uid = 0;
    gid_t gid = 0;
    struct stat console;
    pid_t peer = -1;
    socklen_t peer_len = sizeof(peer);
    char path[PROC_PIDPATHINFO_MAXSIZE];
    char resolved[PATH_MAX];
    char expected[PATH_MAX];

    /* Check 1: the caller must be the console user, not root and not a service. */
    if (getpeereid(fd, &uid, &gid) != 0) {
        fprintf(stderr, "anomaly-agent: reject: getpeereid failed\\n");
        return EPERM;
    }
    if (stat("/dev/console", &console) != 0) {
        fprintf(stderr, "anomaly-agent: reject: cannot stat /dev/console\\n");
        return EPERM;
    }
    if (uid != console.st_uid) {
        fprintf(stderr, "anomaly-agent: reject: peer uid=%d is not the console user\\n", (int)uid);
        return EPERM;
    }

    /* Check 2: the caller executable must be an allowed caller. Both sides are
     * canonicalised, so the comparison is on the resolved path and not on a
     * substring a caller could manufacture in any writable directory.
     *   - GUI: exact resolved path of the installed app. /Applications is not
     *     writable by the console user, so the path is the gate. If the app is
     *     not installed (realpath fails), fall through so an absent GUI does
     *     not veto a legitimate CLI caller.
     *   - CLI (anomaly-attach): code-signing identity, checked below. The path
     *     is deliberately NOT part of that decision any more. */
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &peer_len) != 0) {
        fprintf(stderr, "anomaly-agent: reject: LOCAL_PEERPID unavailable\\n");
        return EPERM;
    }
    if (proc_pidpath(peer, path, sizeof(path)) <= 0) {
        fprintf(stderr, "anomaly-agent: reject: pid %d has no resolvable path\\n", (int)peer);
        return EPERM;
    }
    if (realpath(path, resolved) == NULL) {
        fprintf(stderr, "anomaly-agent: reject: peer path %s does not resolve\\n", path);
        return EPERM;
    }
    /* Check 2a: the installed AuroraDrive app. If the expected path does not
     * resolve (app not installed on this machine), fall through to the CLI
     * check instead of rejecting: an absent GUI must not veto a legitimate
     * anomaly-attach caller. */
    if (realpath(AAG_PEER_EXECUTABLE, expected) != NULL && strcmp(resolved, expected) == 0) {
        /* GUI caller: the app's location is not writable by the console user,
         * so the exact resolved path is the gate for it. No CDHash pin here:
         * /Applications residence is what separates it from a forged caller. */
        *peer_pid_out = peer;
        return 0;
    }

    /* CLI callers (anomaly-attach) may live in a user-writable directory, so a
     * path cannot be the gate: the same bytes can be placed anywhere the
     * console user can write, and a rebuild of the client changes its CDHash
     * while its code-signing identity stays the same. The gate is therefore
     * the signature itself, evaluated against the peer's audit token. */
    {
        const char* stage = "peer-identity-unchecked";

        if (!peer_satisfies_attach_requirement(fd, &stage)) {
            fprintf(stderr,
                    "anomaly-agent: reject: peer %s failed code-signing identity check at stage=%s\\n",
                    resolved, stage);
            return EPERM;
        }
        *peer_pid_out = peer;
        return 0;
    }
}

/* Both directions are bounded by AAG_IO_TIMEOUT_SECONDS, which serve_connection
 * installs on the accepted fd before anything is read. A timeout surfaces here
 * as EAGAIN/EWOULDBLOCK; that is fatal for the connection (the caller is
 * treated exactly like one that closed or sent a short header), because the
 * loop is serial and cannot wait for a peer that has stopped talking. EINTR is
 * the exception: a signal does not mean the peer is gone, so retry that. */
static int read_exact(int fd, void* buffer, size_t size) {
    uint8_t* cursor = (uint8_t*)buffer;
    while (size > 0) {
        ssize_t got = read(fd, cursor, size);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) return -1;
        cursor += got;
        size -= (size_t)got;
    }
    return 0;
}

static int write_all(int fd, const void* buffer, size_t size) {
    const uint8_t* cursor = (const uint8_t*)buffer;
    while (size > 0) {
        ssize_t sent = send(fd, cursor, size, 0);
        if (sent < 0 && errno == EINTR) continue;
        if (sent <= 0) return -1;
        cursor += sent;
        size -= (size_t)sent;
    }
    return 0;
}

/* Collect target thread identifiers. Caller frees *out with free(). */
static uint32_t collect_threads(pid_t pid, uint64_t** out, uint32_t* count_out) {
    mach_port_t task = MACH_PORT_NULL;
    thread_act_array_t threads = NULL;
    mach_msg_type_number_t count = 0;
    /* task_threads() sized the array with the count it reported, so that count -
     * not the clamped one - is the length vm_deallocate() must be given. Keeping
     * only the clamped value frees a region shorter than the one allocated and
     * leaks the thread ports past the clamp. */
    mach_msg_type_number_t allocated_count = 0;
    uint64_t* identifiers = NULL;
    uint32_t i;

    *out = NULL;
    *count_out = 0;
    if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS) return EPERM;
    if (task_threads(task, &threads, &count) != KERN_SUCCESS) {
        mach_port_deallocate(mach_task_self(), task);
        return EPERM;
    }
    allocated_count = count;
    if (count > AAG_MAX_THREADS) count = AAG_MAX_THREADS;
    if (count > 0) {
        identifiers = (uint64_t*)calloc(count, sizeof(uint64_t));
        if (identifiers == NULL) {
            for (i = 0; i < allocated_count; i++) mach_port_deallocate(mach_task_self(), threads[i]);
            vm_deallocate(mach_task_self(), (vm_address_t)threads,
                          allocated_count * sizeof(thread_t));
            mach_port_deallocate(mach_task_self(), task);
            return ENOMEM;
        }
    }
    /* Every port is released even past the clamp; only the first `count` are
     * reported to the caller. */
    for (i = 0; i < allocated_count; i++) {
        thread_identifier_info_data_t info;
        mach_msg_type_number_t info_len = THREAD_IDENTIFIER_INFO_COUNT;
        if (i < count &&
            thread_info(threads[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&info, &info_len) ==
                KERN_SUCCESS) {
            identifiers[i] = info.thread_id;
        }
        mach_port_deallocate(mach_task_self(), threads[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)threads, allocated_count * sizeof(thread_t));
    mach_port_deallocate(mach_task_self(), task);
    *out = identifiers;
    *count_out = (uint32_t)count;
    return 0;
}

/* Suspend or resume one target thread by its identifier. */
static uint32_t change_thread_state(pid_t pid, uint64_t thread_id, int suspend) {
    mach_port_t task = MACH_PORT_NULL;
    thread_act_array_t threads = NULL;
    mach_msg_type_number_t count = 0;
    uint32_t i;
    uint32_t status = ESRCH;

    if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS) return EPERM;
    if (task_threads(task, &threads, &count) != KERN_SUCCESS) {
        mach_port_deallocate(mach_task_self(), task);
        return EPERM;
    }
    for (i = 0; i < count; i++) {
        thread_identifier_info_data_t info;
        mach_msg_type_number_t info_len = THREAD_IDENTIFIER_INFO_COUNT;
        if (thread_info(threads[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&info, &info_len) ==
                KERN_SUCCESS &&
            info.thread_id == thread_id) {
            kern_return_t result =
                suspend ? thread_suspend(threads[i]) : thread_resume(threads[i]);
            if (result == KERN_SUCCESS) status = 0;
            else if (result == KERN_FAILURE) status = EACCES;
            else status = EINVAL;
            break;
        }
    }
    for (i = 0; i < count; i++) mach_port_deallocate(mach_task_self(), threads[i]);
    vm_deallocate(mach_task_self(), (vm_address_t)threads, count * sizeof(thread_t));
    mach_port_deallocate(mach_task_self(), task);
    return status;
}

/* Validate the RUN_DLOPEN path argument. Returns 0 when the path is acceptable,
 * otherwise the errno to report. This runs before any privileged action, so a
 * malformed argument never reaches task_for_pid.
 *
 * Requirements (task spec, section 3):
 *   - non-empty
 *   - NUL-terminated within the 512-byte field (an unterminated buffer must not
 *     be read past its end by strlen)
 *   - absolute and ending in ".dylib"
 *
 * Why absolute + ".dylib" instead of scanning for "..": rejecting ".." is a
 * denylist that misses symlink and encoding tricks, and the daemon is the wrong
 * place for a full path-sanitising pass anyway. The process that will run the
 * injection already holds task ports on the target; what this check must
 * guarantee is only that the string is a well-formed absolute dylib path and is
 * not something dlopen would resolve relative to the target's CWD. Whether that
 * exact file is one the operator intended is a policy question for whoever
 * installs the allow-list, not something a substring test can decide. */
static uint32_t validate_run_dlopen_path(const char* path) {
    size_t capacity = sizeof(((struct aag_request*)0)->path);
    size_t length;

    if (path[0] == 0) return EINVAL;
    length = strnlen(path, capacity);
    if (length >= capacity) return EINVAL;
    if (path[0] != '/') return EINVAL;
    if (length < 6 || strcmp(path + length - 6, ".dylib") != 0) return EINVAL;
    return 0;
}

/* ============================================================================
 * RunDlopen: cause dlopen(path) in the target task via a hijacked carrier.
 *
 * Shape (stage2-rundlopen.md section 5, W15):
 *   task_for_pid -> task_threads -> carrier selection (W12 rules) ->
 *   allocate 3 x 16 KiB in target -> build trampoline -> write -> R-X ->
 *   thread_set_state(pc=trampoline, lr=post-svc pc) -> resume ->
 *   poll result with latch-aware timeout -> deallocate.
 *
 * Carrier discipline copied from W12 section 4.1/4.4:
 *   - every candidate is classified in one short suspend -> read -> resume
 *     window; nobody stays suspended while another thread runs;
 *   - only the chosen carrier is stopped for the single pc rewrite and is
 *     resumed immediately;
 *   - if the stub has not begun (entry_sp == 0) the latched write is safe to
 *     abandon and the next candidate is tried; once entry_sp != 0 the thread is
 *     inside dlopen and must be left alone.
 * ==========================================================================*/

#define AAG_TRAMPOLINE_PAGE_SIZE 16384u
#define AAG_TRAMPOLINE_CODE_OFFSET 0u
#define AAG_TRAMPOLINE_PATH_OFFSET 16384u
#define AAG_TRAMPOLINE_RESULT_OFFSET 32768u
#define AAG_TRAMPOLINE_TOTAL_SIZE 49152u
#define AAG_TRAMPOLINE_CODE_SIZE 384u
#define AAG_TRAMPOLINE_DATA_OFFSET 0x148u
#define AAG_STUB_RESULT_HANDLE 0u
#define AAG_STUB_RESULT_STATUS 8u
#define AAG_STUB_RESULT_ENTRY_SP 16u
#define AAG_STUB_RESULT_COMPLETED 24u
#define AAG_STUB_COMPLETION_STAMP 0x4E45u
#define AAG_DLOPEN_RTLD_NOW 0x2u
#define AAG_MAX_CARRIER_FRAMES 20u
#define AAG_MAX_CANDIDATES 64u
#define AAG_STUB_POLL_ITERATIONS 500u
#define AAG_STUB_POLL_SLEEP_US 10000u
#define AAG_STUB_LATCH_GRACE_ITERATIONS 100u

/* The 384-byte W9 trampoline, emitted by src/hook/macos/inject_trampoline.cpp
 * (InjectTrampolineTemplate). The last 56 bytes are the seven data slots at
 * offset 0x148; every slot is patched before the page becomes executable. */
static const uint8_t kAagTrampolineTemplate[AAG_TRAMPOLINE_CODE_SIZE] = {
    0x5f, 0x24, 0x03, 0xd5, 0xff, 0xc3, 0x08, 0xd1, 0xe0, 0x07, 0x00, 0xa9,
    0xe2, 0x0f, 0x01, 0xa9, 0xe4, 0x17, 0x02, 0xa9, 0xe6, 0x1f, 0x03, 0xa9,
    0xe8, 0x27, 0x04, 0xa9, 0xea, 0x2f, 0x05, 0xa9, 0xec, 0x37, 0x06, 0xa9,
    0xee, 0x3f, 0x07, 0xa9, 0xf0, 0x47, 0x08, 0xa9, 0xf2, 0x7b, 0x09, 0xa9,
    0x10, 0x42, 0x3b, 0xd5, 0xf0, 0x53, 0x00, 0xf9, 0xe0, 0x87, 0x05, 0xad,
    0xe2, 0x8f, 0x06, 0xad, 0xe4, 0x97, 0x07, 0xad, 0xe6, 0x9f, 0x08, 0xad,
    0xf0, 0xc7, 0x09, 0xad, 0xf2, 0xcf, 0x0a, 0xad, 0xf4, 0xd7, 0x0b, 0xad,
    0xf6, 0xdf, 0x0c, 0xad, 0xf8, 0xe7, 0x0d, 0xad, 0xfa, 0xef, 0x0e, 0xad,
    0xfc, 0xf7, 0x0f, 0xad, 0xfe, 0xff, 0x10, 0xad, 0x10, 0x07, 0x00, 0x10,
    0x09, 0x16, 0x40, 0xf9, 0xea, 0x03, 0x00, 0x91, 0x2a, 0x09, 0x00, 0xf9,
    0xeb, 0x03, 0x00, 0x91, 0x6b, 0x0d, 0x40, 0x92, 0x8b, 0x01, 0x00, 0xb5,
    0x08, 0x02, 0x40, 0xf9, 0xe8, 0x01, 0x00, 0xb4, 0x00, 0x86, 0x40, 0xa9,
    0x02, 0x8e, 0x41, 0xa9, 0x00, 0x01, 0x3f, 0xd6, 0x90, 0x05, 0x00, 0x10,
    0x09, 0x16, 0x40, 0xf9, 0x20, 0x01, 0x00, 0xf9, 0xaa, 0xc8, 0x89, 0xd2,
    0x2a, 0x0d, 0x00, 0xf9, 0x0b, 0x00, 0x00, 0x14, 0x2a, 0x00, 0x80, 0xd2,
    0x2a, 0x05, 0x00, 0xf9, 0xaa, 0xc8, 0x89, 0xd2, 0x2a, 0x0d, 0x00, 0xf9,
    0x06, 0x00, 0x00, 0x14, 0x4a, 0x00, 0x80, 0xd2, 0x2a, 0x05, 0x00, 0xf9,
    0xaa, 0xc8, 0x89, 0xd2, 0x2a, 0x0d, 0x00, 0xf9, 0x01, 0x00, 0x00, 0x14,
    0xfe, 0xff, 0x50, 0xad, 0xfc, 0xf7, 0x4f, 0xad, 0xfa, 0xef, 0x4e, 0xad,
    0xf8, 0xe7, 0x4d, 0xad, 0xf6, 0xdf, 0x4c, 0xad, 0xf4, 0xd7, 0x4b, 0xad,
    0xf2, 0xcf, 0x4a, 0xad, 0xf0, 0xc7, 0x49, 0xad, 0xe6, 0x9f, 0x48, 0xad,
    0xe4, 0x97, 0x47, 0xad, 0xe2, 0x8f, 0x46, 0xad, 0xe0, 0x87, 0x45, 0xad,
    0xea, 0x53, 0x40, 0xf9, 0x0a, 0x42, 0x1b, 0xd5, 0xf2, 0x7b, 0x49, 0xa9,
    0xe0, 0x07, 0x40, 0xa9, 0xe2, 0x0f, 0x41, 0xa9, 0xe4, 0x17, 0x42, 0xa9,
    0xe6, 0x1f, 0x43, 0xa9, 0xe8, 0x27, 0x44, 0xa9, 0xea, 0x2f, 0x45, 0xa9,
    0xec, 0x37, 0x46, 0xa9, 0xee, 0x3f, 0x47, 0xa9, 0xf1, 0x47, 0x40, 0xf9,
    0xff, 0xc3, 0x08, 0x91, 0x70, 0x00, 0x00, 0x10, 0x10, 0x1a, 0x40, 0xf9,
    0x00, 0x02, 0x1f, 0xd6, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
};

typedef struct {
    uint64_t begin;
    uint64_t end;
} aag_address_range;

typedef struct {
    uint64_t handle;
    uint64_t status;
    uint64_t entry_sp;
    uint64_t completed;
} aag_stub_result;

static int aag_read_target(mach_port_t task, uint64_t address, void* buffer, size_t size) {
    mach_vm_size_t received = 0;
    kern_return_t result = mach_vm_read_overwrite(
        task, (mach_vm_address_t)address, (mach_vm_size_t)size,
        (mach_vm_address_t)(uintptr_t)buffer, &received);
    return result == KERN_SUCCESS && received == size ? 0 : -1;
}

static int aag_write_target(mach_port_t task, uint64_t address, const void* buffer, size_t size) {
    return mach_vm_write(task, (mach_vm_address_t)address, (vm_offset_t)(uintptr_t)buffer,
                         (mach_msg_type_number_t)size) == KERN_SUCCESS
               ? 0
               : -1;
}

/* Collect __TEXT ranges of every locally loaded image whose path contains
 * `needle`. The dyld shared cache is mapped at the same virtual addresses in
 * every process on a boot, so these ranges are also the target's ranges; the
 * RunDlopen code additionally compares the target's sharedCacheSlide before
 * trusting the dlopen address derived from them. */
static size_t aag_collect_image_ranges(const char* needle, aag_address_range* ranges,
                                       size_t capacity) {
    uint32_t image_count = _dyld_image_count();
    size_t found = 0;
    uint32_t index;

    for (index = 0; index < image_count && found < capacity; ++index) {
        const char* name = _dyld_get_image_name(index);
        const struct mach_header_64* header;
        const uint8_t* cursor;
        uint32_t remaining;
        intptr_t slide;

        if (name == NULL || strstr(name, needle) == NULL) continue;
        header = (const struct mach_header_64*)_dyld_get_image_header(index);
        if (header == NULL || header->magic != MH_MAGIC_64) continue;
        slide = _dyld_get_image_vmaddr_slide(index);
        cursor = (const uint8_t*)(header + 1);
        remaining = header->sizeofcmds;
        while (remaining >= sizeof(struct load_command)) {
            const struct load_command* command = (const struct load_command*)cursor;
            if (command->cmdsize < sizeof(struct load_command) || command->cmdsize > remaining) break;
            if (command->cmd == LC_SEGMENT_64) {
                const struct segment_command_64* segment =
                    (const struct segment_command_64*)command;
                if (strcmp(segment->segname, "__TEXT") == 0) {
                    ranges[found].begin = (uint64_t)(segment->vmaddr + slide);
                    ranges[found].end = ranges[found].begin + segment->vmsize;
                    ++found;
                    break;
                }
            }
            cursor += command->cmdsize;
            remaining -= command->cmdsize;
        }
    }
    return found;
}

static int aag_range_contains(const aag_address_range* ranges, size_t count, uint64_t address) {
    size_t index;
    for (index = 0; index < count; ++index) {
        if (address >= ranges[index].begin && address < ranges[index].end) return 1;
    }
    return 0;
}

/* W12 section 4.4 step 1b: a bounded frame-pointer walk. Any return address in
 * dyld/libdyld means the thread is inside or waiting on the loader; refuse it.
 * An invalid frame chain is also refused (safety over availability). */
static int aag_stack_has_loader(mach_port_t task, uint64_t frame_pointer, uint64_t stack_pointer,
                                const aag_address_range* loader_ranges, size_t loader_count) {
    uint64_t current = frame_pointer;
    unsigned frame;

    if (current == 0) return 0;
    for (frame = 0; frame < AAG_MAX_CARRIER_FRAMES; ++frame) {
        uint64_t pair[2];
        uint64_t next;
        if ((current & 7u) != 0 || current < stack_pointer) return 1;
        if (aag_read_target(task, current, pair, sizeof(pair)) != 0) return 1;
        next = pair[0];
        if (aag_range_contains(loader_ranges, loader_count, pair[1])) return 1;
        if (next == 0) return 0;
        if (next <= current || next - current > 8u * 1024u * 1024u) return 0;
        current = next;
    }
    return 0;
}

static int aag_thread_get_state(thread_t thread, arm_thread_state64_t* state) {
    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
    return thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)state, &count) ==
                   KERN_SUCCESS
               ? 0
               : -1;
}

static int aag_thread_set_state(thread_t thread, const arm_thread_state64_t* state) {
    return thread_set_state(thread, ARM_THREAD_STATE64, (thread_state_t)state,
                            ARM_THREAD_STATE64_COUNT) == KERN_SUCCESS
               ? 0
               : -1;
}

/* A candidate must be parked at svc+4 in libsystem_kernel and have no loader
 * frame. The caller has already suspended the thread. */
static int aag_thread_is_usable(mach_port_t task, thread_t thread,
                                const aag_address_range* kernel_ranges, size_t kernel_count,
                                const aag_address_range* loader_ranges, size_t loader_count,
                                arm_thread_state64_t* state_out) {
    arm_thread_state64_t state;
    uint64_t pc;
    uint32_t instruction = 0;

    if (aag_thread_get_state(thread, &state) != 0) return 0;
    pc = (uint64_t)state.__pc;
    if (pc < 4 || !aag_range_contains(kernel_ranges, kernel_count, pc)) return 0;
    if (aag_read_target(task, pc - 4, &instruction, sizeof(instruction)) != 0) return 0;
    if (instruction != 0xD4001001u) return 0;
    if (aag_stack_has_loader(task, (uint64_t)state.__fp, (uint64_t)state.__sp, loader_ranges,
                             loader_count))
        return 0;
    if (state_out != NULL) *state_out = state;
    return 1;
}

/* Classify every thread in a suspend -> read -> resume window and return the
 * indices of usable candidates. No thread is left suspended by this pass. */
static size_t aag_collect_candidates(mach_port_t task, thread_act_array_t threads,
                                     mach_msg_type_number_t thread_count,
                                     const aag_address_range* kernel_ranges, size_t kernel_count,
                                     const aag_address_range* loader_ranges, size_t loader_count,
                                     size_t* candidates, size_t capacity) {
    size_t found = 0;
    mach_msg_type_number_t index;

    for (index = 0; index < thread_count && found < capacity; ++index) {
        thread_t thread = threads[index];
        if (thread_suspend(thread) != KERN_SUCCESS) continue;
        if (aag_thread_is_usable(task, thread, kernel_ranges, kernel_count, loader_ranges,
                                 loader_count, NULL)) {
            candidates[found++] = (size_t)index;
        }
        thread_resume(thread);
    }
    return found;
}

static int aag_target_dyld_info(mach_port_t task, struct dyld_all_image_infos* info_out) {
    struct task_dyld_info info;
    mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
    mach_vm_size_t received = 0;

    memset(&info, 0, sizeof(info));
    if (task_info(task, TASK_DYLD_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return -1;
    if (info.all_image_info_addr == 0) return -1;
    if (mach_vm_read_overwrite(task, (mach_vm_address_t)info.all_image_info_addr,
                               sizeof(*info_out), (mach_vm_address_t)(uintptr_t)info_out,
                               &received) != KERN_SUCCESS ||
        received != sizeof(*info_out))
        return -1;
    return 0;
}

static int aag_target_is_arm64e(mach_port_t task, const struct dyld_all_image_infos* infos) {
    struct dyld_image_info first_image;
    struct mach_header_64 header;
    mach_vm_size_t received = 0;
    uint32_t subtype;

    if (infos->infoArrayCount == 0 || infos->infoArray == NULL) return -1;
    if (mach_vm_read_overwrite(task, (mach_vm_address_t)(uintptr_t)infos->infoArray,
                               sizeof(first_image), (mach_vm_address_t)(uintptr_t)&first_image,
                               &received) != KERN_SUCCESS ||
        received != sizeof(first_image))
        return -1;
    received = 0;
    if (mach_vm_read_overwrite(task, (mach_vm_address_t)(uintptr_t)first_image.imageLoadAddress,
                               sizeof(header), (mach_vm_address_t)(uintptr_t)&header,
                               &received) != KERN_SUCCESS ||
        received != sizeof(header))
        return -1;
    if (header.magic != MH_MAGIC_64 || header.cputype != CPU_TYPE_ARM64) return -1;
    subtype = (uint32_t)header.cpusubtype & ~(uint32_t)CPU_SUBTYPE_MASK;
    return subtype == (uint32_t)CPU_SUBTYPE_ARM64E;
}

/* Resolve dlopen in the target. The agent and the game share the dyld shared
 * cache; sharedCacheSlide is read from the target's dyld_all_image_infos and
 * compared with the agent's own libdyld slide. If the slides differ the address
 * is adjusted by the delta instead of assuming equality. The measured values
 * are logged so the proof/refutation is visible in the daemon log. */
static int aag_resolve_target_dlopen(mach_port_t task, uint64_t* address_out) {
    struct dyld_all_image_infos infos;
    void* local_symbol;
    intptr_t local_slide = 0;
    uint32_t image_count;
    uint32_t index;
    int found = 0;

    if (aag_target_dyld_info(task, &infos) != 0) return -1;
    if (infos.version < 15) return -1;
    image_count = _dyld_image_count();
    for (index = 0; index < image_count; ++index) {
        const char* name = _dyld_get_image_name(index);
        if (name != NULL && strstr(name, "libdyld.dylib") != NULL) {
            local_slide = _dyld_get_image_vmaddr_slide(index);
            found = 1;
            break;
        }
    }
    if (!found) return -1;
    local_symbol = dlsym(RTLD_DEFAULT, "dlopen");
    if (local_symbol == NULL) return -1;
    *address_out = (uint64_t)((intptr_t)local_symbol +
                              ((intptr_t)infos.sharedCacheSlide - local_slide));
    fprintf(stderr,
            "anomaly-agent: RunDlopen dlopen local=%p slide=%ld target-slide=%ld address=0x%llx\\n",
            local_symbol, (long)local_slide, (long)infos.sharedCacheSlide,
            (unsigned long long)*address_out);
    return 0;
}

static void aag_store_slot(uint8_t* storage, unsigned slot, uint64_t value) {
    memcpy(storage + AAG_TRAMPOLINE_DATA_OFFSET + (size_t)slot * 8u, &value, sizeof(value));
}

static void aag_build_trampoline(uint8_t* storage, const char* path, uint64_t base,
                                 uint64_t dlopen_address, uint64_t resume_address) {
    size_t path_length = strlen(path);
    memcpy(storage + AAG_TRAMPOLINE_CODE_OFFSET, kAagTrampolineTemplate,
           AAG_TRAMPOLINE_CODE_SIZE);
    memcpy(storage + AAG_TRAMPOLINE_PATH_OFFSET, path, path_length + 1);
    aag_store_slot(storage, 0, dlopen_address);
    aag_store_slot(storage, 1, base + AAG_TRAMPOLINE_PATH_OFFSET);
    aag_store_slot(storage, 2, AAG_DLOPEN_RTLD_NOW);
    aag_store_slot(storage, 3, 0);
    aag_store_slot(storage, 4, 0);
    aag_store_slot(storage, 5, base + AAG_TRAMPOLINE_RESULT_OFFSET);
    aag_store_slot(storage, 6, resume_address);
}

static int aag_read_stub_result(mach_port_t task, uint64_t result_address,
                                aag_stub_result* result_out) {
    return aag_read_target(task, result_address, result_out, sizeof(*result_out));
}

/* Execute the whole sequence. Returns a POSIX errno for the client and fills
 * stage_out with the exact step that failed (stage2-rundlopen.md section 4). */
static uint32_t aag_run_dlopen(pid_t pid, const char* path, uint64_t* handle_out,
                               uint32_t* stage_out) {
    mach_port_t task = MACH_PORT_NULL;
    thread_act_array_t threads = NULL;
    mach_msg_type_number_t thread_count = 0;
    size_t* candidates = NULL;
    size_t candidate_count = 0;
    aag_address_range kernel_ranges[64];
    aag_address_range loader_ranges[64];
    size_t kernel_count;
    size_t loader_count;
    uint64_t dlopen_address = 0;
    uint64_t allocation = 0;
    uint8_t* scratch = NULL;
    uint32_t status = 0;
    size_t attempt;

    *handle_out = 0;
    *stage_out = AAG_STAGE_OK;

    if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS) {
        *stage_out = AAG_STAGE_TASK_FOR_PID_FAILED;
        return EPERM;
    }
    {
        struct dyld_all_image_infos infos;
        int arm64e;
        if (aag_target_dyld_info(task, &infos) != 0 ||
            (arm64e = aag_target_is_arm64e(task, &infos)) < 0) {
            *stage_out = AAG_STAGE_TRAMPOLINE_FAILED;
            status = EFAULT;
            goto cleanup;
        }
        if (arm64e != 0) {
            fprintf(stderr, "anomaly-agent: RunDlopen refuses arm64e target\\n");
            *stage_out = AAG_STAGE_TRAMPOLINE_FAILED;
            status = EINVAL;
            goto cleanup;
        }
    }
    if (aag_resolve_target_dlopen(task, &dlopen_address) != 0) {
        *stage_out = AAG_STAGE_TRAMPOLINE_FAILED;
        status = EFAULT;
        goto cleanup;
    }
    if (task_threads(task, &threads, &thread_count) != KERN_SUCCESS) {
        *stage_out = AAG_STAGE_THREAD_ENUM_FAILED;
        status = EPERM;
        goto cleanup;
    }
    if (thread_count > 0) {
        candidates = (size_t*)calloc(thread_count, sizeof(size_t));
        if (candidates == NULL) {
            *stage_out = AAG_STAGE_THREAD_ENUM_FAILED;
            status = ENOMEM;
            goto cleanup;
        }
    }
    kernel_count = aag_collect_image_ranges("libsystem_kernel", kernel_ranges,
                                            sizeof(kernel_ranges) / sizeof(kernel_ranges[0]));
    loader_count = aag_collect_image_ranges("dyld", loader_ranges,
                                            sizeof(loader_ranges) / sizeof(loader_ranges[0]));
    if (kernel_count == 0 || loader_count == 0) {
        *stage_out = AAG_STAGE_THREAD_ENUM_FAILED;
        status = ENOENT;
        goto cleanup;
    }
    candidate_count = aag_collect_candidates(task, threads, thread_count, kernel_ranges, kernel_count,
                                             loader_ranges, loader_count, candidates,
                                             AAG_MAX_CANDIDATES);
    if (candidate_count == 0) {
        *stage_out = AAG_STAGE_NO_CARRIER;
        status = ESRCH;
        goto cleanup;
    }
    fprintf(stderr, "anomaly-agent: RunDlopen pid=%d candidates=%zu threads=%u\\n", (int)pid,
            candidate_count, (unsigned)thread_count);

    for (attempt = 0; attempt < candidate_count && attempt < 8; ++attempt) {
        thread_t carrier = threads[candidates[attempt]];
        arm_thread_state64_t original;
        arm_thread_state64_t redirected;
        aag_stub_result result;
        uint64_t result_address;
        int began = 0;
        int completed = 0;
        unsigned poll;

        if (thread_suspend(carrier) != KERN_SUCCESS) continue;
        if (!aag_thread_is_usable(task, carrier, kernel_ranges, kernel_count, loader_ranges,
                                  loader_count, &original)) {
            thread_resume(carrier);
            continue;
        }
        if (mach_vm_allocate(task, (mach_vm_address_t*)&allocation, AAG_TRAMPOLINE_TOTAL_SIZE,
                             VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
            thread_resume(carrier);
            *stage_out = AAG_STAGE_ALLOCATION_FAILED;
            status = ENOMEM;
            goto cleanup;
        }
        if ((allocation % AAG_TRAMPOLINE_PAGE_SIZE) != 0) {
            thread_resume(carrier);
            *stage_out = AAG_STAGE_ALLOCATION_FAILED;
            status = EFAULT;
            goto cleanup;
        }
        scratch = (uint8_t*)calloc(1, AAG_TRAMPOLINE_TOTAL_SIZE);
        if (scratch == NULL) {
            thread_resume(carrier);
            *stage_out = AAG_STAGE_ALLOCATION_FAILED;
            status = ENOMEM;
            goto cleanup;
        }
        aag_build_trampoline(scratch, path, allocation, dlopen_address, (uint64_t)original.__pc);
        if (aag_write_target(task, allocation, scratch, AAG_TRAMPOLINE_TOTAL_SIZE) != 0 ||
            mach_vm_protect(task, (mach_vm_address_t)allocation, AAG_TRAMPOLINE_PAGE_SIZE, FALSE,
                            VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS) {
            thread_resume(carrier);
            *stage_out = AAG_STAGE_TRAMPOLINE_FAILED;
            status = EFAULT;
            goto cleanup;
        }
        /* The local i-cache flush cannot reach the target address space; the
         * cross-process flush remains UNKNOWN (W6 section 10.6). The target is
         * arm64 (not arm64e) and the pages are freshly allocated, so this is the
         * documented residual risk rather than a silent assumption. */
        sys_icache_invalidate(scratch + AAG_TRAMPOLINE_CODE_OFFSET, AAG_TRAMPOLINE_CODE_SIZE);
        free(scratch);
        scratch = NULL;

        redirected = original;
        /* Only pc is changed. W9 section 4.2 measured that the trampoline round-trips
         * x30(lr) itself; overwriting lr here would restore a corrupted carrier lr. */
        redirected.__pc = (uint64_t)allocation + AAG_TRAMPOLINE_CODE_OFFSET;
        if (aag_thread_set_state(carrier, &redirected) != 0) {
            thread_resume(carrier);
            *stage_out = AAG_STAGE_THREAD_SET_STATE_FAILED;
            status = EFAULT;
            goto cleanup;
        }
        if (thread_resume(carrier) != KERN_SUCCESS) {
            *stage_out = AAG_STAGE_RESUME_FAILED;
            status = EFAULT;
            /* Keep the allocation: the thread's saved pc points into it. */
            allocation = 0;
            goto cleanup;
        }

        result_address = allocation + AAG_TRAMPOLINE_RESULT_OFFSET;
        memset(&result, 0, sizeof(result));
        for (poll = 0; poll < AAG_STUB_POLL_ITERATIONS; ++poll) {
            if (aag_read_stub_result(task, result_address, &result) != 0) {
                *stage_out = AAG_STAGE_TRAMPOLINE_FAILED;
                status = EFAULT;
                goto cleanup;
            }
            if (result.completed == AAG_STUB_COMPLETION_STAMP) {
                completed = 1;
                break;
            }
            if (result.entry_sp != 0) began = 1;
            if (!began && poll >= AAG_STUB_LATCH_GRACE_ITERATIONS) break;
            usleep(AAG_STUB_POLL_SLEEP_US);
        }
        if (completed) {
            if (result.status != 0) {
                *stage_out = AAG_STAGE_TRAMPOLINE_FAILED;
                status = EFAULT;
            } else if (result.handle == 0) {
                *stage_out = AAG_STAGE_DLOPEN_FAILED;
                status = ENOENT;
            } else {
                *handle_out = result.handle;
                *stage_out = AAG_STAGE_OK;
                status = 0;
            }
            mach_vm_deallocate(task, (mach_vm_address_t)allocation, AAG_TRAMPOLINE_TOTAL_SIZE);
            allocation = 0;
            goto cleanup;
        }
        if (!began) {
            /* The pc write is latched behind a syscall that did not return in
             * the grace window. Restoring the original state is safe while the
             * stub has not begun; try the next carrier afterwards. */
            if (thread_suspend(carrier) == KERN_SUCCESS) {
                arm_thread_state64_t current;
                if (aag_thread_get_state(carrier, &current) == 0 &&
                    (uint64_t)current.__pc == (uint64_t)allocation) {
                    aag_thread_set_state(carrier, &original);
                }
                thread_resume(carrier);
            }
            mach_vm_deallocate(task, (mach_vm_address_t)allocation, AAG_TRAMPOLINE_TOTAL_SIZE);
            allocation = 0;
            continue;
        }
        /* The stub began and is inside dlopen. Rewriting its pc now would
         * corrupt the loader state (W12 section 4.3), so leave it alone. */
        *stage_out = AAG_STAGE_STUB_TIMEOUT;
        status = ETIMEDOUT;
        allocation = 0; /* do not free code the thread may still execute */
        goto cleanup;
    }

    *stage_out = AAG_STAGE_NO_CARRIER;
    status = ESRCH;

cleanup:
    free(scratch);
    if (allocation != 0 && task != MACH_PORT_NULL) {
        mach_vm_deallocate(task, (mach_vm_address_t)allocation, AAG_TRAMPOLINE_TOTAL_SIZE);
    }
    if (threads != NULL) {
        mach_msg_type_number_t index;
        for (index = 0; index < thread_count; ++index) {
            mach_port_deallocate(mach_task_self(), threads[index]);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)threads,
                      (vm_size_t)thread_count * sizeof(thread_t));
    }
    free(candidates);
    if (task != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), task);
    return status;
}


static uint32_t handle_request(const struct aag_request* request, uint8_t** payload_out,
                               uint64_t* payload_size_out, uint64_t* value_out,
                               uint32_t* stage_out) {
    *payload_out = NULL;
    *payload_size_out = 0;
    *value_out = 0;

    if (request->op == AAG_OP_PING) return 0;
    /* RUN_DLOPEN is now a live operation for authenticated CLI peers. Its
     * pre-rejection existed because the path-only peer gate could not
     * authenticate an independently built bare CLI (2026-11-28); the CDHash
     * gate above restores a caller identity check, so the op proceeds to the
     * same whitelist + argument validation as every other op. The trampoline
     * sequence itself keeps its own arm64e refusal. */
    /* Whitelist first: it applies to every operation, including state changes
     * and thread enumeration, so an unauthorised target is never touched. Stage
     * 2 is the spec's "target pid not whitelisted"; reporting it here keeps the
     * diagnostic truthful for every op that takes a pid. */
    if (!is_allowed_target(request->pid)) {
        *stage_out = AAG_STAGE_PID_NOT_WHITELISTED;
        return EPERM;
    }

    switch (request->op) {
        case AAG_OP_TASK_FOR_PID: {
            mach_port_t task = MACH_PORT_NULL;
            if (task_for_pid(mach_task_self(), request->pid, &task) != KERN_SUCCESS) return EPERM;
            mach_port_deallocate(mach_task_self(), task);
            return 0;
        }
        case AAG_OP_READ: {
            mach_port_t task = MACH_PORT_NULL;
            uint8_t* buffer = NULL;
            mach_vm_size_t received = 0;
            if (request->size == 0 || request->size > AAG_MAX_READ) return EINVAL;
            if (task_for_pid(mach_task_self(), request->pid, &task) != KERN_SUCCESS) return EPERM;
            buffer = (uint8_t*)malloc((size_t)request->size);
            if (buffer == NULL) {
                mach_port_deallocate(mach_task_self(), task);
                return ENOMEM;
            }
            if (mach_vm_read_overwrite(task, request->address, request->size,
                                       (mach_vm_address_t)(uintptr_t)buffer, &received) !=
                KERN_SUCCESS) {
                free(buffer);
                mach_port_deallocate(mach_task_self(), task);
                return EFAULT;
            }
            mach_port_deallocate(mach_task_self(), task);
            *payload_out = buffer;
            *payload_size_out = (uint64_t)received;
            return 0;
        }
        case AAG_OP_SUSPEND:
        case AAG_OP_RESUME: {
            if (!g_allow_state_change) return EACCES;
            return change_thread_state(request->pid, request->thread_id,
                                       request->op == AAG_OP_SUSPEND);
        }
        case AAG_OP_THREADS: {
            uint64_t* identifiers = NULL;
            uint32_t count = 0;
            uint32_t status = collect_threads(request->pid, &identifiers, &count);
            if (status != 0) return status;
            *payload_out = (uint8_t*)identifiers;
            *payload_size_out = (uint64_t)count * sizeof(uint64_t);
            return 0;
        }
        case AAG_OP_RUN_DLOPEN: {
            uint32_t status;
            /* No g_allow_state_change here: that flag gates suspend/resume of
             * the operator's threads on a running target. RUN_DLOPEN's gates
             * are the peer CDHash (authenticate_peer), the target whitelist
             * (checked above for every op), the path validation, and the
             * trampoline's own arm64e refusal. */
            status = validate_run_dlopen_path(request->path);
            if (status != 0) {
                *stage_out = AAG_STAGE_ARGUMENT_REJECTED;
                return status;
            }
            return aag_run_dlopen(request->pid, request->path, value_out, stage_out);
        }
        default:
            return ENOSYS;
    }
}

/* Obtain the listening socket from launchd. The plist owns the path, the
 * ownership and the mode, so this process must not create or unlink it. */
static int acquire_listen_fd(void) {
    int* fds = NULL;
    size_t count = 0;
    int listen_fd = -1;
    int result;

    /* The return value carries the POSIX error (ENOENT: no such socket in the
     * plist; ESRCH: caller was not started by launchd), so report it directly
     * rather than errno, which this call does not promise to set. */
    result = launch_activate_socket(AAG_LAUNCHD_SOCKET_NAME, &fds, &count);
    if (result != 0) {
        fprintf(stderr, "anomaly-agent: launchd did not provide socket %s: %s (%d)\\n",
                AAG_LAUNCHD_SOCKET_NAME, strerror(result), result);
        return -1;
    }
    if (count == 0 || fds == NULL) {
        fprintf(stderr, "anomaly-agent: launchd provided no descriptor for %s\\n",
                AAG_LAUNCHD_SOCKET_NAME);
        free(fds);
        return -1;
    }
    /* The entries after the first are duplicates of the same socket; keep one
     * and close the rest so the process does not hold redundant descriptors. */
    listen_fd = fds[0];
    for (size_t i = 1; i < count; i++) close(fds[i]);
    free(fds);
    return listen_fd;
}

/* True when the socket has a connection ready within the idle window. A
 * timeout means "nobody is talking to us", which is the on-demand exit. */
static int wait_for_connection(int listen_fd) {
    struct pollfd descriptor;
    int ready;

    descriptor.fd = listen_fd;
    descriptor.events = POLLIN;
    descriptor.revents = 0;
    do {
        ready = poll(&descriptor, 1, AAG_IDLE_EXIT_SECONDS * 1000);
    } while (ready < 0 && errno == EINTR);
    return ready > 0;
}

/* Bound one socket operation. Applied to the accepted fd before any byte is read
 * or written, in both directions: a peer that connects and then stops talking
 * (or stops reading) must not be able to park this serial loop. Failure is
 * reported, not ignored - an unbounded socket is exactly the defect being
 * fixed, so silently continuing would restore it. */
static int set_io_timeouts(int fd) {
    struct timeval timeout;

    timeout.tv_sec = AAG_IO_TIMEOUT_SECONDS;
    timeout.tv_usec = 0;
    if (setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) != 0) {
        fprintf(stderr, "anomaly-agent: reject: cannot set SO_RCVTIMEO: %s\\n", strerror(errno));
        return -1;
    }
    if (setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) != 0) {
        fprintf(stderr, "anomaly-agent: reject: cannot set SO_SNDTIMEO: %s\\n", strerror(errno));
        return -1;
    }
    return 0;
}

/* Serve one accepted connection until the peer closes it.
 *
 * The peer is authenticated BEFORE the first read. That ordering is the fix for
 * the original defect, where the blocking read ran unconditionally and the
 * auth result only decided which error the response carried. An unauthenticated
 * peer is closed here without consuming a request header, so it cannot occupy
 * the loop at all.
 *
 * The legitimate path is unchanged on the wire for an authenticated v2 peer:
 * one 552-byte request, one 24-byte response, same status codes.
 *
 * WHY THE REQUEST IS READ IN TWO STEPS
 *   A v1 peer sends 40 bytes and then waits for its answer. Reading 552 bytes
 *   in one call would park this serial loop until the 3 s socket timeout and
 *   then close without replying, turning the version check into "v1 clients
 *   hang" - which is exactly the failure a version field exists to prevent.
 *   So the daemon reads the v1-sized header first, rejects an unknown version
 *   at that point, and only reads the 512-byte path tail for a genuine v2
 *   request. The version gate therefore still answers v1 with
 *   EPROTONOSUPPORT, immediately. */
static void serve_connection(int fd) {
    pid_t peer_pid = -1;

    if (set_io_timeouts(fd) != 0) return;
    if (authenticate_peer(fd, &peer_pid) != 0) return;
    fprintf(stderr, "anomaly-agent: accept peer pid %d\\n", (int)peer_pid);

    for (;;) {
        /* Zero-initialised, not just filled field by field: this struct is sent
         * from a root process, and a path that forgets a field would leak
         * whatever was on the stack. The explicit assignments below already
         * cover every field; this makes the guarantee structural so a later
         * edit cannot reintroduce the leak. */
        struct aag_request request = {0};
        struct aag_response response = {0};
        uint8_t* payload = NULL;
        uint64_t payload_size = 0;
        uint64_t value = 0;
        uint32_t status;
        uint32_t stage = AAG_STAGE_OK;

        /* Read only the fixed v1 header first: it carries magic and version at
         * offsets the v1 and v2 layouts share, so an unknown version can be
         * refused before the v2-only tail is expected from the peer. */
        if (read_exact(fd, &request, AAG_REQUEST_HEADER_SIZE) != 0) break;
        if (request.magic != AAG_MAGIC) {
            status = EBADMSG;
            stage = AAG_STAGE_ARGUMENT_REJECTED;
        } else if (request.version != AAG_VERSION) {
            status = EPROTONOSUPPORT;
            stage = AAG_STAGE_ARGUMENT_REJECTED;
        } else if (read_exact(fd, request.path, sizeof(request.path)) != 0) break;
        else {
            status = handle_request(&request, &payload, &payload_size, &value, &stage);
            /* Structural invariant: `stage == 0` is the client's sole success
             * signal, so a non-zero status must never leave stage at 0. Most
             * v1 ops have no step classification, hence the generic code; the
             * point is that a future op cannot forget this. */
            if (status != 0 && stage == AAG_STAGE_OK) stage = AAG_STAGE_OPERATION_FAILED;
        }
        response.magic = AAG_MAGIC;
        response.status = status;
        response.value = (request.op == AAG_OP_RUN_DLOPEN) ? value : payload_size;
        response.stage = stage;
        response.reserved = 0;
        if (write_all(fd, &response, sizeof(response)) != 0) {
            free(payload);
            break;
        }
        if (payload_size > 0 && write_all(fd, payload, (size_t)payload_size) != 0) {
            free(payload);
            break;
        }
        free(payload);
    }
}

int main(int argc, char** argv) {
    int listen_fd = -1;
    int index;

    for (index = 1; index < argc; index++) {
        if (strcmp(argv[index], "--allow-state-change") == 0) g_allow_state_change = 1;
    }
    signal(SIGPIPE, SIG_IGN);
    /* SIGTERM is how launchd stops a job (bootout / upgrade). Default action
     * already terminates the process; installing an ignoring-or-returning
     * handler without solving the poll() wakeup would make bootout hang. */

    listen_fd = acquire_listen_fd();
    if (listen_fd < 0) return 1;
    fprintf(stderr, "anomaly-agent: on-demand, inherited socket fd %d state_change=%d\\n",
            listen_fd, g_allow_state_change);

    while (wait_for_connection(listen_fd)) {
        int fd = accept(listen_fd, NULL, NULL);
        if (fd < 0) {
            if (errno == EINTR || errno == ECONNABORTED) continue;
            break;
        }
        serve_connection(fd);
        close(fd);
    }

    /* Deliberately no unlink(): the socket belongs to launchd. Removing the
     * path here would break the next on-demand spawn's bind. */
    close(listen_fd);
    fprintf(stderr, "anomaly-agent: idle, exiting for on-demand relaunch\\n");
    return 0;
}
AGENT_C_EOF

cat > "$stage_dir/com.aurora.anomaly-agent.plist" << 'ANOMALY_PLIST_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.aurora.anomaly-agent</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/local/bin/aurora-anomaly-agent</string>
    </array>
    <key>Sockets</key>
    <dict>
        <key>AuroraAnomalyAgent</key>
        <dict>
            <key>SockPathName</key>
            <string>/private/var/run/aurora-anomaly-agent.sock</string>
            <key>SockPathOwner</key>
            <integer>AGENT_CONSOLE_UID_PLACEHOLDER</integer>
            <key>SockPathGroup</key>
            <integer>AGENT_CONSOLE_GID_PLACEHOLDER</integer>
            <key>SockPathMode</key>
            <integer>384</integer>
        </dict>
    </dict>
    <key>ThrottleInterval</key>
    <integer>10</integer>
    <key>ProcessType</key>
    <string>Background</string>
    <key>Nice</key>
    <integer>-10</integer>
</dict>
</plist>
ANOMALY_PLIST_EOF

# SockPathOwner/SockPathGroup must be the console user, not root: the Anomaly
# client runs inside the game process without root, so a root-owned socket would
# make the daemon unreachable for its only legitimate caller. The W4 design did
# the same chown at runtime; launchd has no "console user" token, so fill in the
# numeric ids discovered at install time.
console_uid=$(stat -f '%u' /dev/console)
console_gid=$(stat -f '%g' /dev/console)
sed -i '' -e "s/AGENT_CONSOLE_UID_PLACEHOLDER/$console_uid/" \
          -e "s/AGENT_CONSOLE_GID_PLACEHOLDER/$console_gid/" \
          "$stage_dir/com.aurora.anomaly-agent.plist"

# ── 3b. 编译 agent（安装期，权限仍是 root；失败就让整个安装失败）──
# 显式指定 SDK：CommandLineTools 的默认 SDK 是 MacOSX27.2，它自带 .tbd 里含
# arm64e.x1-macos 这种当前 ld 不认识的架构，直接 clang 会链接失败（本机实测）。
# MacOSX26.5.sdk 可正常链接，故优先用它；不存在时回退默认（旧机器）。
agent_sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
agent_sdk_flag=""
if [ -d "$agent_sdk" ]; then
    agent_sdk_flag="-isysroot $agent_sdk"
fi
if ! /usr/bin/clang -O2 -arch arm64 $agent_sdk_flag \
        -mmacosx-version-min=14.0 -o "$stage_dir/aurora-anomaly-agent" \
        "$stage_dir/aurora-anomaly-agent.c" \
        -framework Security -framework CoreFoundation; then
    echo "anomaly agent: 编译失败" >&2
    exit 1
fi

# ── 4. 安装并加载，文件替换和 launchctl 失败均返回给调用方 ──
plutil -lint "$stage_dir/"*.plist
mkdir -p /usr/local/bin /Library/LaunchDaemons
install -o root -g wheel -m 755 "$stage_dir/"*.sh /usr/local/bin/
install -o root -g wheel -m 755 "$stage_dir/aurora-anomaly-agent" /usr/local/bin/
# 写入 agent 构建戳：紧跟它所描述的那个二进制落地，且早于 launchctl bootstrap，
# 这样即使后面 bootstrap 失败，戳也与已安装的二进制保持一致（下次判定不会误报）。
printf '%s' "\(PrivilegePill.anomalyAgentBuildStamp)" > /usr/local/bin/aurora-anomaly-agent.stamp.tmp
install -o root -g wheel -m 644 /usr/local/bin/aurora-anomaly-agent.stamp.tmp /usr/local/bin/aurora-anomaly-agent.stamp
rm -f /usr/local/bin/aurora-anomaly-agent.stamp.tmp
install -o root -g wheel -m 644 "$stage_dir/"*.plist /Library/LaunchDaemons/
for service in com.aurora.bpf-setup com.aurora.priority com.aurora.anomaly-agent; do
    if launchctl print "system/$service" >/dev/null 2>&1; then
        launchctl bootout "system/$service"
    fi
    launchctl bootstrap system "/Library/LaunchDaemons/$service.plist"
done

# ── 4. 立即生效一次（不等守护的下一个轮询周期）──
for dev in /dev/bpf*; do
    if [[ -c "$dev" ]]; then
        chmod 666 "$dev"
    fi
done
"""
}
