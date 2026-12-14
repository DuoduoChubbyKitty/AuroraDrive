// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NXPreviewPrivilege.swift — 预览程序的权限（提权）注入
//
//  预览程序是独立进程，没有主 target 的 PrivilegePill / BPFSetupManager /
//  PrioritySetupManager，却在同一个 NextUI 里渲染小药丸。这里用与主 target
//  相同的判定语义（bpf 可写 + launchd 守护在跑 + agent 已装）补一套预览侧探测，
//  并把「点击提权」接到系统原生授权框（do shell script ... with administrator
//  privileges）：密码只由用户在系统弹窗里输入，本进程从不接触密码、不落盘。

import Foundation
import AppKit
import AuroraNextUI

enum NXPreviewPrivilege {

    /// 安装脚本绝对路径（用户指定的唯一安装入口）。
    private static let installScriptPath =
        "/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/w23-cli-cdhash-auth/installScript.sh"

    /// 需要全部在跑的 launchd 守护（与 installScript.sh 安装的三个服务一致）。
    private static let daemonLabels = [
        "com.aurora.bpf-setup",
        "com.aurora.priority",
        "com.aurora.anomaly-agent",
    ]

    /// 特权代理二进制路径（任务指定的探针之一）。
    private static let agentBinaryPath = "/usr/local/bin/aurora-anomaly-agent"

    // MARK: - 状态缓存（主线程专用）

    /// 2 秒缓存：权限状态是「人手安装才变」的量，但 Hub 的 refresh 是 4Hz，
    /// 每次探测都要起 launchctl 子进程；缓存后探测频率降到 ~0.5 次/秒，
    /// 与主 target PrivilegePill 的 2 秒记忆化同一节奏。
    /// 【线程约定】只允许主线程读写（NXHubLiveData.refresh 在主线程调用）。
    private static var cache: (at: Date, value: (ready: Bool, detail: String))?

    static func invalidateCache() {
        cache = nil
    }

    // MARK: - 探测

    /// 完整状态探测（语义对齐主 target 的 `PrivilegePill.isFullyAuthorized`）：
    /// ① /dev/bpf 至少一个可读写（抓包前提）
    /// ② 三个 launchd 守护都在跑（防冻结前提）
    /// ③ 特权代理二进制存在且 launchd 已注册
    @MainActor static func status() async -> (ready: Bool, detail: String) {
        if let c = cache, Date().timeIntervalSince(c.at) < 2.0 {
            return c.value
        }
        let value = await Task.detached(priority: .utility) { computeStatus() }.value
        guard !Task.isCancelled else { return value }
        cache = (Date(), value)
        return value
    }

    /// 无缓存的实时判定，只在缓存过期时调用一次。
    private static func computeStatus() -> (ready: Bool, detail: String) {
        let bpfOk = firstWritableBPFDevice() != nil
        var daemonStates: [String: Bool] = [:]
        for label in daemonLabels { daemonStates[label] = daemonRunning(label) }
        let agentInstalled = FileManager.default.fileExists(atPath: agentBinaryPath)
        let agentRegistered = daemonStates[daemonLabels[2]] ?? false

        let ready = bpfOk
            && (daemonStates[daemonLabels[0]] ?? false)
            && (daemonStates[daemonLabels[1]] ?? false)
            && agentInstalled && agentRegistered

        let detail: String
        if ready {
            detail = "权限就绪"
        } else if !bpfOk {
            detail = "抓包设备不可用"
        } else if !(daemonStates[daemonLabels[0]] ?? false) {
            detail = "BPF 守护未运行"
        } else if !(daemonStates[daemonLabels[1]] ?? false) {
            detail = "性能守护未运行"
        } else if !agentInstalled {
            detail = "Anomaly 代理未安装"
        } else if !agentRegistered {
            detail = "Anomaly 代理未注册"
        } else {
            detail = "权限未完全就绪"
        }
        return (ready, detail)
    }

    /// 与 BPFSetupManager.firstWritableBPFDevice() 相同的判定：逐设备 access(O_RDWR)。
    private static func firstWritableBPFDevice() -> String? {
        for i in 0..<64 {
            let path = "/dev/bpf\(i)"
            guard FileManager.default.fileExists(atPath: path) else {
                if i > 8 { break }
                continue
            }
            if path.withCString({ access($0, Int32(O_RDWR)) }) == 0 {
                return path
            }
        }
        return nil
    }

    /// 与 PrioritySetupManager.isRunning() 相同的判定：launchctl print 系统域服务，
    /// 且输出里出现 `state = running`。
    private static func daemonRunning(_ label: String) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = ["print", "system/\(label)"]
        let output = Pipe()
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { return false }
            return String(decoding: data, as: UTF8.self)
                .split(separator: "\n")
                .contains { $0.trimmingCharacters(in: .whitespaces) == "state = running" }
        } catch {
            return false
        }
    }

    // MARK: - 注入

    /// 在 `applicationDidFinishLaunching`（主线程）调用一次，把两个闭包写进
    /// `NXPanelHooks`。注入后 Hub 顶部的小药丸得到真实三态：
    /// 就绪 →「权限就绪」；未就绪 →「点击提权」可点。
    /// 【隔离】`NXPanelHooks` 是 @MainActor 类。AppKit 的 NSApplicationDelegate
    ///   回调本就在主线程/主 actor，调用方无需额外包裹；此处标注 @MainActor
    ///   只是把该前提写进类型，与主 target `NXLocateHookInstaller` 同款结构。
    @MainActor
    static func install() {
        NXPanelHooks.shared.requestPrivilegeInstall = {
            NXPreviewPrivilege.requestInstall()
        }
        NXPanelHooks.shared.privilegeStatus = {
            await NXPreviewPrivilege.status()
        }
    }

    // MARK: - 安装

    /// 点击小药丸：后台线程用系统原生授权框运行安装脚本。
    /// 密码由用户在系统弹窗输入，本进程不读取、不存储密码。
    static func requestInstall() {
        DispatchQueue.global(qos: .userInitiated).async {
            let failure = runInstall()
            DispatchQueue.main.async {
                invalidateCache()   // 装完立刻让药丸反映新状态，不等 2 秒缓存
                if let err = failure { presentError(err) }
            }
        }
    }

    /// 执行安装，返回失败原因（nil = 成功或被用户取消）。
    private static func runInstall() -> String? {
        guard FileManager.default.fileExists(atPath: installScriptPath) else {
            return "找不到安装脚本：\(installScriptPath)"
        }
        // bash 单引号转义（路径里的 ' → '\''），防路径注入。
        let escaped = installScriptPath.replacingOccurrences(of: "'", with: "'\\''")
        let appleScript = "do shell script \"/bin/bash '\(escaped)'\" with administrator privileges"
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", appleScript]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            if task.terminationStatus == 0 {
                return nil
            }
            let output = String(decoding: data, as: UTF8.self)
            // 用户点「取消」时 osascript 输出 "User canceled."——不算失败，静默即可。
            if output.localizedCaseInsensitiveContains("cancel") {
                return nil
            }
            let tail = output.count > 300 ? String(output.suffix(300)) : output
            let reason = tail.isEmpty ? "" : "：\(tail)"
            return "安装未完成（退出码 \(task.terminationStatus)）\(reason)"
        } catch {
            return "启动系统授权失败：\(error)"
        }
    }

    private static func presentError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "权限安装未完成"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
