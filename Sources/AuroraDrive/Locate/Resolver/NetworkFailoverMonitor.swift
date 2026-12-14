// SPDX-FileCopyrightText: 2026 AuroraDrive
// SPDX-License-Identifier: GPL-3.0-or-later

// ============================================================================
//  NetworkFailoverMonitor.swift — 网络定位故障 → 视觉定位兜底的状态机
// ----------------------------------------------------------------------------
//  用户需求（2026-11-20）：正常自动驾驶时网络定位是主力；哪天被玩炸了
//  （协议变了 / 抓包挂了）→ 视觉定位自动接管；网络恢复 → 切回。
//  **只有真炸了才切**。
//
//  「真炸了」的判据（四条全满足才算）：
//    ① isDriving —— 正在自动驾驶（不是训练等待期/待机）
//    ② framesAdvanced —— 画面在动
//    ③ !networkHealthy —— 网络定位不健康（mode 既非 "network" 也非 "stale"）
//    ④ gameRunning —— 游戏进程真的在跑
//
//  ⚠️ 2026-12-06 修复：③ 之外还必须有 ④。原设计只有 ①②③，其中 ②
//    `framesAdvanced` 取自 `frameSequenceCounter`，量的是**屏幕采集在出帧**，
//    不是**游戏在出帧**。游戏没启动时采集照样出帧 → ② 恒真 → ①③ 也成立
//    → 10 秒后必然误切视觉，用户看到的就是「没开游戏也自动降级」。
//    ⚠️ 别再指望 ② 兼任「游戏在跑」：两条判据量的对象根本不同。
//  连续满足 ticksToEngage 个 tick（15Hz 下 150≈10s）才切 —— 单帧抖动不切。
//
//  ⚠️ "stale" 算健康：游戏 15s 才发一个坐标包，包间隙本来就是 stale
//    （历史实测），把 stale 当炸会天天误切。
//
//  「恢复」的判据（兜底期间）：抓包器有流量 且 pose 回到 live，
//  连续 ticksToRecover 个 tick（75≈5s）稳定才切回 —— 防止刚好一个包
//  就切回、结果又断的抖动循环。
//
//  纯值类型状态机：tick 主线程独占调用，无需加锁。真值表见
//  NetworkFailoverMonitorSelfTest.swift。
// ============================================================================

import Foundation
// proc_listpids / proc_pidpath / PROC_ALL_PIDS / MAXPATHLEN 来自 Darwin（libproc）。
import Darwin

/// 网络定位故障兜底监视器：纯状态机，每 tick 喂一次 step()。
struct NetworkFailoverMonitor {

    enum Action: Equatable {
        case none       /// 本 tick 无切换
        case engage     /// 网络定位真炸了 → 视觉接管（调方调 setVisualPipeline(true)）
        case recover    /// 网络定位已恢复 → 切回网络（setVisualPipeline(false)）
    }

    /// 每 tick 的输入快照（由调用方从 DriveState 现场采）。
    struct TickInput {
        /// 正在自动驾驶（不含训练等待期/待机）。
        let isDriving: Bool
        /// 画面在动（帧序号变了 —— 只说明**采集**在出帧，不说明游戏在跑）。
        let framesAdvanced: Bool
        /// 游戏进程在跑（进程级判据，见 `GameProcessProbe`）。
        /// 与 `framesAdvanced` 不可互相替代：游戏没开时采集仍出帧，前者为真后者为假。
        let gameRunning: Bool
        /// 网络定位健康（networkLocateMode 为 "network" 或 "stale"）。
        let networkHealthy: Bool
        /// 抓包器 30031 有流量（恢复检测用）。
        let captureHasTraffic: Bool
        /// 网络坐标包回到 live 档（恢复检测用）。
        let poseLive: Bool
    }

    private(set) var failStreak = 0
    private(set) var okStreak = 0
    private(set) var isFallbackActive = false

    /// 触发接管的连续故障 tick 数（默认 150 ≈ 15Hz 下 10s）。
    private let ticksToEngage: Int
    /// 触发切回的连续恢复 tick 数（默认 75 ≈ 15Hz 下 5s）。
    private let ticksToRecover: Int

    init(ticksToEngage: Int = 150, ticksToRecover: Int = 75) {
        self.ticksToEngage = max(1, ticksToEngage)
        self.ticksToRecover = max(1, ticksToRecover)
    }

    mutating func step(_ input: TickInput) -> Action {
        if input.isDriving && input.framesAdvanced && input.gameRunning && !input.networkHealthy {
            // 故障累积：任一条件不成立（没在开/画面停了/游戏没开/网络活着）都清零。
            failStreak += 1
            okStreak = 0
            if !isFallbackActive && failStreak >= ticksToEngage {
                isFallbackActive = true
                failStreak = 0
                return .engage
            }
            return .none
        }
        failStreak = 0
        // 兜底期间的恢复检测（未兜底时 okStreak 保持 0，无副作用）。
        if isFallbackActive {
            if input.captureHasTraffic && input.poseLive {
                okStreak += 1
                if okStreak >= ticksToRecover {
                    isFallbackActive = false
                    okStreak = 0
                    return .recover
                }
            } else {
                okStreak = 0
            }
        }
        return .none
    }
}

// ============================================================================
// MARK: - 视觉首帧 hint 的可用性判据（纯函数，供 --failover-selftest 直接验）
// ============================================================================

/// 判断「网络定位的最后一次坐标」能否拿来当视觉首帧的搜索起点。
///
/// 【为什么单独抽出来】主链路里这段是 `DriveState.seedVisualHintFromNetwork` 的
///   guard 组合，混着 `visualLocHint`（@MainActor 状态）和 `visualLocator`（可能
///   还在异步初始化）—— 无法离线复现。而"什么时候不能用这个坐标"恰恰是最容易
///   写错、也最该被真值表钉死的部分（地图换了 / 解析脏值 / 从没锁定过）。
///   故判据本身做成无状态纯函数，主链路只负责取值。
enum VisualHintSource {

    /// - Parameters:
    ///   - score: 网络定位置信度（`networkLocateScore`）。
    ///   - mode: 网络定位模式串（`networkLocateMode`）。
    ///   - x/y: 网络定位最后坐标（13056 全图像素）。
    ///   - mapWidth/mapHeight: 底图尺寸；nil 表示定位器还没建好（此时不校验范围）。
    /// - Returns: 可用的 hint 坐标；nil 表示本帧不种（调用方走原全图搜索）。
    static func resolve(score: Double,
                        mode: String,
                        x: Double,
                        y: Double,
                        mapWidth: Int?,
                        mapHeight: Int?) -> (x: Double, y: Double)? {
        // 从没锁定过网络坐标 → 没有起点可用。
        guard score > 0 || mode == "stale" else { return nil }
        // 脏值防护：NaN/Inf/非正一律不用（地图换过、解析错时会出这类值）。
        guard x.isFinite, y.isFinite, x > 0, y > 0 else { return nil }
        // 范围校验：越出底图的坐标拿去当 hint 只会让局部窗口落在空白区。
        // 定位器未就绪（尺寸未知）时跳过范围校验，但仍要求坐标是有限正数。
        if let w = mapWidth, let h = mapHeight {
            guard x <= Double(w), y <= Double(h) else { return nil }
        }
        return (x, y)
    }
}

/// 取视觉定位的 hint（含 revision 校验）—— 纯函数，供自检直接验证。
///
/// 【为什么要抽成纯函数】主链路 `locateVisualFrame` 里原本是一行闭包：
///   `visualLocHint.flatMap { $0.revision == revision ? ($0.x, $0.y) : nil }`
///   这行承载了「换 ROI 后旧几何坐标必须作废」这条不变量 —— 2026-11-25 加
///   网络种 hint 时，正是靠它把"标定收敛换 revision 后没补种"这种错误挡在外面。
///   但它藏在异步闭包里，离线测不到；抽出后可用假数据钉死。
enum VisualHintUse {

    /// - Parameters:
    ///   - hint: 已存的 hint（revision + 坐标），nil 表示没有。
    ///   - revision: 当前小地图 ROI 世代号。
    /// - Returns: 与当前 revision 匹配的坐标；不匹配或没有则 nil（走全图搜索）。
    static func take(hint: (revision: UInt64, x: Double, y: Double)?,
                     currentRevision: UInt64) -> (x: Double, y: Double)? {
        guard let hint else { return nil }
        // 世代号不等 = 这份坐标是按旧 ROI 几何算出来的，位置会偏，必须弃用。
        guard hint.revision == currentRevision else { return nil }
        guard hint.x.isFinite, hint.y.isFinite else { return nil }
        return (hint.x, hint.y)
    }
}

// ============================================================================
// MARK: - 游戏进程判据（纯函数，供 --failover-selftest 直接验）
// ============================================================================

/// 「游戏进程在不在跑」的判据。
///
/// 【为什么要进程判据，而不是继续只看抓包流量】
///   原来「游戏未运行」只用 `CoordinateCapture.hasRecentTraffic` 判：没有 30031
///   包 = 没开游戏。但抓包器是**我们自己**启动的，只要 App 在跑就有流量计数器 —
///   「没流量」既可能是游戏没开，也可能是游戏开了但同步包还没来。反过来，
///   视觉兜底的 `framesAdvanced` 量的是采集出帧，游戏没开照样为真。
///   两个"间接证据"叠在一起，就出现了「游戏没开 → 10 秒后自动降级」。
///   进程在不在跑是**直接证据**，补上它才能真正区分这两件事。
///
/// 【为什么判据是纯函数、进程枚举放在外面】
///   ① 自检要能离线钉死「crashpad_handler 不算游戏」这类误判（曾经踩过）；
///   ② 枚举系统进程是 IO，放进纯函数就没法在自检里跑了。
///   故本类型只做**字符串 → 布尔**的判定，调用方负责把 pid 列表变成路径列表。
///
/// 【⚠️ 与 `GameProcessWatcher` 的关系】
/// 【⚠️ 与 `GameProcessWatcher` 的关系（2026-12-06 接入）】
///   检测器已由 `Core/GameProcessWatcher.swift` 落地，**白名单判据直接复用它的
///   `GameProcessWatcher.isGamePath(_:)`** —— 该后缀表与 Anomaly 仓库
///   `AllowedGamePath`、`PrivilegePill.swift` 的守护侧白名单必须三处一致，
///   在这里再抄一份必然漂移（原注释就写了"改一处要改三处"），故不再重抄。
///
/// 【为什么不用 `GameProcessWatcher.shared.snapshot()` 直接取值】
///   它的轮询由 `AutoAttachCoordinator` 启停：协调器 `stop()` 会连带
///   `GameProcessWatcher.shared.stop()`。若定位门直接依赖它，用户关掉自动注入
///   就会**连带**让定位门失去信号 → 抓包永不起，网络定位整体失效。
///   定位应当独立于注入开关，故这里只借它的**判据**，自己维护一个 2 秒缓存。
///   若后续 watcher 提供生命周期无关的快照接口，只改 `refreshNow()` 一行即可。
enum GameProcessProbe {

    /// 单个可执行文件路径是否属于游戏本体。
    ///
    /// 判据来源是 `GameProcessWatcher.isGamePath`（唯一白名单），此处只做委派。
    /// 必须精确到可执行文件叶子：辅助进程 `crashpad_handler` 的路径同样含「异环」，
    /// 用 `contains` 判会把它认成游戏在跑（历史踩坑）。
    static func isGameExecutable(path: String) -> Bool {
        guard !path.isEmpty else { return false }
        return GameProcessWatcher.isGamePath(path)
    }

    /// 一批可执行文件路径里是否有游戏本体（只要有任意一个是，就算游戏在跑）。
    static func hasGameProcess(paths: [String]) -> Bool {
        paths.contains { isGameExecutable(path: $0) }
    }

    /// 同步枚举一次系统进程，回答「游戏在不在跑」。
    ///
    /// 【为什么是 `nil` 而不是 `false`】枚举失败（`proc_listpids` 返回 ≤0）与
    ///   「确实没找到游戏」必须分开：前者是**不知道**，不能拿去做「游戏没开」的
    ///   结论，否则系统调用偶发失败就会让 UI 闪一下"游戏未运行"。
    ///   调用方把 `nil` 当"无法判断"处理（保持上一次结论）。
    ///
    /// 【开销】实测全量枚举 + 逐 pid 取路径约 1ms（约 500 个进程）。
    ///   本函数**不应**被 10Hz 定时器直接调用 —— 调用方必须缓存（见
    ///   `GameProcessSnapshot`），这正是原实现注释里担心的「把 UI 进程烧起来」。
    /// - Returns: true 在跑 / false 不在跑 / nil 无法判断。
    static func anyGameProcessRunning() -> Bool? {
        let capacity = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard capacity > 0 else { return nil }
        let capacityCount = Int(capacity) / MemoryLayout<pid_t>.size
        guard capacityCount > 0 else { return nil }
        // 进程会在两次调用之间增减，buffer 按第一次问到的容量开；
        // 第二次实际写入量可能更少（已处理），也可能被截断（放弃超出部分）。
        var pids = [pid_t](repeating: 0, count: capacityCount)
        let writtenBytes = pids.withUnsafeMutableBufferPointer { buffer in
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, buffer.baseAddress, capacity)
        }
        guard writtenBytes > 0 else { return nil }
        let count = min(Int(writtenBytes) / MemoryLayout<pid_t>.size, capacityCount)
        guard count > 0 else { return nil }

        // PROC_PIDPATHINFO_MAXSIZE 是 C 宏（4*MAXPATHLEN），Swift 里不导出，故用字面量。
        let pathBufferSize = 4 * Int(MAXPATHLEN)
        var pathBuffer = [CChar](repeating: 0, count: pathBufferSize)
        var found = false
        for index in 0..<count {
            let pid = pids[index]
            // pid 0 是内核占位，负值非法；`proc_pidpath` 对它们只会失败。
            guard pid > 0 else { continue }
            let length = proc_pidpath(pid, &pathBuffer, UInt32(pathBufferSize))
            guard length > 0 else { continue }
            // 大多数进程不属于游戏，先做低成本的字符串比较再判后缀。
            if isGameExecutable(path: String(cString: pathBuffer)) {
                found = true
                break
            }
        }
        return found
    }
}

/// 「游戏在跑」的缓存快照：后台按 `refreshInterval` 轮询，主线程只读缓存。
///
/// 【为什么要缓存】`runNetworkLocateStep` 与 `stepPositioningFailover` 都在 10Hz/
///   15Hz 的主线程 tick 上。每次同步枚举系统进程虽然只要约 1ms，但按 25Hz 叠
///   起来就是持续占用，而游戏在不在跑是**秒级变化**的量 —— 每 2 秒问一次完全够。
///
/// 【为什么用锁 + `@unchecked Sendable`】
///   写者在后台队列（`DispatchSourceTimer`），读者是主线程（DriveState 是
///   `@MainActor`）。判据本身只有一个 Bool，用 `NSLock` 保住读写原子性即可；
///   与项目里 `LocateGate` / `pendingMinimapLock` 的既有写法一致。
final class GameProcessSnapshot: @unchecked Sendable {

    /// 后台轮询周期。与队友 `GameProcessWatcher` 的设计周期保持一致。
    static let refreshInterval: TimeInterval = 2.0

    private let lock = NSLock()
    /// 最近一次**成功**的结论；nil 表示还没测出来过（或一直枚举失败）。
    private var lastKnownRunning: Bool?
    private var timer: DispatchSourceTimer?

    /// 读取缓存结论。`nil` 表示「无法判断」（从未测到 / 枚举持续失败）。
    var gameRunning: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return lastKnownRunning
    }

    /// 后台轮询是否已启动（供调用方做幂等启动判断）。
    var isWatching: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timer != nil
    }

    /// 主线程读到的「游戏在跑」：无法判断时按**不在跑**处理。
    ///
    /// 【为什么错误方向偏保守】门禁的用途是"别在游戏没开时启抓包/别误降级"。
    ///   不确定时若按"在跑"，就会回到本次要修的误降级；按"没在跑"最多是
    ///   抓包晚一轮（2 秒内下一次轮询就会纠正）。宁可晚 2 秒，不要误降级。
    var gameRunningOrOffline: Bool { gameRunning ?? false }

    /// 立即同步测一次并写入缓存（供启动时先有结论，避免开局 2 秒盲区）。
    ///
    /// 【取值顺序：先队友检测器，再本地兜底】
    ///   ① 快照命中 → 直接认为游戏在跑，**不再自己扫一遍**。
    ///   ② 快照为 nil 不一定是「没开游戏」：检测器首轮扫描未完成时同样为 nil，
    ///      若直接判「没开」会让抓包永不起（比原 bug 更严重）。故再做一次
    ///      一次性扫描，用「进程表能否枚举」区分「真的没开」与「测不出来」。
    ///   白名单判据始终来自 `GameProcessWatcher.isGamePath`，不存在两份后缀表。
    ///
    /// ⚠️ 这里**不调用** `GameProcessWatcher.shared.start()`：watcher 的启停归
    ///   `AutoAttachCoordinator` 管（App 退出时它会 `stop()`）。若在本函数里
    ///   无条件 start，退出路径上残留的一次 tick 就能把已停止的定时器重新拉起。
    @discardableResult
    func refreshNow() -> Bool? {
        let measured: Bool?
        if GameProcessWatcher.shared.snapshot() != nil {
            measured = true
        } else {
            measured = GameProcessProbe.anyGameProcessRunning()
        }
        lock.lock()
        // 枚举失败时保留上一次结论：不把「不知道」降级成「没开」。
        if let measured { lastKnownRunning = measured }
        let result = lastKnownRunning
        lock.unlock()
        return result
    }

    /// 启动后台轮询（幂等：已在跑则不动）。
    func start(queue: DispatchQueue = DispatchQueue(label: "com.aurora.game-process-watch",
                                                    qos: .utility)) {
        lock.lock()
        guard timer == nil else { lock.unlock(); return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(),
                        repeating: Self.refreshInterval,
                        leeway: .milliseconds(200))
        source.setEventHandler { [weak self] in
            self?.refreshNow()
        }
        timer = source
        lock.unlock()
        source.resume()
    }

    /// 停止轮询（进程退出时由系统回收；保留显式 API 与项目其它组件一致）。
    func stop() {
        lock.lock()
        let source = timer
        timer = nil
        lock.unlock()
        source?.cancel()
    }

    deinit {
        timer?.cancel()
    }
}
