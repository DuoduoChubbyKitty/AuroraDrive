// SPDX-FileCopyrightText: 2026 AuroraDrive
// SPDX-License-Identifier: GPL-3.0-or-later

// 网络定位故障兜底状态机真值表自检（--failover-selftest）。纯逻辑、无 IO。

func runNetworkFailoverSelfTest() -> Int32 {
    var pass = 0
    var fail = 0
    func check(_ name: String, _ got: NetworkFailoverMonitor.Action,
               _ want: NetworkFailoverMonitor.Action) {
        if got == want { pass += 1; print("  ✅ \(name) → \(got)") }
        else { fail += 1; print("  ❌ \(name) → \(got)，期望 \(want)") }
    }
    func feed(_ m: inout NetworkFailoverMonitor, n: Int,
              driving: Bool = true, moving: Bool = true, running: Bool = true,
              healthy: Bool = false, traffic: Bool = false, live: Bool = false)
        -> NetworkFailoverMonitor.Action {
        // 聚合而非取末值：recover/engage 在循环中途触发后，后续 tick 天然返回
        // .none（状态已翻转），取"最后一个动作"会把真切换掩盖掉（实测教训：
        // n:2 的第 1 tick 触发 .recover、第 2 tick .none，末值法报假失败）。
        var fired: NetworkFailoverMonitor.Action = .none
        for _ in 0..<n {
            let a = m.step(.init(isDriving: driving, framesAdvanced: moving,
                                 gameRunning: running,
                                 networkHealthy: healthy,
                                 captureHasTraffic: traffic, poseLive: live))
            if a != .none { fired = a }
        }
        return fired
    }

    print("═══ 网络定位故障兜底自检（--failover-selftest）═══")

    // ── 不能误切的三条边界 ──
    var m1 = NetworkFailoverMonitor(ticksToEngage: 3, ticksToRecover: 2)
    check("网络 stale 不误切", feed(&m1, n: 10, healthy: true), .none)
    var m2 = NetworkFailoverMonitor(ticksToEngage: 3, ticksToRecover: 2)
    check("画面静止（游戏没开）不误切", feed(&m2, n: 10, moving: false), .none)
    // ⚠️ 2026-12-06 核心回归：游戏没开时**采集照样出帧**，所以 moving(帧号在涨) 与
    //    running(进程在跑) 必须分开判。这条用例钉死「采集出帧 ≠ 游戏在跑」。
    var m2b = NetworkFailoverMonitor(ticksToEngage: 3, ticksToRecover: 2)
    check("游戏进程不在（采集仍出帧）不误切",
          feed(&m2b, n: 10, moving: true, running: false), .none)
    var m3 = NetworkFailoverMonitor(ticksToEngage: 3, ticksToRecover: 2)
    check("非驾驶态（等待期）不误切", feed(&m3, n: 10, driving: false), .none)
    var m4 = NetworkFailoverMonitor(ticksToEngage: 3, ticksToRecover: 2)
    check("单帧抖动不切（不足阈值）", feed(&m4, n: 2), .none)
    // 抖动后清零：2 帧故障 + 1 帧健康 + 2 帧故障 → 不应累积到 3
    var m5 = NetworkFailoverMonitor(ticksToEngage: 3, ticksToRecover: 2)
    _ = feed(&m5, n: 2)
    _ = m5.step(.init(isDriving: true, framesAdvanced: true, gameRunning: true,
                      networkHealthy: true, captureHasTraffic: false, poseLive: false))
    check("故障计数遇健康清零", feed(&m5, n: 2), .none)

    // 游戏中途关掉：前 2 tick 游戏在跑（故障累计 2），第 3 tick 游戏没了必须清零，
    // 否则"关游戏"这一刻会被前面积累的故障推过阈值。
    var m5b = NetworkFailoverMonitor(ticksToEngage: 3, ticksToRecover: 2)
    _ = feed(&m5b, n: 2, running: true)
    check("游戏关掉 → 故障计数清零",
          feed(&m5b, n: 5, running: false), .none)
    check("游戏关掉后恢复在跑仍需重新累计",
          feed(&m5b, n: 2, running: true), .none)

    // ── 真炸了才切 ──
    var m6 = NetworkFailoverMonitor(ticksToEngage: 3, ticksToRecover: 2)
    check("持续 3 tick 故障 → 接管", feed(&m6, n: 3), .engage)
    check("接管只发一次", feed(&m6, n: 5), .none)
    check("兜底激活标志", m6.isFallbackActive ? .engage : .none, .engage)

    // ── 恢复要稳定才切回 ──
    var m7 = NetworkFailoverMonitor(ticksToEngage: 3, ticksToRecover: 2)
    _ = feed(&m7, n: 3)   // 先接管
    // 恢复态 = 网络健康（healthy=true）+ 抓包有流量 + pose live。
    check("恢复 1 tick 不切回",
          feed(&m7, n: 1, healthy: true, traffic: true, live: true), .none)
    // 中间断一下（恢复中断）→ okStreak 清零
    _ = m7.step(.init(isDriving: true, framesAdvanced: true, gameRunning: true,
                      networkHealthy: true, captureHasTraffic: false, poseLive: false))
    check("恢复中断 → 不切回",
          feed(&m7, n: 1, healthy: true, traffic: true, live: true), .none)
    check("连续 2 tick 恢复 → 切回",
          feed(&m7, n: 2, healthy: true, traffic: true, live: true), .recover)
    check("切回后标志清除", m7.isFallbackActive ? .engage : .none, .none)
    check("切回后重复恢复无动作",
          feed(&m7, n: 5, healthy: true, traffic: true, live: true), .none)

    // ── 有流量但 pose 非 live（协议变了）不算恢复 ──
    var m8 = NetworkFailoverMonitor(ticksToEngage: 3, ticksToRecover: 2)
    _ = feed(&m8, n: 3)
    check("有流量但 pose 陈旧 → 不切回",
          feed(&m8, n: 10, healthy: true, traffic: true, live: false), .none)

    // 接管期间 mode 是 visual 或停留在 no_data，只有抓包器知道网络已经恢复。
    check("视觉接管时，网络恢复未满阈值不切回",
          feed(&m8, n: 1, traffic: true, live: true), .none)
    check("视觉接管时，连续有效网络样本可切回",
          feed(&m8, n: 1, traffic: true, live: true), .recover)
    var offline = NetworkFailoverMonitor(ticksToEngage: 1, ticksToRecover: 2)
    _ = feed(&offline, n: 1)
    check("进程退出后残留的样本不能触发恢复",
          feed(&offline, n: 2, running: false, traffic: true, live: true), .none)
    _ = feed(&offline, n: 1, traffic: true, live: true)
    offline.reset()
    check("换会话不继承恢复计数", feed(&offline, n: 1, healthy: true, traffic: true, live: true), .none)
    check("换会话后仍可重新接管", feed(&offline, n: 1), .engage)
    m4.reset()
    check("换会话不继承故障计数", feed(&m4, n: 1), .none)

    // ── 游戏没开：网络再不健康也不接管（2026-12-06 核心回归）──
    // 原缺陷现场：游戏没启动 → 采集仍在出帧（framesAdvanced 真）
    //   + 端口无包（!networkHealthy 真）+ 驾驶态 → 150 tick 后误降级到视觉。
    // 第 ④ 条件 gameRunning 就是挡住它的那道闸。
    var m8b = NetworkFailoverMonitor(ticksToEngage: 3, ticksToRecover: 2)
    check("游戏没开 → 网络不健康也不接管", feed(&m8b, n: 100, running: false), .none)
    check("游戏没开期间的 tick 不累计故障",
          feed(&m8b, n: 3, running: true), .engage)

    // ══════════════════════════════════════════════════════════════════════
    // ── 视觉首帧 hint 判据（VisualHintSource，2026-11-25）──
    // ══════════════════════════════════════════════════════════════════════
    // 背景：网络→视觉兜底切换时，用网络最后一次坐标当局部搜索起点，
    // 省掉一次 ~330ms 全图搜索。下面钉死"什么时候不能用它"——
    // 用错方向（拿脏值/越界值当 hint）会让局部窗口落在空白区、白白跟丢。
    func checkHint(_ name: String, _ got: (x: Double, y: Double)?, wantUsable: Bool) {
        let usable = got != nil
        if usable == wantUsable {
            pass += 1
            print("  ✅ \(name) → \(usable ? "可用 \(got.map { "\(Int($0.x)),\(Int($0.y))" } ?? "")" : "不可用")")
        } else {
            fail += 1
            print("  ❌ \(name) → \(usable ? "可用" : "不可用")，期望 \(wantUsable ? "可用" : "不可用")")
        }
    }
    let mapW = 13056, mapH = 13056
    checkHint("正常坐标（已锁定）→ 可用",
              VisualHintSource.resolve(score: 1, mode: "network",
                                       x: 4944, y: 6900, mapWidth: mapW, mapHeight: mapH),
              wantUsable: true)
    checkHint("stale 态也算可用（包间隙，15s 一个包）",
              VisualHintSource.resolve(score: 0.5, mode: "stale",
                                       x: 4944, y: 6900, mapWidth: mapW, mapHeight: mapH),
              wantUsable: true)
    checkHint("从未锁定过（score 0 且非 stale）→ 不可用",
              VisualHintSource.resolve(score: 0, mode: "not_ready",
                                       x: 0, y: 0, mapWidth: mapW, mapHeight: mapH),
              wantUsable: false)
    checkHint("坐标越出底图 → 不可用",
              VisualHintSource.resolve(score: 1, mode: "network",
                                       x: 20000, y: 6900, mapWidth: mapW, mapHeight: mapH),
              wantUsable: false)
    checkHint("NaN 坐标 → 不可用",
              VisualHintSource.resolve(score: 1, mode: "network",
                                       x: .nan, y: 6900, mapWidth: mapW, mapHeight: mapH),
              wantUsable: false)
    checkHint("负坐标 → 不可用",
              VisualHintSource.resolve(score: 1, mode: "network",
                                       x: -5, y: 6900, mapWidth: mapW, mapHeight: mapH),
              wantUsable: false)
    checkHint("定位器未就绪（尺寸 nil）→ 仍可用（只校验有限正数）",
              VisualHintSource.resolve(score: 1, mode: "network",
                                       x: 99999, y: 6900, mapWidth: nil, mapHeight: nil),
              wantUsable: true)

    // ── 生产阈值边界（默认 150≈10s / 75≈5s，@15Hz）──
    // 这两条钉的是"用户可感知的时间"：149 帧不该切、150 帧必须切；
    // 74 帧不该切回、75 帧必须切回。改常量时若没同步，自检立刻失败。
    var m9 = NetworkFailoverMonitor()   // 用生产默认值，不传参
    check("生产阈值：149 tick 不接管（≈9.9s）", feed(&m9, n: 149), .none)
    check("生产阈值：第 150 tick 接管（≈10s）", feed(&m9, n: 1), .engage)
    var m10 = NetworkFailoverMonitor()
    _ = feed(&m10, n: 150)              // 先接管
    check("生产阈值：恢复 74 tick 不切回（≈4.9s）",
          feed(&m10, n: 74, healthy: true, traffic: true, live: true), .none)
    check("生产阈值：第 75 tick 切回（≈5s）",
          feed(&m10, n: 1, healthy: true, traffic: true, live: true), .recover)

    // ── hint 消费端 revision 校验（VisualHintUse）──
    func checkTake(_ name: String, _ got: (x: Double, y: Double)?, wantUsable: Bool) {
        if (got != nil) == wantUsable { pass += 1; print("  ✅ \(name)") }
        else { fail += 1; print("  ❌ \(name)，期望 \(wantUsable)") }
    }
    checkTake("revision 匹配 → 取到 hint",
              VisualHintUse.take(hint: (revision: 7, x: 4944, y: 6900), currentRevision: 7),
              wantUsable: true)
    checkTake("revision 不匹配（标定换过 ROI）→ 弃用",
              VisualHintUse.take(hint: (revision: 7, x: 4944, y: 6900), currentRevision: 8),
              wantUsable: false)
    checkTake("没有 hint → nil（走全图）", VisualHintUse.take(hint: nil, currentRevision: 1),
              wantUsable: false)
    checkTake("hint 含 NaN → 弃用",
              VisualHintUse.take(hint: (revision: 1, x: .nan, y: 6900), currentRevision: 1),
              wantUsable: false)

    // ══════════════════════════════════════════════════════════════════════
    // ── 游戏进程判据（GameProcessProbe，2026-12-06）──
    // ══════════════════════════════════════════════════════════════════════
    // 只验「路径字符串 → 是不是游戏本体」这层纯逻辑，**不枚举系统进程**
    //（自检约定：纯逻辑无 IO，不联网不碰游戏）。真实枚举在
    // `GameProcessProbe.gamePID()`，只在主链路按 2 秒缓存调用。
    func checkGame(_ name: String, path: String, want: Bool) {
        let got = GameProcessProbe.isGameExecutable(path: path)
        if got == want { pass += 1; print("  ✅ \(name) → \(got)") }
        else { fail += 1; print("  ❌ \(name) → \(got)，期望 \(want)") }
    }
    checkGame("游戏本体（异环.app）→ 判定在跑",
              path: "/Volumes/游戏/Applications/异环.app/Contents/MacOS/异环", want: true)
    checkGame("游戏本体（去沙盒副本）→ 判定在跑",
              path: "/Volumes/游戏/Applications/异环_nosandbox.app/Contents/MacOS/异环", want: true)
    // ⚠️ 最容易被写错的一条：辅助进程 crashpad_handler 的路径同样含「异环」，
    //    用 contains("异环") 判会把它认成游戏 → 门禁形同虚设（历史踩坑）。
    checkGame("辅助进程 crashpad_handler → 不算游戏",
              path: "/Volumes/游戏/Applications/异环_nosandbox.app/Contents/MacOS/crashpad_handler",
              want: false)
    checkGame("AuroraDrive 自身 → 不算游戏",
              path: "/Applications/AuroraDriveUI.app/Contents/MacOS/AuroraDriveUI", want: false)
    checkGame("启动器（执行文件叶子是「异环启动器」）→ 不算游戏",
              path: "/Applications/异环.app/Contents/MacOS/异环启动器", want: false)
    checkGame("空路径 → 不算游戏", path: "", want: false)
    // 列表级判据：任意一个命中即算游戏在跑。
    let noGamePaths = ["/usr/bin/zzz",
                       "/Volumes/x/异环.app/Contents/MacOS/crashpad_handler"]
    let gamePaths = ["/usr/bin/zzz",
                     "/Volumes/x/异环_nosandbox.app/Contents/MacOS/异环"]
    if !GameProcessProbe.hasGameProcess(paths: noGamePaths),
       !GameProcessProbe.hasGameProcess(paths: []),
       GameProcessProbe.hasGameProcess(paths: gamePaths) {
        pass += 1
        print("  ✅ 路径列表判据（无游戏 / 空列表 / 有游戏）")
    } else {
        fail += 1
        print("  ❌ 路径列表判据（无游戏 / 空列表 / 有游戏）")
    }

    print("═══ 结果：\(pass) 通过 / \(fail) 失败 ═══")
    return Int32(fail)
}
