// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later

// ============================================================================
//  PrioritySetup.swift — AuroraDrive 性能提权器（root 级 renice 守护）
//
//  背景：游戏开 Game Mode 后同为 userInteractive QoS，同级竞争时系统偏心
//        前台游戏，AuroraDrive 的推理线程被挤到效率核 → 卡顿。用户态 QoS
//        已拉满（userInteractive 是天花板），要再高只能走 root nice -20。
//
//  机制（与 BPFSetup 相同的密码模式）：用户输入一次管理员密码 →
//    1) 安装 /usr/local/bin/aurora-priority.sh（root 常驻循环）
//       每 5 秒把 AuroraDriveUI（含 --engine 引擎子进程）renice 到 -20
//       —— 比游戏（nice 0）高一头，内核调度永远优先喂我们
//    2) 安装 /Library/LaunchDaemons/com.aurora.priority.plist
//       （RunAtLoad + KeepAlive：开机自启、崩溃自动拉起、新进程 5 秒内自动跟随）
//
//  安全性：只 renice 自己名字的进程，不碰其他任何进程。
// ============================================================================

import Foundation

/// 后台只读探测：由调用队列回收子进程，不再为每条查询调度 Process 退出通知。
enum LaunchdStatus {
    static func read(_ label: String) -> Data? {
        let output = Pipe()
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attr) }
        guard posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else { return nil }

        var args = ["/bin/launchctl", "print", "system/\(label)"].map { $0.withCString { strdup($0) } }
        defer { args.forEach { free($0) } }
        guard !args.contains(nil) else { return nil }
        args.append(nil)
        var pid: pid_t = 0
        guard posix_spawn(&pid, "/bin/launchctl", &actions, &attr, &args, environ) == 0 else { return nil }
        output.fileHandleForWriting.closeFile()
        // 先排空管道，再等待这个子进程；绝不回收引擎等其它子进程。
        let data = try? output.fileHandleForReading.readToEnd()
        var status: Int32 = 0
        var child: pid_t
        repeat { child = waitpid(pid, &status, 0) } while child == -1 && errno == EINTR
        guard child == pid, status == 0 else { return nil }
        return data ?? Data()
    }
}

enum PrioritySetupManager {

    static let scriptPath = "/usr/local/bin/aurora-priority.sh"
    static let plistPath = "/Library/LaunchDaemons/com.aurora.priority.plist"
    static let serviceLabel = "com.aurora.priority"

    /// 是否已安装（plist 存在）
    static func isLaunchDaemonInstalled() -> Bool {
        FileManager.default.fileExists(atPath: plistPath)
    }

    /// 从系统域核对 launchd 的服务状态。
    static func isRunning() -> Bool {
        guard let data = LaunchdStatus.read(serviceLabel) else { return false }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").contains {
            $0.trimmingCharacters(in: .whitespaces) == "state = running"
        }
    }

    /// 语义化别名（供 PrivilegePill 判定「权限是否真的可用」）。
    /// 与 isRunning 同义：plist 装过 ≠ 守护在跑，必须实测进程存在。
    static func isDaemonRunning() -> Bool { isRunning() }

    /// 当前 AuroraDriveUI 进程的实际 nice 值（诊断用；-20 = 提权生效）
    static func currentNice(pid: pid_t) -> Int32? {
        var kinfo = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let result = withUnsafeMutablePointer(to: &kinfo) {
            $0.withMemoryRebound(to: Int8.self, capacity: size) {
                sysctl(&mib, 4, $0, &size, nil, 0)
            }
        }
        guard result == 0 else { return nil }
        return Int32(kinfo.kp_proc.p_nice)
    }
}
