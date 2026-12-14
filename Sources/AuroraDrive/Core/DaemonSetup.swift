// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// 系统服务安装状态。安装入口统一由 PrivilegePill 提供。
///
/// ⚠️ 2026-12-06：此前本类只核对 BPF / priority 两个 plist，**漏掉了
/// com.aurora.anomaly-agent**。而 `PrivilegePill.installScript` 是一次性装三个
/// 守护（BPF + priority + Anomaly 特权代理），检测少一个的直接后果是：
/// 老用户机器上 agent 从未装上，UI 却因为前两个就位而显示「已安装」，
/// 于是安装脚本再也不会被触发 —— 用户要么永远没有 agent，要么被迫再输一次
/// 密码重装（违反「一次授权全部搞定」的产品约束）。
/// 因此：**安装状态必须覆盖安装脚本会装的每一个组件**，缺一即未完成。
struct DaemonSetupManager {

    /// Anomaly 特权代理二进制（installScript 第 3 段编译并 install 的产物）。
    static let anomalyAgentBinaryPath = "/usr/local/bin/aurora-anomaly-agent"

    /// Anomaly 特权代理的 LaunchDaemon 描述文件。
    static let anomalyAgentPlistPath = "/Library/LaunchDaemons/com.aurora.anomaly-agent.plist"

    /// Anomaly 特权代理的构建戳文件（安装时写入，内容 = 编译进本程序的
    /// `PrivilegePill.anomalyAgentBuildStamp`）。
    static let anomalyAgentStampPath = "/usr/local/bin/aurora-anomaly-agent.stamp"

    /// launchd 服务标签（system 域）。
    static let anomalyAgentServiceLabel = "com.aurora.anomaly-agent"

    /// 旧 UI 兼容：引擎架构已不再有 daemon 模式。
    static func isRunningAsDaemon() -> Bool { false }

    /// 三个守护是否都装好（与 installScript 的安装集合严格一一对应）。
    static func isDaemonInstalled() -> Bool {
        BPFSetupManager.isLaunchDaemonInstalled()
            && PrioritySetupManager.isLaunchDaemonInstalled()
            && isAnomalyAgentInstalled()
    }

    /// Anomaly 特权代理是否已安装：二进制、plist、构建戳三者必须同时就位。
    ///
    /// 只查 plist 不够（plist 在但二进制被删 → launchd 反复重启失败）；
    /// 只查二进制也不够（二进制在但没注册 → 客户端永远连不上 socket）。
    ///
    /// ⚠️ 2026-12-10 补构建戳：仅凭「二进制存在」判定，会让**内嵌 agent 源码改动
    ///   后老机器永远不重装** —— 文件一直都在，判定恒为已安装，安装入口再也不触发。
    ///   现在要求戳内容等于本程序编译进去的 `PrivilegePill.anomalyAgentBuildStamp`：
    ///   源码一改、常量一升，戳就对不上，老机器立刻判为未安装并强制重装。
    ///   失败关闭：文件缺失 / 读不出 / 内容不符，一律返回 false。
    static func isAnomalyAgentInstalled() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: anomalyAgentBinaryPath),
              fm.fileExists(atPath: anomalyAgentPlistPath) else {
            return false
        }
        guard let stampData = fm.contents(atPath: anomalyAgentStampPath),
              let installedStamp = String(data: stampData, encoding: .utf8) else {
            return false
        }
        let trimmedStamp = installedStamp.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedStamp == PrivilegePill.anomalyAgentBuildStamp
    }

    /// Anomaly 特权代理是否已在 launchd 注册。
    ///
    /// ⚠️ 不能复用 `PrioritySetupManager.isRunning()` 那种「state = running」
    /// 判定：本守护是 **socket 按需唤醒**（plist 的 Sockets 段由 launchd 持有
    /// socket，客户端 connect 时才拉起进程，空闲 30 秒自行退出）。空闲态下
    /// launchd 报的是 waiting 而不是 running，用 running 判定会永远显示未就绪。
    /// 这里只要求「服务已注册」（launchctl print 退出码 0）。
    static func isAnomalyAgentRegistered() -> Bool {
        LaunchdStatus.read(anomalyAgentServiceLabel) != nil
    }

    static func needsInstall() -> Bool {
        !isDaemonInstalled() || !PrivilegePill.shared.isFullyAuthorized
    }
}
