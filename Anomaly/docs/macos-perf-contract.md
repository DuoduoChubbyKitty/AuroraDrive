# Anomaly macOS 性能验收
> **线程数验收线（2026-12-13 用户定稿）**：UI + 引擎合计 **≤10 条**。原 ≤5 条目标作废，原因是硬压会显著抬升主线程负载，存在被系统调度反制的风险。实测 6–9 条，902 采样点超 10 为 0。此项判定为**通过**。


## 2026-12-13 独立链路续测

按用户最新指示，依赖第三方宿主注入的验证退出本轮工作范围。下表保留其既有判定供追踪。独立 AuroraDrive、共享内存接口和自有进程仍在验收范围内。

共享发布线程间隔由 400 ms 改为 200 ms，在进入发布状态时建立绝对时间线。角色取样仍为 400 ms。当前回调消费待发布快照，空槽不会产生新快照，因此调度回调节拍与读端可见节拍分别判定。使用同一夹具编译改前和改后头文件，40 个间隔分别测得 2.500441 与 4.997306 Hz。改后间隔 min/p50/p95/max 为 195.254875/200.004646/204.082708/204.717292 ms，间隔推算漏槽 0，首末相位差 +4.312500 ms。该时间窗只覆盖调度，不覆盖生产数据变化、实际提交和读回。[采集命令](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec13-ui/cadence-retest.log) · [改前逐次](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec13-ui/cadence-before.csv) · [改后逐次](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec13-ui/cadence-after.csv) · [汇总](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec13-ui/cadence-summary.txt)

默认与显式 Core、EquipmentManager 构建均成功，插件重新链接。生命周期 10/10 通过。120 Hz 的五轮各 480 对，共超期 63/2400，双写 ≤5 ms 为 1898/2400，p50/p95/p99/max 为 4.162125/6.296584/8.202916/28.294041 ms。逐次输出分列调度迟到、墙钟和线程 CPU，观测到写入墙钟及迟到叠加，尚未定位系统调度差异的具体来源。[完整构建和哈希](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec13-ui/build.log) · [生命周期及容量命令](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec13-ui/checks.log) · [逐次超期](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec13-ui/capacity-summary.txt)

## 2026-12-13 验收口径更新

用户授权将 §3.1 空闲 CPU、§3.2 活动 CPU 与 §3.4 线程数改为「记录，不考核」。这是验收口径调整，书面豁免仍为 0。§3.3 两进程合计门槛仍为 ≤10 次/s，上一轮三窗合计实测 7.9764 次/s。

现有生产入口依赖改写第三方游戏的 Mach-O 加载命令、重新签名和进程内虚表替换。本轮未执行该入口，也未取得宿主前后配对样本。依赖宿主的 NaN 仍缺实际帧、调用链或设备归属数据。补测需要宿主维护方提供受支持的插件加载入口或可观测的生产等效宿主，以及适用于现有权限的采集接口。生产 GPU、ANE、宿主帧、运行时行为等条目沿用表中的未通过判定和已有证据。

线程记录沿用三窗末端的 UI 8 条、引擎 4 条。UI sample 捕获主队列、NSEventThread 和工作线程活动，引擎 sample 捕获主线程和三个工作线程。队列标签用于描述工作来源。活动 CPU 仍为 NaN，缺实际生产活动窗口。

## 2026-12-12 历史复验结论

**整体验收未通过，无书面豁免。** 当前结论以本节、下方复验数据和唯一的 61 行判定表为准。旧阶段的“最终”指当时的写端版本，不是本轮 Swift Release。旧 2.5 Hz / 400 ms 数据仅作历史；旧 ≤405 ms 提议作废。允许修改主项目 Swift 的新授权取代原排除条款。未取得的数值统一写 `NaN`，不能用空表推算零。

本轮只验证无目标应用时的独立 UI 和引擎、私有文件映射的写端与读端、隔离面板和计时器。未启动、接入或修改目标应用，未改动注入、跨进程探测、拦截、认证或安装能力。没有宿主接入前后配对实验。测试用窗口、独立载荷、SwiftUI 面板与生产宿主分别判定。原包没有被替换。

按用户后续要求，§3 无目标改为 **UI 和引擎合计单核 ≤5%、唤醒 ≤10 次/s、总线程 ≤5**，替代旧 <0.5%、≤5 次/s、≤4 条。活动仍 <5% 单核。§12.4 保留首页流光，以最初原生效果为准。`D/final` 是一度停掉常驻流光的中间实验，`D/delivery`、`D/release` 是恢复旧版流光后的两个签名对照。`shared → lazy → quiet → cover` 分别为待机合并、按需加载 OCR、空状态去重、全遮挡暂停。**当前本地签名 Release 为 `D/cover`**，不等于通过生产验收的发布包。

**当前实测：** 两进程待机平均单核 2.2399%、唤醒 7.9764 次/s，三个窗口末端都是 12 条线程（UI 8、引擎 4）。CPU、唤醒通过，线程未通过。与 `before2` 相比，排除启动 5 s 后运行循环最长忙段 415.800 → 25.224 ms，整机 CPU 均值 26.3409% → 26.3779%，未见整机均值改善。无输入的地图静止段完整帧 228 → 0；拖动 55.698 fps、缩放 45.493 fps。首 AX 响应 394.691 ms。缺少生产宿主数据的指标继续判未通过。

### 当前五个时钟

| 条款 | 起点 → 终点 | 阈值与方法 |
| --- | --- | --- |
| §1.1 单次读取能力 | 开始取样 → 序列化完成且两路共享字节写完 | 5 ms 级。报 ≤5 ms 比例、p50/p95/p99/max；不含节拍排队。已有 JSON 的 `Publish` 只是后半段。 |
| §1.2–1.4 变化到字节 | 来源变更 → 完整新数据写至共享区，尚可不对外发布 | 5 ms 级；事件为主、5 ms 阻塞等待兜底、零自旋。以同一修订号配对变更和写完成时间，不把收到通知当成变更时间，不以进程内交接替代共享字节。 |
| §2.2–2.3 实际对外发布 | 相邻已对外提交的稳定快照时间戳之差 | 固定 5 Hz / 200 ms；按绝对计划点统计实际间隔、绝对抖动、漏发、末次减首次再减名义跨度。不能按心跳数、定时器触发数或平均 Hz 单独判定。 |
| §2.1 上限 | 第 i 对的计划点 → 两次发布都完成 | 120 Hz，连续 480 对，每对截止 1/120 s（夹具取 8,333,333 ns），超期必须 0。逐次记录开始迟到、双路墙钟和线程 CPU；不减掉调度成本。 |
| §2.2 读者可见 | 同一来源变更 → 独立读者取得该修订的稳定数据并校验 | 包含发布相位等待，5 Hz 最坏相位约 200 ms；另列调度、写入和读端开销。200 ms 不是总延迟硬上限；不另造宽限值。 |

本轮证据根 `D=/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui`，历史根 `H=/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract`。证据使用机器记录的 `+0800`，时长用单调时钟。百分位按最近秩计算。

### 无目标卡顿

`Sources/NextUI/NextHubView.swift` 的窗口出现触发 `NXHubLiveData.start`，预热后首次刷新，再由主 RunLoop common 模式 250 ms Timer → `refresh()` 每 4 拍 → `refreshPrivilegeStatus()` → `NXPanelHooks` → `NextUIBridge` → `PrivilegePill`。原版的状态和详情读取可同步查询守护服务；`launchctl` 的管道读取及 `NSConcreteTask.waitUntilExit` 进入主线程。`H/follow-up/aurora-idle/time-summary.txt` 有 12 个采样簇；见 `H/follow-up/aurora-bundle-idle/sample-8381.txt`、`D/bundle/ui.sample:898`、`D/before2/ui.sample:1764`。样本权重不是单次墙钟。原正式包未带逐次计时，精确单次最长阻塞为 NaN；同源码 Release 用默认关闭的 `AURORA_UI_TIMING=1` 复测。

1. `PrivilegePill.readStatus()` 使用原串行后台队列，一次返回状态及详情。首页单飞，离开取消回填，结果去重；预览的只读查询也离开主线程。主线程只负责派发，不把异步往返算成阻塞。
2. `animation` 至 `final` 先移除持续扫光作消融对照。交付版在可见时以 Core Animation 合成层保留预览、主按钮和三张卡片的流光。点击亮扫立即转发。耗 CPU 的持续重绘与每秒同步等待是两个不同问题。
3. TCC 预检、技能清单和插件目录扫描交给 `NXMainBundleProbe` actor，串行保护目录缓存。保留秒级刷新。抽屉也异步获取插件数。
4. `NXDriveTickDriver` 用 Observation 改变实际定时周期，`cadence` 阶段保持空闲 15/8 和 10/5 Hz，`delivery` 阶段待机均对齐到 2 Hz，工作时分别恢复 15/10 Hz。保留旧控制台让位。`NXPrivilegeSheetHost` 在窗口运行后才取得状态并直接绑定，移除 5 Hz 布尔镜像。
5. `demand` 将静音音频和复查计时器改为按活动启停，指针模型改为请求后后台加载。`stagger2` 引擎待机 15 → 5 Hz，保留心跳和状态流，活动、全分辨率请求或接管恢复请求频率。该 5 Hz 不是 §2.2 的装备和角色发布。`native` 将 Hub、HUD 和读端定时器对齐，全部通道缺失或无定位映射时对应读者改为 1 Hz，恢复后 4 Hz；减少 HUD 和首页同值写入。
6. `release` 在有 provider、无帧且非活动时让首页转为 2 Hz，发起请求立即转回 4 Hz；定位有映射但无 fix 时为 2 Hz。`D/release/extras.log` 对实际首页对象接替身状态，每段 2.08 s，重复启动、活动、返回、停止、重启分别观测 5/8/5/0/5 次状态刷新，权限 3/2/2/0/3 次。没有发出实际驾驶操作。
7. `shared` 仅 `NextUIBridge.swift` 变更（对照两份 `sources.sha256`）。即便标称时间边界一致，GCD 和主 RunLoop 也可能分别唤醒。`D/align.swift` + `D/release/align.log` 的 12 s 对照每项均执行 24 次，两个 GCD 定时器配合主 RunLoop 为 48 次中断唤醒；纯待机合用主 RunLoop 后 24 次。应用里将无实时任务的两个 GCD 定时器设为无到期时间，改由与 HUD 同一时基的主 RunLoop 回调代管 2 Hz；有实时任务时 Observation 恢复各自的 GCD 定时器。直接观察原 `hasRealtimeWork`，覆盖请求和推流。切到旧控制台时仍让位。没有调整光带、活动频率或引擎。

每个阶段 `D/<阶段>/swift.log` 是完整 Release 输出，`sources.sha256` 是构建前清单，构建后再校验；基线构建位于 `before/`，第二次启动使用相同二进制，测量在 `before2/`。每组 `idle.log`、`metrics.txt`、`ui.sample`、`engine.sample` 和独立的 `timing-stderr.txt`、`stats.log` 为复现依据。无目标时启动，热身 12 s，连续 30 s 读两进程，随后单独取栈，计时与 Instruments 分开。线程取窗口末端，唤醒为 `ri_interrupt_wkups` 差值/秒，内存列为两进程末端 physical footprint 十进制 MB，不是 RSS 或全程峰值。整机列为 CPU 各核忙碌 tick/总 tick，不能从不同窗口的差值推断因果。

| 阶段 | 整机 % | UI 单核 % / 唤醒每秒 / 线程 | 引擎同口径 | 合计同口径 | MB | 权限主线程最大 / Hub 最大 / RunLoop 最大 ms |
| --- | ---: | --- | --- | --- | ---: | --- |
| bundle 原包 | 52.6848 | 15.3848 / 90.2280 / 12 | 0.8584 / 15.2658 / 9 | 16.2432 / 105.4937 / 21 | 89.3439 | NaN / NaN / NaN |
| before2 同源码基线 | 26.3409 | 19.5479 / 94.4513 / 10 | 1.1805 / 15.3308 / 8 | 20.7284 / 109.7821 / 18 | 64.5712 | 99.353417 / 121.067583 / 756.419166 |
| permission 异步权限 | 22.5399 | 18.9463 / 99.8499 / 11 | 1.1063 / 15.2308 / 10 | 20.0526 / 115.0806 / 21 | 67.3566 | 0.017542 / 35.371833 / 75.749833 |
| animation 停持续重绘 | 23.7342 | 3.3247 / 43.5260 / 11 | 1.0452 / 15.2974 / 8 | 4.3700 / 58.8235 / 19 | 68.5854 | 0.019083 / 33.021583 / 35.077792 |
| environment 后台检查 | 14.9156 | 3.3732 / 43.6593 / 12 | 0.8806 / 15.0641 / 9 | 4.2538 / 58.7234 / 21 | 69.4209 | 0.005875 / 0.357917 / 14.816459 |
| cadence 驱动器 | 19.1213 | 3.1957 / 27.7952 / 11 | 1.0590 / 15.2307 / 8 | 4.2547 / 43.0259 / 19 | 69.5356 | 0.015250 / 0.411209 / 21.938833 |
| final 直接绑定（无常驻流光） | 15.8837 | 3.1352 / 23.2627 / 11 | 1.0182 / 15.2307 / 8 | 4.1534 / 38.4935 / 19 | 63.9651 | 0.007208 / 0.490084 / 20.890583 |
| glow 合成层，同步版 | 26.3605 | 2.9051 / 22.2259 / 11 | 1.1828 / 15.2615 / 10 | 4.0880 / 37.4874 / 21 | 63.5882 | 0.008209 / 0.304375 / 11.085959 |
| demand 按需启用 | 29.0448 | 1.9690 / 20.6657 / 9 | 0.2920 / 14.8660 / 6 | 2.2610 / 35.5317 / 15 | 59.0661 | 0.008125 / 0.307500 / 1029.627083 |
| stagger2 引擎降频、分档光带 | 25.6403 | 2.2862 / 22.4971 / 10 | 0.1781 / 5.0660 / 6 | 2.4643 / 27.5631 / 16 | 62.2282 | 0.005875 / 0.304792 / 969.140250 |
| native 原生节奏、UI 对齐 | 21.1601 | 2.2631 / 8.9652 / 9 | 0.2025 / 4.9658 / 8 | 2.4656 / 13.9310 / 17 | 58.2797 | 0.005792 / 0.356459 / 17.060791 |
| delivery 双驱动待机对齐 | 25.6776 | 2.6252 / 6.1656 / 11 | 0.1840 / 4.8992 / 6 | 2.8092 / 11.0648 / 17 | 74.7620 | 0.006834 / 0.304208 / 20.348333 |
| release 首页与定位待机 | 25.9363 | 2.4893 / 4.9992 / 10 | 0.1947 / 4.9992 / 6 | 2.6840 / 9.9983 / 16 | 57.4113 | 0.006583 / 0.319291 / 29.637458 |
| release 复查 2 | 20.2812 | 2.4881 / 5.0991 / 9 | 0.2059 / 5.0325 / 7 | 2.6940 / 10.1316 / 16 | 66.3571 | NaN / NaN / NaN |
| release 复查 3 | 20.2068 | 2.2186 / 4.8992 / 9 | 0.2125 / 5.0991 / 7 | 2.4311 / 9.9983 / 16 | 66.3407 | NaN / NaN / NaN |
| shared 合用待机回调 | 33.8029 | 2.1187 / 2.7657 / 10 | 0.1831 / 4.9317 / 6 | 2.3018 / 7.6974 / 16 | 58.0995 | 0.005125 / 0.383416 / 29.431541 |
| shared 复查 2 | 20.8347 | 2.4241 / 2.8662 / 10 | 0.2044 / 5.0658 / 6 | 2.6285 / 7.9320 / 16 | 58.6402 | NaN / NaN / NaN |
| shared 复查 3 | 19.9146 | 2.2048 / 2.6662 / 10 | 0.2051 / 4.9658 / 6 | 2.4099 / 7.6320 / 16 | 58.6402 | NaN / NaN / NaN |

**最终判断：两项通过，线程未通过。** `D/shared/metrics.txt`、`metrics2.txt`、`metrics3.txt`，两次启动，第二次取相邻两窗，未开启内置计时。90.020275 s 共 698 次中断唤醒（7.7538 次/s），三窗合计单核占比算术均值 2.4467%，所有窗口合计 16 条线程。相较 `before2` 分别少 102.0283 次/s、18.2817 个单核百分点、2 条线程。整机 CPU 三窗均值 24.8507%，比基线低 1.4902 个百分点，但首窗高于基线；不证明整机卡顿完全消失。与 `release` 的三窗比较，即使不去掉流光也能从略超门槛降至每窗 <8 次/s。`D/shared/ui.sample:24,395,406,418` 及 `engine.sample:24,73,85` 再次确认至少 7 条有名线程，线程数不排除框架或停等线程。`ui.sample:24-394` 主线程无同步子进程等待，`462` 起权限后台队列仍有等待。`D/shared/source-scan.txt` 是最终源码全量检索。

`D/shared/timing.log` 首次计时因上一轮测试子进程尚在退出返回 19，`shared/stats.log` 因此无样本。`D/confirm` 使用指向 `shared/AuroraDrive.app` 的符号链接补采，SHA-256 相同，`confirm.log`、`timing.log`、`timing-stderr.txt`、`stats.log` 为有效记录。26 次权限派发 p50/p95/max 0.003583/0.005000/0.005125 ms，间隔 p50 1000.076250 ms；异步往返 p50/max 19.147750/144.753500 ms。53 次首页回调最大 0.383416 ms，TCC/清单后台最大 38.196125/5.639000 ms。排除头 5 s 后 RunLoop 最长忙段由 415.799834 降至 29.431541 ms。仅在初始阶段建立 5 个流光动画，没有周期性重新创建。

`before2 → release` 首轮同口径：合计 CPU 下降 18.0444 个单核百分点，唤醒少 99.7838 次/s，线程少 2 条；整机观测下降 0.4046 个百分点。末值按未舍入的原始计数求和。`release/metrics.txt` 中窗口长 30.005058 s，两进程各 150 次中断唤醒，合计只是压线。首尾线程总数 17 → 16，末端 RSS 分别 131,219,456 和 33,079,296 B。`ui.sample:24,533,544,556` 和 `engine.sample:24,42,54` 已见两条主线程、AppKit 事件线程、各两条 ANE 服务线程，另有 libdispatch 工作线程。仅这些有名线程就超过 5；这是当前进程配置的实测，不能据此推定所有架构的物理下限。

`D/release/stats.log` 中主线程派发 26 次，p50/p95/max 0.004084/0.006084/0.006583 ms，间隔 p50 1000.089 ms；异步往返 p50/max 19.609917/92.406125 ms。`ui.sample:24-532` 主线程没有 `waitUntilExit`，`594` 起权限队列仍有，`689` 起为 TCC 队列。TCC 和清单后台最大 61.380417/2.725125 ms。排除头 5 s 后 RunLoop 最大忙段由 415.799834 降至 29.637458 ms；全应用精确最长阻塞仍为 NaN。`D/release/source-scan.txt` 留存全 Sources 检索，包括旧控制台、安装流程、用户主动触发 I/O 和计时器，命中不等于主线程执行。原控制台仍可调用同步状态接口；本轮仅确认首页路径消失。

中间版 `before2 → final` 合计单核降低 16.5750 个百分点，唤醒减少 71.2886 次/s，线程增加 1；整机观测下降 10.4572 个百分点。样本为非同时、非随机化的单窗口，不能把整机差额全归给 AuroraDrive。仅异步权限阶段唤醒反升；持续重绘移除后，UI 单核下降 15.6216 个百分点。`final` UI 和引擎 RSS 分别 137,134,080 和 43,548,672 B，不能把二者简单相加当成独占内存。多项同时变化的阶段只证明组合效果，没有单独因果估计。

`D/proc.cpp` 和 `D/intake/setup.log` 校准：旧 `H/follow-up/proc-window.cpp` 把进程 CPU raw 直接作 ns；本机 `mach_timebase_info=125/3`。进程时钟约 59.301 ms，raw 1,423,612 按旧算法是 1.423612 ms，换算后 59.317167 ms。历史 `H/follow-up/aurora-bundle-idle/app-open.txt` 的 0.5713% / 109.9631 次/s / 18 线程仍留档；按相同基准估算约 23.80%，不是实测新值。校准只针对该进程计数器，不对旧夹具其他时钟统一乘系数。

原始每次起点与墙钟见 `timing-stderr.txt` 中 `privilege_main`。基线 25 次 p50/p95/max 为 12.224916/22.725167/99.353417 ms，派发间隔 p50 998.619 ms。`final` 中间版 27 次为 0.005542/0.006333/0.007208 ms，间隔 p50 1000.013 ms；26 次完成往返 p50 23.657042、最大 134.013125 ms。后台 TCC/清单最大 92.029167/3.276000 ms。`final/ui.sample:24-439` 的主线程无原等待路径，`614` 起 `aurora.privilege.process` 有等待，`697` 起见 TCC。`runloop_awake` 是 ≥1 ms 的唤醒至休眠区间，可能含工作、嵌套 RunLoop 和调度；排除头 5 s 后最大 415.799834 → 6.986541 ms，不能等同于全应用最长单次阻塞。

中间版 `final` 仍见两进程音频和 ANE 服务线程、引擎 15 Hz 与 1 Hz 心跳、多个 250 ms 读端、双进程发现队列。引擎同一 tick 还承担录制和应急处理，未凭失焦或没有新帧强停。旧控制台 `MissionConsole.swift` 启动、tooltip、安装后状态检查及 `AuroraDriveApp.swift` 的其他用户触发路径不在首页 A/B 覆盖范围。未触发安装或授权，不能宣称全项目无同步等待。

### 后续复验：线程来源

`D/shared` 是本轮继续工作前的签名包。`D/ocr-control` 对同一包只设 `AURORA_SKIP_MODEL_LOAD=1`，无目标、双进程、保留流光。合计 1.4255% / 8.0653 次/s / 12 线程。两份 `*.sample` 中各少两条 `ANEServicesThread`。`DriveState` 在 UI 和引擎各有一个实例，原来创建时各启动一次 `SpeedOCRReader` 的异步双模型加载。把 I/O 放到后台不足以避免在没有帧时启动服务。这个开关只用于定位，不作为正式通过依据。

`D/lazy` 默认配置，无跳过加载开关。只改 `SpeedOCRReader.swift` 与 `AuroraDriveApp.swift`：运行时实例创建不预热，有需求再用原串行队列异步加载。帧先到时仅留最后一帧及原观测时间，重置清空；离线标注、自检仍等加载完成。`D/lazy/ocr.log` 直接编译同一实现，隔离输入和资源路径：真实模型异步派发 0.154458 ms，观察到两模型就绪 532.025 ms，主循环泵 89 次，重置后无旧帧；缺模型的默认和延迟配置均只收到最后的 136×48 帧并明确报错。不是业务启动或实帧识别验收。构建、源码和产物见 `D/lazy/{swift,preview,package,audit}.log` 和 `sources.sha256`，签名二进制 17:40:27 +0800，SHA-256 `1761088827ee43b97f6f9332afc38df98fbbdca14329048b9b376eccf909dec7`。

| 默认配置 | 整机 % | UI 单核 % / 唤醒每秒 / 线程 | 引擎同口径 | 合计同口径 | MB |
| --- | ---: | --- | --- | --- | ---: |
| lazy 1 | 20.9881 | 3.0100 / 2.8329 / 8 | 0.2126 / 4.8992 / 4 | 3.2226 / 7.7320 / 12 | 64.0960 |
| lazy 2 | 22.0450 | 3.0027 / 3.2661 / 7 | 0.2154 / 4.9992 / 4 | 3.2180 / 8.2653 / 11 | 64.3418 |
| lazy 3 | 20.8633 | 2.2698 / 2.9995 / 7 | 0.2255 / 4.9658 / 4 | 2.4953 / 7.9653 / 11 | 49.4651 |

`D/lazy/metrics{,2,3}.txt`、`ui.sample` 和 `engine.sample`：两个进程的 ANE 服务线程都已消失。UI 主线程、AppKit 事件线程、工作队列及引擎的工作队列仍计入总数。`D/minimal/empty.log` 的独立对照用仅显示一行字的 AppKit/SwiftUI 窗口和只在 5 Hz 从 GCD 定时器向主队列转发的进程，两窗末值均为 3+3=6（含停等者），见 `minimal/metrics{1,2}.txt`、`ui.sample`、`worker.sample`。这只是特定实现对照，不是 macOS 理论最小值，更不构成放宽门槛的依据。

`D/lazy/stats.log` 权限派发最大 0.005584 ms，Hub 最大 0.382042 ms，排除头 5 秒后 RunLoop 最长忙段 27.4335 ms。`D/lazy/cold.log` 首上屏 / 首 AX 响应 307.638 / 380.493 ms。`analysis.txt` 主线程同步进程等待 0 行；8.862 s 系统 GPU 活动并集 6.5804%，应用归属 NaN。`time`、`metal`、`export` 成功，`alloc` 附加超时 142。

补充线程消融：`D/minimal-direct/{empty.log,metrics1.txt,metrics2.txt,worker.sample,ui.sample}` 对同样的空 SwiftUI 窗口，将工作进程的 5 Hz 定时器直接绑定主队列，去掉一次队列转发。两次仍是 UI 3 + worker 3 = 6，合计 CPU 0.0313/0.0308%、唤醒 5.0316/4.9319 次/s。未观察到线程下降，不把该实验改到生产引擎。实验不构成任何豁免。

### 同值通知与遮挡

`D/quiet` 相对 `lazy` 仅改 [AnomalyRuntime.swift](../../Sources/NextUI/AnomalyRuntime.swift)：空快照已经为空、通道状态和统计值相同时不再重复赋值。未更改实际轮询周期、陈旧判定、清空条件或协议。`D/idlebaseline/idlemodel.log` 与 `D/quiet/idlemodel.log` 各约 5.56 s，三路均 `.gone`，Swift Observation 同值通知 6 → 0，正对照均 true。`D/lazy/idlemodel.log` 先前断言仅接受 `.unavailable`，实际为 `.gone`，该次失败保留。`D/quiet/package.log` 本地签名二进制 SHA-256 `fe9287ba089c81a08a065be62f6fcd4dcdc245a2f656cf0594e4d4b94bfc270a`。

`D/screen6`、`D/screen7` 用 `quiet`，在前台或命中检查失败时退出 8，未发送拖动。`screen7/frames.log` 中地图中心命中 AXButton，对应下层首页的“进入自动驾驶”。`screen7/stderr.log` 与 `phase stillmap` 同一单调时基，4.005037 s 内 8 次 Hub 回调、4 次权限派发、4 次 TCC、4 次清单检查；窗口完成 228 帧，取样区域内容变化 0。仅凭内容不变不能说后台工作已停。

`D/cover` 在 [NextHubView.swift](../../Sources/NextUI/NextHubView.swift) 将全地图、全窗抽屉与首页呈现寿命分开：共享业务驱动只在出现时启动，覆盖期间停止首页定时器、取消未完成的 UI 请求回填并隐藏底层辅助功能及点击目标。返回立即刷新；窄抽屉、可见失焦窗口仍工作。[NextComponents.swift](../../Sources/NextUI/NextComponents.swift) 隐藏原有光带视图，沿用原 `duration` 和 `firstSweep`；无轮询动画。另将 OCR 后台纯加载函数标为 `nonisolated`，未改变计算单元和加载策略。`D/cover/ocr.log` 实模型派发 0.751250 ms、观察到就绪 106.493 ms、主循环泵 17 次，缺资源两组及重置通过；仍有老的 Sendable 和弃用警告。

| 默认配置 | 整机 % | UI 单核 % / 唤醒每秒 / 线程 | 引擎同口径 | 合计同口径 | footprint MB |
| --- | ---: | --- | --- | --- | ---: |
| quiet 1 | 23.7411 | 1.4262 / 3.1995 / 7 | 0.1170 / 4.9992 / 4 | 1.5432 / 8.1986 / 11 | 58.6893 |
| quiet 2 | 20.9123 | 2.2727 / 2.6995 / 8 | 0.1979 / 4.9992 / 4 | 2.4706 / 7.6987 / 12 | 58.6401 |
| quiet 3 | 21.2112 | 2.0585 / 2.5662 / 8 | 0.2088 / 4.9992 / 4 | 2.2673 / 7.5654 / 12 | 58.7876 |
| cover 1 | 28.8744 | 2.2782 / 3.4328 / 8 | 0.1688 / 4.9658 / 4 | 2.4469 / 8.3986 / 12 | 58.3288 |
| cover 2 | 26.4690 | 2.1233 / 2.8662 / 8 | 0.1834 / 4.9658 / 4 | 2.3067 / 7.8320 / 12 | 58.8040 |
| cover 3 | 23.7904 | 1.7830 / 2.6995 / 8 | 0.1830 / 4.9992 / 4 | 1.9660 / 7.6987 / 12 | 54.5933 |

原始计数 `D/{quiet,cover}/metrics{,2,3}.txt`，复算与输入哈希见 `summary.txt`。各两次启动，第二次为相邻两窗，不开内置计时、不录屏。`quiet` 三窗单核均值 2.0937%，704 次唤醒 / 90.015119 s；`cover` 718 次 / 90.015193 s，较 `before2` 少 101.8057 次/s、18.4885 个单核百分点、6 条线程。前台首页并未因遮挡改动再次降低均值，不能把不同时间的整机负载差异归因于代码。`cover/ui.sample:24,509,520` 有主线程、AppKit 事件线程、停等的工作线程；`engine.sample:24–46` 三条以 `__workq_kernreturn` 为主，一条 `__sigsuspend_nocancel`。线程读数取进程计数，不累加 sample 的队列分组，不剔除停等者。未关闭引擎或用单进程开关换取数字。

`D/cover/ui.sample:24–508` 主线程未见 `waitUntilExit`；`547` 起后台 `aurora.privilege.process` 仍有两条等待栈（560、595）。[计时汇总](../.local/perf-contract/dec12-ui/cover/stats.log) 26 次权限主线程派发 p50/p95/max 0.003500/0.004916/0.005000 ms（改前同步 12.224916/22.725167/99.353417 ms），周期中位数 999.992125 ms。异步往返 p50/p95/max 24.559917/90.152708/144.581583 ms，后者不是主线程阻塞。52 次 Hub 回调最大 0.234500 ms；TCC、清单后台最大 31.787250/3.095917 ms。运行循环最长忙段全窗 756.419166 → 25.224208 ms，排除头 5 s 后 415.799834 → 25.224208 ms，忙段含计算，不能当精确纯等待。[冷启动](../.local/perf-contract/dec12-ui/cover/cold.log) 297.335 ms 仍无可见窗，首次上屏 300.343 ms，首次 AX 响应 394.691 ms，未达标。

### 单窗帧证据

`D/visible.sh` 与 `D/windowframes.swift` 在权限预检已有许可、无其他实例及无目标时，匹配测试包路径、PID、AX 窗口矩形和窗口号。ScreenCaptureKit 只取这一个窗口，关闭光标和声音，记录 `complete` 帧的显示时间、应用窗口尺寸、抽样像素哈希和变化数。`windowstats.rb` 在整段单调时间内按显示时间去重，保守地不计首帧，比较相邻帧，取中心区域每 5 像素的 RGB 高 5 位。缩放还要求窗口实际尺寸改变，地图拖动还要求画布中心 X 发生多次变化且像素变化 ≥100 个采样点。没有用 AX 请求数、定时器、回调次数或全屏刷新率代替应用帧率。测的是该窗口被合成输出的帧，不是面板物理扫描次数；采集开销与空闲 CPU 分开。

`D/screen1/test.log` 为采集器图形初始化失败 134；`screen2` 完成缩放后未匹配地图按钮 5；`screen3` 窗口矩形匹配失败 3。`screen2/4/5` 指三个独立目录 `screen2`、`screen4`、`screen5`，均用 `lazy`。各自 `frames.log`、`windows.txt`，连续缩放 240/240 受理，实宽 960–1200 pt，三次测得 56.2085 / 45.6609 / 44.9631 fps。`screen4` 和 `screen5` 只向 PID 投递拖动，地图中心 X 始终为 5787.1，故拖动帧率 NaN。`screen5` 地图静止 4.005024 s，240 个完整帧、内容区变化 0，进一步检查被遮挡的合成。三个运行的 1200×760、880×729、980×740、1200×800 各有 68 个带标签的可访问子元素（含 6 个按钮），关键标签齐全，边界越界和成对相交均 0。检查对应无目标首屏，不声称覆盖所有弹窗、文案或其他屏幕配置。

**当前签名包的真实窗口**：[执行日志](../.local/perf-contract/dec12-ui/screen8/test.log)、[逐帧输出](../.local/perf-contract/dec12-ui/screen8/frames.log)、[尺寸与静置](../.local/perf-contract/dec12-ui/screen8/windows.txt)、[拖动核验](../.local/perf-contract/dec12-ui/screen8/drag-check.txt)、[内置时钟](../.local/perf-contract/dec12-ui/screen8/stderr.log)。测试仅针对本次启动的应用，未打开目标。工具在坐标、窗口身份、输入空闲、前台、画布及辅助功能检查成功后才开始拖动。AX Raise 返回 −25205，但实查前台 PID 匹配，起、中、终位置均命中这一个窗口的 AXGroup；关闭地图返回 0。

| 状态 | 秒 | 完整帧 | 经变化核验的帧 / fps | 间隙 p50 / p95 / max ms |
| --- | ---: | ---: | --- | --- |
| 首页无输入，保留独立流光 | 5.005019 | 229 | 210 / 41.9579 | 16.598 / 20.620 / 1509.586 |
| 连续布局 960–1200 pt | 4.000615 | 241 | 182 / 45.4930 | 17.018 / 33.519 / 133.235 |
| 地图静置 | 4.005104 | 0 | 0 / 0 | NaN，无新帧 |
| 地图连续拖动 | 4.003707 | 224 | 223 / 55.6984 | 16.690 / 32.491 / 90.323 |

静置段 429 条 `idle` 状态贯穿整段，之前和之后有完整帧，未断流。Hub、权限、TCC、清单各 0 次，仍有 5 段 RunLoop 忙段。§9.1 的 1 fps 是允许降档，不要求强制发送重复帧。首页流光本身有内容变化，单独列出。§9.2–9.3 按整个时段的实际变化帧数除以时长；存在长间隙，未声称每帧或每个滑动窗口都达标。`screen8` 在 1200×760、880×729、980×740、1200×800 四档各 68 个带标签子元素、6 个按钮，关键标签缺失、越界、成对相交各 0，PNG 及哈希同目录。

`windows.txt` 中拖动初算 `validated=false`、`NaN` 保留：每隔 30 步在第 15 步起采样，两次三角往返恰好仅落在 60 / 180 pt 两种位移。用 `verify-drag.rb` 对**同一原始记录**做独立核验，包含拖前、拖后共 10 个真实 AX 读数，X 为 5787.1、5665.2、5421.4、5779.0 四个值，范围 365.7，Y=6302.0、视野 1200 m 不变；往返每点位移比均约 2.03167。固定窗口，内容变化每帧至少 2612 个像素采样点，四等分为 50、57、58、58 帧，无首帧或重复显示时间计数。关闭地图到重挂首层 2.959 ms、首次 Hub 刷新 4.169 ms、权限派发 4.178 ms、首次观察到地图坐标消失 32.652 ms、首次内容变化 40.945 ms，只能证明首页局部恢复，不能代替完整模块切换。

### 流光复原与调度

`D/cover/motion.log` 链接 `cover` 的 Release NextUI 对象，三卡周期 **6.535 / 9.266 / 5.899 s**，首次中心进入 2.549 / 3.565 / 2.243 s，速度 656.97 / 463.34 / 727.73 pt/s。原来每卡都走约 4.05 倍自身宽度；距离按旧实现保留，周期、可见时间及入场时刻不同。缩放、盖地图、全窗抽屉再返回均保留原图层、周期与起算时间。全遮挡 0 层、返回 5 层，部分遮挡 5 层，非关键但可见窗口 5 层，隐藏 0 层，再显示后 55.643 ms 复查 5 层。签名进程 `cover/stats.log` 首次安装 5 层，5 s 后重建 0 次。以下为还原过程的历史样本。

`../../.agents/nextui/v1.html` 无长条扫光；`index.html:912,1269` 网页每 24 s 重抽时长和延时。NextUI 文件无 Git 版本可取，直接链接 12 月 3 日 21:24 最早的本地 Swift UI 组件运行，构建身份和坐标见 `D/first/original.log`。旧 `NXBarCard` 的 `_slowPhase` 初值 −1.2，三条 `_slowDuration` 实际 6.020728、9.208530、5.941999 s。1060 pt 宽度下，光带中心首次入界约 2.44、3.55、2.34 s。原生卡片不是按行分档，无需持续重抽或额外定时器。按原来的 `5.2...9.7 s` 独立抽取，原宽 56%，横移从 `−1.2 × 1.5` 到 `1.5 × 1.5` 个容器宽度，紫青加亮，进出场有留白。保留预览 8.5 s 和主按钮 3.4 s 白光。`D/shown2/motion.log` 同步扫光版和 `D/stagger4/motion.log` 人为分档版均非交付版。

`D/native/motion.log` 实测三条中心入界 2.435/3.344/3.547 s，速度 671.56/487.69/459.01 pt/s。`D/delivery/motion.log` 再次随机得到周期 6.8203/5.9706/6.8042 s，速度 629.44/719.02/630.93 pt/s，每圈行程均约 4.05 倍卡宽。两条可偶然接近，100 ms 采样中第一、三条同时首次入界；不强制错开。以上为 `presentation()` 层位置，不是显示器 fps。窗口缩至 880×729、放至 1200×800 未重置周期和相位；非关键可见窗保持 5 条，隐藏 0，重现 5，离开首页 0，回首页 5。`native` 复查花费 279.921 ms，`delivery` 为 52.458 ms，包含测试主动等待，不证明完整模块 ≤100 ms。

`D/release/motion.log` 对照版 NextUI 对象，1060 pt 卡宽下三条周期为 5.2135/9.5179/7.0948 s，中心入界 2.047/3.574/2.760 s，速度 823.55/451.04/605.10 pt/s。每圈行程 4.0505/4.0499/4.0501 倍卡宽，光带宽 593.6 pt。不是定距队列，也不保证永远不相遇。缩放未重置，隐藏、切页时动画为 0，重现和返回时为 5；重现后 54.152 ms 复查。`D/release/stats.log` 真实应用 26 s 启动了 5 次扫光动画，头 5 s 之后新增 0；应用不需要逐帧重建光带，不代表合成器开销为零。

**最终复查** `D/confirm/motion.log` 用最终 Release 的 NextUI 对象。三张卡周期 **7.083/7.823/9.125 s**，光带中心首次入界约 **2.758/2.961/3.470 s**，速度 **606.17/548.75/470.47 pt/s**，总行程约 4.05 倍卡宽，中心横穿可见区域用时 1.749/1.932/2.253 s。各动画安装时间只差不到 0.1 ms，视觉错开来自各自的屏外行程用时。缩放两次相位连续；可见 5、隐藏 0、返回 5、切页 0、回首页 5，重现后 56.125 ms 复查。未引入逐帧计时器。

`D/delivery/driver.log` 与 `D/engine2/enginecheck.log` 直接编译调度函数，替身状态只计回调，不启动实际业务。UI 九状态通过；引擎十状态通过，5 Hz 待机，发起请求/全帧后恢复 15 Hz 首回调 68.277/71.424 ms，20 Hz 配置下录制/接管首回调 53.901/54.943 ms。保留 `D/delivery/enginecheck.log` 的夹具编译失败和 `D/stagger/swift.log` 的构建失败。未据此判定生产空闲恢复通过。

`D/driver2/driver.log` 用最终版的驱动、实际 `hasRealtimeWork` 及 `NXClock` 跑 14 个状态，每段 1.05 s。待机 2/2、请求 15/2、活动 16/10、推流 16/2、旧控制台接管和停止 0/0、重启 15/10、复位 2/2，首次请求 70.914 ms。保留 `D/shared/driver.log` 替身变量合并声明导致的编译失败。`D/release/enginecheck.log` 引擎十状态复测，首次请求 70.649 ms，全帧 67.118 ms。调度恢复不等于状态、数据和界面都已恢复。

### 隔离写端复测

`D/final/checks.log` 记录所有权、并发启停、双路开关、异常恢复和 Swift 读端。旧 `H/follow-up/lifecycle.log` 与 `D/intake/checks.log` 的失败保留。历史断言立即枚举进程线程，`D/intake/diagnostic.log` 的 50 轮诊断中有枚举后查询时已消失的线程；线程数不是工作线程身份。保留即时计数及运行状态校验，只在异常计数后等 10 ms 再验，最后关闭要求回到初始线程数。故意不关闭的退出场景与后续接口测试使用不同私有目录，不让新鲜映射影响下一例。最终 10/10 生命周期和 25 轮诊断完成，异常后 seq=4、下次空快照 seq=6；Swift 读 2000/50，未知 hp=nil，已验证 hp=102。无法由此证明宿主线程上限。

`D/final/phase.csv` 由 `D/phase.cpp` 对已构造载荷作两字段变化，6 种相位各 25 次；按绝对 200 ms 计划睡眠，到点调用两个现有写端。第二次返回为写完成上界；另一线程经信号量唤醒，独立只读映射核对实际字段和前后偶数序号。读回仅覆盖两个字段，不等于 Swift 全量解码。现有 v1 原位写入时即提交，不能独立提前写入并延后发布；此处写完成与读回是两个观测点，不是两个生产协议阶段。首路还可能早于次路可见。统计见 `D/final/phase.log`：

| 指标 ms | n | p50 | p95 | p99 | 最大 | ≤5 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 5 Hz 双路写调用 | 150 | 5.412250 | 6.923167 | 8.487417 | 10.345709 | 52/150 (34.67%) |
| 变更到双路写完 | 150 | 109.075417 | 203.836583 | 206.365250 | 207.629125 | 0/150 |
| 计划相位等待 | 150 | 99.199875 | 194.264417 | 195.799958 | 198.740875 | 非门槛 |
| 到点后迟到 | 150 | 3.728750 | 5.050792 | 9.519250 | 9.979833 | 非门槛 |
| 独立读回增量 | 150 | 0.025916 | 0.052500 | 0.071875 | 4.309417 | 非门槛 |
| 变更到读回 | 150 | 109.105167 | 203.867125 | 206.374500 | 207.659958 | 非门槛 |
| 5 Hz 完成间隔 | 149 | 199.883542 | 205.181792 | 207.221500 | 209.056000 | 非门槛 |
| 绝对抖动 | 149 | 2.147958 | 5.785458 | 8.726750 | 9.056000 | 非门槛 |
| 120 Hz 双路写调用 | 2400 | 2.914334 | 4.651375 | 6.440375 | 34.941709 | 2320/2400 (96.67%) |
| 120 Hz 计划至完成 | 2400 | 3.908024 | 6.046445 | 10.093460 | 39.801042 | 2070/2400 (86.25%) |

5 Hz 夹具最短间隔 191.273250 ms、均值 199.971758 ms，实频 5.000706 Hz，150 对连续，错过整周期 0，首末累计差 −4.208042 ms。**生产仍未锁定 5 Hz**：`channel_heartbeat.hpp:30-31,120-127` 无发布者 250 ms，有发布者 400 ms；`plugin.cpp:1604-1655` 按 pending 消费，非每拍必发。库存门限不是 5 ms 事件兜底，角色仍受发布周期限制；采样、源构造、生产读者可见性均为 NaN。进程内 `LatestSnapshot` 不能算共享区双槽；v1 布局未变。

历史续测 `H/follow-up/capacity-continued-summary.txt` 为 65/2400 超期（1 写前已迟到、14 墙钟超限、50 叠加，线程 CPU 超限 0）。本轮先有 `D/isolated/capacity.csv` 单轮 0/480、计划至完成最长 2.895359 ms。随后 `D/final/round1.csv` 至 `round5.csv` 每轮 480 对，超期 3/9/7/8/9，合计 **36/2400，未通过**；没有依据把差额归于 UI 改动。逐次数据及汇总见 `D/final/repeat.log`。最大迟到 36.973834 ms，线程 CPU 最大 5.201875 ms。第 5 轮 #377 在运行前就错过截止点，写 2.827208 ms、CPU 1.834584 ms；#212 迟到 0.887487、写 13.516167、CPU 3.498542 ms；#44 迟到 1.345389、写 7.006417 ms。已证实调度迟到、写期间非 CPU 时间和两者叠加均可超期；不能仅从差值认定具体锁、系统抢占或硬件上限。

`D/final/analysis.txt` 分解：36 次中写前已迟到 13、仅双写墙钟超限 11、叠加 12，线程 CPU 超限 0。该阶段独立首轮 `D/final/capacity.csv` 另为 10/480 超期，最大 51.016304 ms，未混入五轮。最后 `D/release/capacity.csv` 重新编译，**单轮 0/480**。`D/release/capacity-summary.txt`：计划点至完成 p50/p95/p99/max 为 3.791197/4.731786/5.723581/7.956079 ms，≤5 ms 465/480；调度迟到最大 2.170180 ms，双写墙钟 2.711958/3.655792/4.693625/6.080792 ms，≤5 ms 477/480（99.375%），线程 CPU 最大 5.014625 ms。未改变 C++ 发布者，不能以有利的一轮消除超期记录。

`D/release/checks.log` 末次所有权 14/14、生命周期 10/10、线程诊断 25 轮、Swift 只读接口通过；第 10 轮关闭出现 `immediate=2 settled=1 expected=1`，诊断有枚举时存在、查询时消失的对象。5 s 各 19 次心跳，最大年龄 251.204/251.117 ms，关闭用时 3.593 ms。末次 Swift 读端与 C++ 头文件、写端未随 `shared` 改变。`D/release/render.log` 的非离屏窗口从私有映射解码 2000/50 用时 1.920125 ms，实际库存、角色面板首次布局至 flush 分别 136.536500、48.086166 ms；`inventory.png`、`party.png` 均 1180×730，`supplement.log` 像素采样分别有 1930、4327 个不透明亮点。`D/final/render.log` 上一次为 1.485、153.445、47.812 ms。实际组件已显示，未证明生产持续刷新、滚动帧率或全链内存。

### 本次隔离复验

以下为 `D/cover`，未改生产 C++。改前至 `D/final` 的频率、超期记录和失败原因仍保留。测试使用预建的 2000 / 50 JSON 和私有文件映射，`Publish` 返回时刻是双写完成的上界，同一进程的另一线程收到信号后读回并校验，**不是生产采样、生产读端，也不是两路同时对外提交的证明**。表中均为 ms，超期按原始纳秒算。

| 路径 | n | p50 | p95 | p99 | 最大 | ≤5 ms |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| 5 Hz 双写 | 150 | 3.672625 | 4.663625 | 5.506541 | 5.629750 | 148/150，98.67% |
| 模拟变化至写完 | 150 | 110.741083 | 207.639417 | 210.992166 | 213.488291 | 5/150，3.33% |
| 调度迟到 | 150 | 4.562333 | 10.056958 | 10.101833 | 10.136541 | 非门槛 |
| 写完至读回 | 150 | 0.033292 | 0.058333 | 0.073625 | 0.118625 | 150/150 |
| 模拟变化至读回 | 150 | 110.790542 | 207.686125 | 211.017166 | 213.561916 | 5/150 |
| 相邻双写完成间隔 | 149 | 200.241750 | 207.982667 | 210.121625 | 211.016458 | 非门槛 |
| 绝对抖动 | 149 | 3.577250 | 9.118084 | 11.016458 | 11.056041 | 非门槛 |
| 120 Hz 续测双写 | 2400 | 2.673125 | 4.176084 | 4.882750 | 13.768541 | 2384/2400，99.33% |
| 120 Hz 续测计划至完成 | 2400 | 4.270214 | 6.056427 | 7.225946 | 20.011946 | 1829/2400，76.21% |

[原始逐次记录](../.local/perf-contract/dec12-ui/cover/phase.csv)、[汇总](../.local/perf-contract/dec12-ui/cover/phase.log)：间隔最小 188.943959、均值 199.929243，5.001770 Hz，漏发 0，首末相对名义跨度 −10.542833。#1 等待 198.476125 + 迟到 10.027083 + 双写 4.985083 + 读端 0.073625 = 213.561916。`wait` 为计划点减实变时间的**有符号差值**，#36、48、54、102 模拟源晚 0.026–0.115 ms 才变化，实际等待下限为 0，并非负耗时。原始全样本保留；仅看在计划点前已变化的 146 对，变化至字节 ≤5 ms 仅 1 对。v1 不存在单独的未发布槽，不能将此实验判作 §1.3 或 §2.2 的生产通过。

[首轮](../.local/perf-contract/dec12-ui/cover/capacity.csv) 0/480，计划至完成 p50/p95/p99/max 为 3.921580/5.552609/6.552189/6.818128，双写 470/480 ≤5 ms，最长 5.886250。[五轮](../.local/perf-contract/dec12-ui/cover/repeat.log) 每轮 480，超期 4/6/0/2/2，**14/2400**，调度迟到最大 16.047529，线程 CPU 最大 4.870542。[逐条分解与 SHA-256](../.local/perf-contract/dec12-ui/cover/misses.txt) 写前已超期 4、仅写墙钟超限 4、两者叠加 6，线程 CPU >8.333 ms 为 0。第 2 轮 #464 开始已迟到 16.047529，#465 仍迟到 11.681196；第 1 轮 #113 写 13.768541、CPU 2.451709；第 2 轮 #403 迟到 4.637342、写 4.057417。证据能区分等待与执行，不能证明哪种抢占、硬件极限或已消除超期。不同轮次没有修改写端，不将 65 → 36 → 14 归因于 UI 优化。

[生命周期及接口](../.local/perf-contract/dec12-ui/cover/checks.log)：所有权失败 0，启停 10/10，线程诊断 25 轮，14 次打开、3 次关闭在枚举后查询时出现 `vanished=1`，10 ms 后复查均回到 2 / 1，`joined_ids=0`。两路各 19 次心跳，最大年龄 251.201 / 251.113，关闭 1.163。错误帧/空帧 seq 4/6，Swift 解码未知 hp=nil、已验证 102。`reconnect.log` 初版夹具误把尚未创建的私有映射当成 `.gone`，exit 3；[重测](../.local/perf-contract/dec12-ui/cover/reconnect2.log) 实际状态 `.unavailable → .ready → .gone → .ready → .gone`，数量 `0/0 → 2000/50 → 0/0 → 2000/50 → 0/0`。两次观察到就绪为 138.699/250.959 ms，非全链恢复。[实际面板](../.local/perf-contract/dec12-ui/cover/render.log) 非离屏解码 1.521041，库存 / 角色首布局至 flush 128.898292/43.257333，截图 1180×730，亮点 1930/4327。渲染用现有私有 `final/writer_bench`、`final/mapper.o`；重连另用本轮新编译的 `cover` 对象。

`D/cover/extras.log` 中 Hub 待机/活动/返回各约 2.08 s 内回调 5/8/4，遮挡、停止、以遮挡状态启动均为 0（权限请求也为 0），两次启动共预热 2 次。`driver.log` 空闲 UI/定位均 2 次，活动 16/10 次，请求后首 tick 69.927 ms，`enginecheck.log` 待机 5 Hz，恢复请求频率后首回调 53.922 ms。仅为隔离调度验证。局部预算测试 1.268833 ms 触发、45.012 ms 未触发、再加 10.003 ms 触发；40000 次平均 260.850 ns，200 次/s 估计 0.00522% 单核，不代表全链硬切或诊断总成本。

### 构建身份与边界

2026-12-12，时间为产物 mtime（+0800）。首次修正关闭路径所有权静态成员和发布回调签名之后，默认构建重新编译、链接 EquipmentManager；显式双目标只同步配置，Core 没有重链。完整输出为 `H/resume/build-first.log`、`H/resume/build-first-core.log`，均 exit 0。本轮未改生产 C++。依赖清单 `D/intake/deps.txt`，Ninja dry-run 和输入哈希 `D/intake/setup.log`、`D/shared/audit.log`。下表来自 `D/shared/package.log`，`codesign --verify --strict` 成功。Swift 和预览完整输出 `D/shared/swift.log`、`D/shared/preview.log`，保留原始警告和构建后源文件复核。原包哈希 `e92b239798ea596556f408373f69e1ea4207169d527fbe09f984599754def59b` 未被替换。

| 产物 | 时间 | 字节 | SHA-256 |
| --- | --- | ---: | --- |
| `build-macos/bin/Anomaly/Anomaly.Core.dylib` | 01:09:47 | 6125552 | `851a98808a0caaf1800051860ab4393c885f96191d9fb76479a1359f167fcb09` |
| `build-macos/bin/Anomaly/plugins/EquipmentManager/plugin.dylib` | 12:29:02 | 3357136 | `c7fa35472d41f61fd06d9eeeef48d7fb5a94420cb53d3b66d008be4341398163` |
| 主项目 `.build/scratch/release/AuroraDrive` | 17:01:28 | 22902456 | `0982782e327f77c47c48e55a82d54afdd72a5baae513a535ad21a03286c22608` |
| `D/shared/AuroraDrive.app/Contents/MacOS/AuroraDrive` | 17:01:40 | 22769456 | `3118a1fc6d86cb94aa78b37cc96a7643cc7eccc61819af674ffdccaf4674ac8e` |

同一 arm64 UUID `CA655C20-91EB-3BBD-9260-DDEB185EE2D5`。签名包沿用原 Info.plist、本地签名，仅用于验证，不是安装包。`D/before/swift.log` 对照二进制 `1f6ee3ba75bc5e0d4d5379ec80bcdc8a424a25f274928010981a023a25fb5e7f` 是加计时点的工作树 Release，不等于 12 月 10 日历史包。`D/release/package.log` 对照包 `88b1a0f03986e3df4dd3ba0b7fc215587d5948b4608100132032f380abd4e6d2`。

`cover` 的 [Release 输出](../.local/perf-contract/dec12-ui/cover/swift.log)（133.23 s）、[预览输出](../.local/perf-contract/dec12-ui/cover/preview.log)（16.21 s）、[签名、产物与哈希](../.local/perf-contract/dec12-ui/cover/package.log)、[输入清单](../.local/perf-contract/dec12-ui/cover/sources.sha256) 及 [依赖检查](../.local/perf-contract/dec12-ui/cover/audit.log) 均已留存。2026-12-12 +0800：Release 18:07:01，22,974,936 B，`05252b8341a7c788d07b13dd5fb540207ccbd822423db4c07473e6148a3d0965`；本地签名 18:07:20，22,841,520 B，`980dc4cff93c00ad393246454841bd78ebadc0d24cc9af9656d25cf34cf69a62`，UUID `7BC57C2B-080D-3057-A312-8B1D70876E75`。原包、Core、EquipmentManager 哈希仍与上表及原始记录一致。上方 `shared` 段落的“最终”只指该历史阶段。

### 生产证据缺口

以下前两条的“最终”特指 `shared` 历史阶段。当前 `cover` 的真实窗口结果见上方单窗帧证据。`D/quiet/{stats.log,cold.log,analysis.txt}` 权限主线程派发最慢 0.006250 ms、首页最慢 0.407167 ms、稳态主循环忙段最长 7.707834 ms，首上屏 / AX 为 316.370 / 396.170 ms；系统 GPU 8.4807%。`D/cover/analysis.txt` 为 8.687091 s 中 16238 个系统 active 区间，并集 0.567158 s（6.5287%）。两个阶段均无可直接归属 AuroraDrive 的 active 行，GPU 和 ANE 不能填 0。`D/cover/source-scan.txt` 同时保留历史控制台、首次初始化时的同步 I/O 和显式用户操作等其他调用，未据此推断它们都在主线程或都已解决。

- **启动和交互**：`H/follow-up/aurora-live/cold.log` 旧调试包 AX 4164.110/7189.262/NaN ms。`D/before2`、`delivery`、`release`、`shared` 的 `cold.log` 从创建进程前到首次观察到窗口分别为 1071.006/384.672/298.574/417.157 ms，至首次 AX 窗口响应分别为 3167.618/482.302/438.128/489.747 ms。每版一次，新进程但未清系统缓存，AX 是响应代理而非输入事件往返。最终版最后一次未观察到窗口已达 311.562 ms。首屏及切换仍缺全状态下的视觉核验。
- **窗口实动**：`D/before3/bounds.txt`、`D/release/bounds.txt`、`D/shared/bounds.txt` 每段约 4 s，先匹配 PID、窗口号和矩形，再分别试静置、向自身投递拖动、AX 移动、AX 改尺寸。最终静置变化 0，鼠标实际位移 0；AX 两组各 240/240 受理、无缺失，位置最大变化 46 pt，宽度 192 pt。三版实际位置变化 165/205/189 次，尺寸变化 183/217/228 次。不能把边界采样、动画层位置、整机 swap 次数当应用实际显示帧数，不能把 AX 移动当鼠标拖动。连续拖动和布局的应用 fps 都是 NaN。
- **GPU 与 ANE**：`D/shared/analysis.txt` 汇总 8.716192 s 内 14871 个 active 区间，并集合计 0.489799 s，系统占比 5.6194%，没有能直接归属此进程的 active 行。`D/permission`、`final`、`delivery`、`release` 同法系统分别 7.7522%、10.1097%、6.2331%、4.9586%。无可归属的 ANE 利用率数据，未请求系统权限。没有活动及宿主配对帧、争用或回调计时，不能以离线写耗时、局部预算触发代替生产测量。
- **§11.4–11.6**：`src/platform/macos/memory_probe_runtime.cpp:432,443,452` 有运行期查询；不能判定为启动一次。写端成功路径可借用现有 JSON 字段的 UTF-8 字节，但来源还会生成 JSON。`H/follow-up/writer-active.txt` 11.613703 s、30 对、1.0009% 单核、p95/max 5.062000/5.108667 ms、两路 C++ new 最大 0/0；`writer-soak.txt` 89.605810 s 首尾 6.407 MiB。两者都是 2.5 Hz 历史夹具。当前共享区不是双缓冲，写端仍有锁，竞争、全链分配和增长均无生产结论。
- **§13.1–13.2**：`src/runtime/core_main.cpp:168-170,503-505` macOS Release 将最低级别限定为 Error、每秒上限 16；正常路径进入异步结构化日志，logger 缺失仍有直接 `os_log_error` 路径。`H/follow-up/logger-before.log`、`logger-after.log` 空闲唤醒 3.8737 → 0 次/s，约 10 ms 内各投 200 条 Info、Error，接受 200/200 → 0/16。`platform-log-baseline.log`、`platform-log-final.log` 三轮各 500 条生产者用时 29.301500/15.072666/11.748042 → 0.126459/0.071459/0.052125 ms。两组配置与测试目的不同，异步转发 500 条不能用来证明生产限流。
- **§13.3–14.3**：`src/platform/macos/backend_work_budget.hpp:32,64` 对已纳入的回调墙钟 >500 μs 或按整秒计的线程 CPU >50 ms 置位；`platform_host_macos.cpp:207-230` 在泵末一次关闭两项非必要工作。`D/release/extras.log` 隔离 1.268625 ms 触发，45.023 ms 不触发，另计 10.001 ms 触发。40000 次局部样本平均 289.875 ns，按 200/s 折算单核 0.00580%。这不覆盖总诊断、全进程 CPU、GPU、ANE、探针、真实新增帧时间或全链即时硬切。可见但非关键的窗口动画实测继续，不代替完整失焦行为。

## 历史实施计划

| 契约 | 改动或所需条件 |
| --- | --- |
| §1–2 读取与发布 | 在现有协议上分别测发布能力和按 400 ms 调度的可见延迟。生产读取需在有订阅且来源有效时，把已有变更通知合并给一个读者，缺通知时按 5 ms 截止时间等待。固定发布需由独立发布者处理。本轮测量同一可见通道上的两条时间要求。 |
| §3 CPU、唤醒与线程 | 合并装备和角色通道的心跳线程。使用可中断的绝对截止时间等待，映射都关闭时停止并回收线程。Core 需按服务启用状态停止维护任务，并用已有文件事件唤醒生命周期维护。全局线程及唤醒预算还需测量 Core、宿主和界面。 |
| §4、§11 内存与并发 | 装备和角色写端在打开通道时预留排序空间，直接借用已有 UTF-8 字节，使用固定长度状态缓冲。保持已有错误与发布语义。避免预写新映射的未用记录页。读取端需复用两块定长快照，通过原子索引交接，以及在启动或数据源换代时缓存解析结果。需要把游戏回调中的 JSON 构建移出数据热路径。 |
| §5–7 GPU、ANE 与宿主帧 | 帧预算需要把序列化和诊断 I/O 移出主回调，保留只能在主线程执行的已有操作。在相同场景采集空闲与活动的 Metal、ANE 和目标应用帧数据，并与未接入的运行作对照。 |
| §8、§10 启停与门控 | 测两路映射的打开、关闭、重新打开及心跳恢复。全局恢复门控需要读端传递功能可见性或调用意图，发布器据此启动、停止相应任务。 |
| §9、§12 UI 与负载 | 保持 Swift 消费协议，用已有写端测 2000 件 / 50 角色，校验顺序、截断和字段。静态、拖动、布局变化需要在 Swift 界面分别测帧，依据数据变化去重并按视图粒度更新，属于主项目边界。 |
| §13、§14 日志与预算降级 | 诊断需通过独立工作队列限频写错误。预算控制需共用 CPU 与帧时间计量，在过限时一次取消非必要任务，窗口焦点独立于任务配置。 |
| §15–16 协议和验收 | 验证 v1 偏移、奇偶 seq、旧映射失效、NaN 和 verified_mask。保存逐阶段命令、原始日志和 Instruments 采集结果。核心指标无法判定时保留“未测量”。 |

## 当前源代码与前提的偏差

- macOS Core 在默认构建中仍被排除。显式构建 `anomaly_core` 在本机完成链接，构建文件中仍有链接不完整的旧注释。[^core]
- Swift 的 `AutoAttachCoordinator` 仍在主进程启动。它由进程发现事件驱动，并调用已部署的命令行工具。当前 Swift 嵌入代理使用不同的对端检查，前提中引用的历史 fixture 不能代表安装状态。[^auto]
- Locate 的生产端实际位于主项目 `Sources/ShmBridge/locate_channel.c`，由 `AuroraDriveApp.swift` 写入。前提 §3 汇总的五条通道跨越两个生产边界。[^locate]
- 前提 §11.2 把“无 JSON”推广到所有发布路径。装备和角色写端当前直接接收 JSON，并在序列化时复制字符串。[^json]
- ESP 心跳由不同生产入口各自维护。前提 §8.4 的线程总数是估计，至少还需要核对插件监听和已加载插件各自的线程。[^threads]
- 前提 §13.1 的 Equip 读端缺字段清单有变化。当前 NextUI 读端已读取 UID、item_key、board_slot 和 shape_mask 等字段。[^equip]
- Swift 的位置读端随状态选用 250/500/1000 ms；装备、角色和 UI 共用一个 250/1000 ms 的定时器。变为不可见时并非全局停止。生产者无法从只读 v1 映射中得知窗口或功能的可见性。[^swift]
- **内联补丁（合规红线，本轮只记录未改动）。** `src/game/ue5/ue5_pak.cpp` 在 macOS 上对 pak 签名校验做了真正的可执行内存改写：`:1743` 定义 `const std::uint8_t jump{0xEB}`（ARM64 的 `JMP`），`:1759-1766` 用 `mach_vm_protect(..., VM_PROT_READ|VM_PROT_WRITE|VM_PROT_EXECUTE)` 把 `.text` 临时改成 RWX，`memcpy` 写入，随即恢复 `r-x` 并 `sys_icache_invalidate`，最后回读确认字节确为 `0xEB`。它把原校验跳转 `JZ(0x74)` 改成 `JMP(0xEB)`，即无条件跳过签名校验。这违反「接入回调仅 vtable、禁止 inline 改写」的项目红线。本轮未改动它，因为它可能承载 pak mod 的既有功能；需要单独决策是改为合规方案还是明确记录豁免。[^inline]

[^inline]: `src/game/ue5/ue5_pak.cpp:1743,1755-1780`。

[^core]: `cmake/anomaly_macos.cmake:1009-1019`，[基线构建日志](../.local/perf-contract/before-build.log)。
[^auto]: `../../Sources/AuroraDrive/App/AuroraDriveApp.swift`、`../../Sources/AuroraDrive/Core/AutoAttachCoordinator.swift`、`../../Sources/AuroraDrive/Core/PrivilegePill.swift`。
[^json]: `plugins/EquipmentManager/plugin.cpp:1572-1586,1632-1648`，详见基线分配计数。
[^threads]: `src/game/ue5/esp_writer.cpp:198-228`、`src/game/ue5/macos_memory_probe.cpp`、`src/plugin/plugin_manager.cpp:5304-5313`。
[^swift]: `../../Sources/NextUI/AnomalyRuntime.swift:49-106`、`../../Sources/NextUI/LocateChannel.swift:232-251`。

[^locate]: `../../Sources/ShmBridge/locate_channel.c:114,132`、`../../Sources/AuroraDrive/App/AuroraDriveApp.swift`。
[^equip]: `../../Sources/NextUI/AnomalyEquipChannel.swift:87-121,305-341`。

## 已实现

1. **编码阶段。** 装备和角色写端在开通道时预留排序空间，借用现有 JSON 字符串的 UTF-8 字节，直接在头部用定长缓冲格式化状态。独占新建映射仅初始化头部。修复发布过程中出错后留下奇数 `seq` 的问题。
2. **心跳阶段。** 两路通道共用一个 250 ms 心跳线程。调度按绝对截止时间推进，关闭最后一条通道立即唤醒、回收线程。关闭其中一路时另一路继续发心跳。线程启动失败时沿用更新回调中的心跳兜底。

v1 名称、总长、记录布局以及 750 ms 和 1250 ms 的读端新鲜度阈值沿用现有 ABI。业务快照节拍仍由现有生产调用点决定。限定成功序列化在协议容量内的预分配范围，超容量输入可能扩展排序空间，字段异常仍可能触发 JSON 异常分配。

代码见 [装备写端](../plugins/EquipmentManager/equip_shm_writer.hpp)、[角色写端](../plugins/EquipmentManager/char_shm_writer.hpp)、[心跳调度](../plugins/EquipmentManager/channel_heartbeat.hpp) 和 [发布辅助代码](../plugins/EquipmentManager/snapshot_channel_writer.hpp)。

## 历史测量条件

在 macOS 27.0.1 arm64 上，用 CLT clang 编译三个独立进程夹具。三版执行各自工作树状态下的生产写端头文件。现有夹具将 `shm_open` 和 `shm_unlink` 指向私有目录的普通文件，继续使用系统的 `ftruncate`、`mmap(MAP_SHARED)` 和只读映射。输入由夹具生成。每次活动发布使用 2000 件装备和 50 个角色，JSON 在计时及分配计数开始前构造。CPU 用进程 CPU 时间除以实际墙钟时长。唤醒为进程的 `TASK_POWER_INFO.task_interrupt_wakeups` 差值，包含夹具主线程的唤醒。C++ 分配为发布调用线程的 `operator new` 次数。RSS 与 footprint 分别保留，建链 resident pages 用 `mincore` 读取。[夹具源码](../.local/perf-contract/writer_bench.cpp) · [映射夹具](../.local/channel-perf.ZAIDK4Lc/fixture_maps.cpp)

首次历史会话的进程枚举和五个生产通道打开都被系统拒绝，另建私有 POSIX 测试通道也返回 `EPERM`。当时 AuroraDrive 和目标应用都未运行。本轮无目标应用的签名包已可实际采样，仍无目标应用内对照。表中的“夹具”数值仅描述隔离写端。[历史环境原始输出](../.local/perf-contract/environment.txt)

### 分阶段原始结果

| 测量 | 改前 | 编码阶段 | 心跳阶段与最终版 |
| --- | ---: | ---: | ---: |
| 12 s 空闲 CPU，单核占比 | 0.0545% | 0.0544% | 0.0098% |
| 空闲进程中断唤醒 | 231 / 12.005 s | 233 / 12.005 s | 49 / 12.005 s |
| 12 s 空闲进程线程，含夹具主线程 | 3 | 3 | 2 |
| 建链后驻留页，装备 / 角色，16 KiB 页 | 129 / 9 | 1 / 1 | 1 / 1 |
| 30 次活动发布，单核 CPU | 2.5219% | 1.7903% | 1.9365% |
| 30 次活动发布，成对写入 p95 | 15.079 ms | 11.358 ms | 11.895 ms |
| 每次发布最多 C++ 分配，装备 / 角色 | 18,002 / 52 | 0 / 0 | 0 / 0 |
| 120 Hz 夹具，480 次成对发布超过 8.333 ms 截止时间 | 7 | 23 | 7 |
| 90 s 运行窗口，footprint 首尾 | 6.438 / 6.516 MiB | 6.422 / 6.422 MiB | 6.453 / 6.453 MiB |
| 5 s 心跳测试，装备 / 角色所见最大年龄 | 105.191 / 104.992 ms | 107.049 / 105.059 ms | 251.200 / 251.106 ms |
| 5 s 心跳测试后关闭两路 | 161.505 ms | 169.618 ms | 4.772 ms |
| 非法输入后稳定序号 / 下一次空快照序号 | 5 / 7 | 4 / 6 | 4 / 6 |

### 阶段证据与复现

| 阶段 | 计时原始输出 | Instruments 诊断包 | 构建与版本 |
| --- | --- | --- | --- |
| 改前 | [空闲][bi] · [活动][ba] · [120 Hz][bc] · [90 s][bs] · [契约][bk] · [存活][bh] · [延迟][bl] | [Time Profiler](../.local/perf-contract/before-time.trace) · [Allocations](../.local/perf-contract/before-allocations.trace) · [Metal](../.local/perf-contract/before-metal.trace) | [构建](../.local/perf-contract/before-build.log) · [哈希](../.local/perf-contract/before-sha256.txt) |
| 编码 | [空闲](../.local/perf-contract/encoding-idle.txt) · [活动](../.local/perf-contract/encoding-active.txt) · [120 Hz](../.local/perf-contract/encoding-capacity.txt) · [90 s](../.local/perf-contract/encoding-soak.txt) · [契约](../.local/perf-contract/encoding-contract.txt) · [存活](../.local/perf-contract/encoding-liveness.txt) · [延迟](../.local/perf-contract/encoding-latency.txt) | [Time Profiler](../.local/perf-contract/encoding-time.trace) · [Allocations](../.local/perf-contract/encoding-allocations.trace) · [Metal](../.local/perf-contract/encoding-metal.trace) | [构建](../.local/perf-contract/encoding-build.log) · [哈希](../.local/perf-contract/encoding-sha256.txt) |
| 心跳与最终 | [空闲][fi] · [活动][fa] · [120 Hz][fc] · [90 s][fs] · [契约][fk] · [存活][fh] · [延迟][fl] | [Time Profiler](../.local/perf-contract/final-time.trace) · [Allocations](../.local/perf-contract/final-allocations.trace) · [Metal](../.local/perf-contract/final-metal.trace) | [构建](../.local/perf-contract/final-build.log) · [哈希](../.local/perf-contract/final-sha256.txt) |

首次三阶段九次 `xctrace record --no-prompt` 均因 `Error connecting to DTServiceHub` 返回 2。上表 trace 仅为失败诊断包，原始错误日志 [改前][xit-1]、[编码][xit-2]、[最终][xit-3] 及其余六份仍在[证据目录](../.local/perf-contract/)。**成功补录**：`H/follow-up/` 下每个 `before`、`encoding`、`final` 阶段的 `*-time.log`、`*-metal.log`、`*-allocations-debug.log` 均 exit 0，分别有同名 `.trace`。`*-allocations-signed.log` 是 exit 54 的另一批失败尝试。完整命令见各日志、`measure-writers.sh` 及 `capture-fixture-allocations.sh`；补录仅覆盖当时独立夹具，不替代本轮 Release。

从 `Anomaly/` 执行。改前和编码阶段夹具二进制已保存在证据目录，分别由当时工作树编译。在最终工作树上重编译使用 `final compile`。

```sh
cmake --build --preset macos-arm64 --target anomaly_core anomaly_builtin_equipment_manager --parallel 4
.local/perf-contract/run-fixture.sh final compile
repro=$(mktemp -d .local/perf-contract/repro.XXXXXX)
.local/perf-contract/measure.sh before "$repro"
.local/perf-contract/measure.sh encoding "$repro"
.local/perf-contract/measure.sh final "$repro"
.local/perf-contract/verify-interface.sh compile
.local/perf-contract/verify-interface.sh before
.local/perf-contract/verify-interface.sh final
.local/perf-contract/verify-lifecycle.sh
.local/perf-contract/inspect-environment.sh
git diff --check
```

[测量批次脚本](../.local/perf-contract/measure.sh) 顺序运行空闲、活动、容量、契约、存活、延迟和 90 s 窗口，然后使用 Time Profiler、Allocations 和 Metal System Trace 单独采集，各轮禁用提示。另以当前 Swift 源码重新构建消费端夹具，三阶段都读出 2000 件装备和 50 角色，验证可用和未知生命值的区别。最终设备归属测试 14 项通过，并验证并发开启、只关闭一路、双路关闭和进程退出。[Swift 改前][sb] · [Swift 编码][se] · [Swift 最终][sf] · [生命周期与归属][life]

### 本轮阶段与复现

`D/<阶段>/` 中 `time`、`metal`、`interaction` 和 `alloc` 各有同名 `.log` 和采集时产生的 `.trace`；只有成功导出的 `*-toc.xml` 和原始载荷作为有效 trace。计时见 `timing-stderr.txt` 及 `stats.log`。原始输出含起始日期、命令行和退出码。三次失败的原始诊断包和每次重试均保留，不替换、不补写成功码。

| UI 阶段 | Time Profiler | 空闲 Metal | Allocations | 内置计时与补充 |
| --- | --- | --- | --- | --- |
| 改前 | `before2` 19，`before3` 0 | `before2` 0 | `before2` 137 | `before2`，交互 `before3` 0 |
| 编码：异步权限 | `permission` 0 | `permission` 0 | `permission` 2，附加失败 | `permission` |
| 去除常驻光带实验 | `final` 0 | `final` 0 | `final` 142 | `final`，交互 0，部分窗口未覆盖 |
| 恢复原生节奏 | `delivery` 0 | `delivery` 0 | `delivery` 142 | `delivery`，交互保存后导出 137 |
| 待机档位 | `release` 0 | `release` 0 | `release` 142 | `release`，交互 142；`supplement.log` 用 `--launch` 遇同名包歧义返回 20 |
| 待机回调合并 | `shared` 0 | `shared` 0 | `shared` 142 | `confirm` 0，交互 `shared` 142，边界完整 |
| OCR 按需 | `lazy` 0 | `lazy` 0 | `lazy` 142 | `lazy` 0，`screen2/4/5` |
| 空态去重 | `quiet` 0 | `quiet` 0 | `quiet` 142 | `quiet` 0，`screen6/7` |
| 全遮挡暂停 | `cover` 0 | `cover` 0 | `cover` 142，独立同字节启动 142 | `cover` 0，`screen8` 0 |

最新 [Time Profiler](../.local/perf-contract/dec12-ui/cover/time.trace)、[Metal System Trace](../.local/perf-contract/dec12-ui/cover/metal.trace)、[逐次内置计时](../.local/perf-contract/dec12-ui/cover/timing-stderr.txt)；[Allocations 附加](../.local/perf-contract/dec12-ui/cover/alloc.log) 55 s 超时、[同字节可执行文件启动](../.local/perf-contract/dec12-ui/cover/alloc-binary.log) 已排除同名歧义，但 60 s 超时。`cmp`、哈希和 UUID 一致，后者没有 app 包上下文。两次均无有效分配数据。批处理 `verify.log`、`follow.log` 会继续收集失败项之后的证据，外层 0 不是所有子项成功，必须核对每条 `failed` 及各操作各自的 `exit=`。

仅在 `.local` 的私有映射 SwiftUI 面板另用历史夹具的调试签名，未改应用签名。`D/cover/panel-alloc{,2,3}.trace` 均为 exit 2 诊断包。[初次启动](../.local/perf-contract/dec12-ui/cover/panel-profile.log) 与 [延时版启动](../.local/perf-contract/dec12-ui/cover/panel-profile3.log) 均报告进程已退出；[延时版附加](../.local/perf-contract/dec12-ui/cover/panel-profile2.log) 报告无法定位 `libsystem_pthread.dylib` 中的 `_pthread_self`。第二次面板和写端退出都是 0，实际渲染 2000/50，`panels.tr7hlg/{inventory,party}.png` 与未插桩面板的两张图分别字节一致。无法由此判断正式包超时的原因，也不能证明没有堆分配。

附加 Allocations 在 55 s 内未完成，最终交互 Metal 在 70 s 截止时尚在保存（均为采集器超时 142，并非应用崩溃）。`D/shared/display-check.log` 另查已成功的 8 s Metal，`ca-client-present-request` 和 `ca-client-presented-handler` 皆无行，`display-surface-swap` 有 608 行但无 PID，无法归属应用。没有将空表当作零使用率。上述以外中间阶段只有当前留存的定量结果，不宣称各自齐备三模板。

以下从 `Anomaly/` 执行。原目录有禁止覆盖检查，复现请用新标识；历史版本仅在原二进制/源清单匹配时复现，不能用当前源码冒充。无目标且无其他 AuroraDrive 时逐条执行，运行包在 `.local`。采集脚本使用 `--no-prompt`；遇到进程保护、工具超时或权限不足即记录失败。`measure-ui.sh` 在首次复测后增加 3 s 退出等待；实际补采入口是 `confirm.sh`。其中旧版对照、独立写端和末版窗口不能同时运行。

```sh
D=.local/perf-contract/dec12-ui
H=.local/perf-contract
CMAKE_BUILD_PARALLEL_LEVEL=4 cmake --build --preset macos-arm64
CMAKE_BUILD_PARALLEL_LEVEL=4 cmake --build --preset macos-arm64 --target anomaly_core anomaly_builtin_equipment_manager
bash "$D/run.sh" intake setup
bash "$D/original.sh" first
bash "$D/run.sh" final series checks repeat phase render
bash "$D/run.sh" release series checks render
ruby "$D/stats.rb" "$D/release"
bash "$D/enginecheck.sh" release
bash "$D/extras.sh" release
bash "$D/supplement.sh" release
xcrun swift "$D/align.swift" "$PWD/$D/proc"
bash "$D/shared-driver.sh" driver2
bash "$D/run.sh" shared series swift preview package audit
bash "$D/measure-ui.sh" shared
bash "$D/confirm.sh" confirm
bash "$D/display-check.sh" shared
python3 "$D/analyze.py" shared
```

历史写端完整命令另见 `H/follow-up/{measure-writers.sh,capture-fixture-allocations.sh,run-capacity.sh,run-logger-perf.sh,run-platform-log.sh}`。其他 UI 阶段每项命令见 `D/<阶段>/<操作>.log`。窗口观测程序源码 `H/follow-up/window-probe.swift`、`D/interaction.swift`；流光原始位置逐点在 `D/first/original.log`、`D/confirm/motion.log`。逐目标表绝对路径只引用本机存在的证据；缺测时指向失败记录、条件记录或能解释缺口的源码，并非成功测量。

**后续命令**：从 `Anomaly/` 下 `cd .local/perf-contract/dec12-ui`。这是实际执行次序的展开，历史采样保持原名；重新执行应换新的阶段名和窗口输出目录，已有目录拒绝覆盖。`visible.sh` 仅在无人操作、专用本地窗口、已有预检许可时测试，设置 `TEST_OWN_DRAG` 才发送拖动。`quiet` 是中间版本，不能从当前 `cover` 源码复建其身份。

```sh
bash ocr.sh cover
bash run.sh cover series swift preview package audit idle
xcrun swiftc -O -parse-as-library windowframes.swift -o windowframes
bash recheck.sh cover
sleep 4
env TEST_OWN_DRAG=1 AURORA_UI_TIMING=1 bash visible.sh cover screen8
ruby windowstats.rb screen8
ruby verify-drag.rb screen8
bash motion.sh cover
bash run.sh cover series timing stats cold time metal export alloc
bash run.sh cover series checks render
bash reconnect.sh cover
bash shared-driver.sh cover
bash enginecheck.sh cover
bash idlemodel.sh cover
bash extras.sh cover
ruby stats.rb cover
python3 analyze.py cover
ruby metrics.rb quiet cover
bash allocations.sh cover
bash run.sh cover series repeat phase
ruby misses.rb cover
bash empty.sh minimal-direct direct
bash run.sh quiet series timing stats cold time metal export alloc
python3 analyze.py quiet
bash panel-profile.sh
bash profile-panel2.sh
bash panel-profile.sh 3
ruby validate-report.rb
bash verify-delivery.sh
```

`D/verify.sh`、`D/follow.sh` 为采集批次入口；`reconnect.sh` 已按 `.unavailable` 首状态重测，首次失败和修正后日志均保留。`D/cover/verify.log` 在续测前保存了首轮 480 对的汇总；现在 `stats.rb` 会优先读取五轮，单轮原数据仍是 `capacity.csv`。`D/cover/sources.sha256` 在项目根用 `shasum -a 256 -c Anomaly/.local/perf-contract/dec12-ui/cover/sources.sha256` 复核。所有测试、脚本及输出位于 `.local`；没有提交。

## 逐目标结果

**61 项：11 通过，47 未通过，3 项记录，不考核，0 书面豁免。** §15 只判两端协议与字段合同，§16.3 只判是否有擅自豁免。实测样本不替代无证据的生产链。

| 目标 | 验收值 | 改前 | 改后 | 判定 | 证据路径 |
| --- | --- | --- | --- | --- | --- |
| 1.1 单次采样至写完 | 5 ms 级，报 ≤5 ms 比例 | 全链 NaN，写端 p95 15.079 ms | 全链 NaN，5 Hz 预建 JSON 双写 148/150 ≤5 ms，最大 5.630 ms | 未通过 | [perf-contract/before-active.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-active.txt) · [cover/phase.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/phase.log) · [cover/phase.csv](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/phase.csv) |
| 1.2 读取方式 | 事件主导，5 ms 兜底 | NaN | 生产事件覆盖率 NaN，无统一 5 ms 兜底 | 未通过 | [EquipmentManager/plugin.cpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/plugin.cpp) · [EquipmentManager/channel_heartbeat.hpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/channel_heartbeat.hpp) |
| 1.3 变化到共享字节 | 5 ms 级，独立于可见 | NaN，旧可见 403.844 ms 不适用 | 生产 NaN，模拟变化 5/150 ≤5 ms，最大 213.488 ms；计划点前 1/146 | 未通过 | [perf-contract/before-latency.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-latency.txt) · [cover/phase.csv](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/phase.csv) · [cover/phase.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/phase.log) · [cover/misses.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/misses.txt) |
| 1.4 阻塞等待 | 零自旋 | 心跳 sleep_for，生产全程 NaN | 心跳 wait_until，全读链自旋次数 NaN | 未通过 | [EquipmentManager/channel_heartbeat.hpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/channel_heartbeat.hpp) · [cover/checks.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/checks.log) |
| 2.1 发布能力 | 120 Hz，480 对超 8.333 ms 为 0 | 7/480，历史续测 65/2400 | 独立写端 63/2400 超期；历史 14/2400；生产 NaN | 未通过 | [perf-contract/before-capacity.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-capacity.txt) · [follow-up/capacity-continued-summary.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/follow-up/capacity-continued-summary.txt) · [final/analysis.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/final/analysis.txt) · [cover/capacity.csv](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/capacity.csv) · [release/capacity-summary.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/release/capacity-summary.txt) · [cover/repeat.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/repeat.log) · [cover/misses.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/misses.txt) · [cover/verify.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/verify.log) · [本次复测](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec13-ui/capacity-summary.txt) |
| 2.2 发布与读者可见 | 5 Hz，每 200 ms，计入相位及读回 | 旧 2.5 Hz 可见 403.844 ms | 调度回调 4.997306 Hz，p50 200.004646 ms；真实可见 NaN，历史夹具读回最大 213.562 ms | 未通过 | [perf-contract/before-latency.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-latency.txt) · [EquipmentManager/channel_heartbeat.hpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/channel_heartbeat.hpp) · [EquipmentManager/plugin.cpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/plugin.cpp) · [cover/phase.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/phase.log) · [cover/phase.csv](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/phase.csv) · [cover/misses.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/misses.txt) · [本次复测](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec13-ui/cadence-after.csv) |
| 2.3 发布抖动 | 有界、无漏发和累计漂移 | 旧夹具启动最大迟到 13.699 ms | 独立调度间隔 195.254875–204.717292 ms，40 间隔推算漏槽 0，首末相位差 +4.312500 ms；生产 NaN | 未通过 | [perf-contract/before-soak.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-soak.txt) · [cover/phase.csv](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/phase.csv) · [cover/phase.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/phase.log) · [本次复测](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec13-ui/cadence-summary.txt) |
| 3.1 无目标 CPU | 两进程合计 ≤5% 单核 | 20.7284% | 2.4469/2.3067/1.9660%，平均 2.2399% | 记录，不考核 | [before2/metrics.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/before2/metrics.txt) · [cover/metrics.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metrics.txt) · [cover/metrics2.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metrics2.txt) · [cover/metrics3.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metrics3.txt) · [cover/summary.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/summary.txt) |
| 3.2 活动 CPU | 合计 <5% 单核 | 生产 NaN，写端 2.5219% | 生产 NaN，历史 2.5 Hz 续测写端 1.0009% | 记录，不考核 | [perf-contract/before-active.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-active.txt) · [follow-up/writer-active.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/follow-up/writer-active.txt) · [cover/idle.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/idle.log) |
| 3.3 无目标唤醒 | 两进程合计 ≤10 次/s | 109.7821 次/s | 8.3986/7.8320/7.6987 次/s，合计 718 次 / 90.015193 s | 通过 | [before2/metrics.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/before2/metrics.txt) · [cover/metrics.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metrics.txt) · [cover/metrics2.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metrics2.txt) · [cover/metrics3.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metrics3.txt) · [cover/summary.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/summary.txt) |
| 3.4 无目标线程 | 两进程合计 ≤5 | 18 | 12/12/12，三窗末端 UI 8 + 引擎 4 | 记录，不考核 | [before2/metrics.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/before2/metrics.txt) · [cover/metrics.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metrics.txt) · [cover/metrics2.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metrics2.txt) · [cover/metrics3.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metrics3.txt) · [cover/ui.sample](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/ui.sample) · [cover/engine.sample](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/engine.sample) · [minimal-direct/metrics1.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/minimal-direct/metrics1.txt) · [minimal-direct/metrics2.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/minimal-direct/metrics2.txt) |
| 4.1 总内存 | ≤100 MB | 空闲末端 64.5712 MB，活动 NaN | 待机末端 58.3288/58.8040/54.5933 MB，活动及宿主增量 NaN | 未通过 | [before2/metrics.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/before2/metrics.txt) · [cover/metrics.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metrics.txt) · [cover/render.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/render.log) |
| 4.2 增长 | 稳态零增长 | 90 s 写端 +0.078 MiB | 写端历史差 0.000 MiB；本次同进程相邻窗末端 58.8040 → 54.5933 MB，生产稳态 NaN | 未通过 | [perf-contract/before-soak.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-soak.txt) · [follow-up/writer-soak.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/follow-up/writer-soak.txt) · [cover/metrics2.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metrics2.txt) · [cover/metrics3.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metrics3.txt) |
| 4.3 热循环堆分配 | 每轮 0 | 双写 new 最大 18002/52 | 写端 new 0/0，上游、malloc 及生产全链 NaN | 未通过 | [perf-contract/before-active.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-active.txt) · [follow-up/writer-active.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/follow-up/writer-active.txt) · [cover/alloc.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/alloc.log) · [cover/alloc-binary.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/alloc-binary.log) |
| 4.4 分配策略 | 预分配或池化，禁止逐帧分配 | 双写临时缓冲 | 写端复用排序空间，来源构造分配 NaN | 未通过 | [EquipmentManager/snapshot_channel_writer.hpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/snapshot_channel_writer.hpp) · [EquipmentManager/equip_shm_writer.hpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/equip_shm_writer.hpp) · [EquipmentManager/plugin.cpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/plugin.cpp) |
| 5.1 空闲 GPU | <1% | 应用 NaN | 应用 NaN；系统活动区间并集 6.5287% 不能代替 | 未通过 | [before2/metal.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/before2/metal.log) · [cover/metal.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metal.log) · [cover/analysis.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/analysis.txt) |
| 5.2 活动 GPU | <10% | NaN | NaN，无生产活动样本 | 未通过 | [cover/idle.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/idle.log) · [cover/metal.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metal.log) |
| 5.3 GPU 争用 | 无 | NaN | NaN，无宿主同场景对照 | 未通过 | [cover/idle.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/idle.log) · [cover/analysis.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/analysis.txt) |
| 6.1 空闲 ANE | <1% | NaN | 应用 NaN；两进程 ANE 服务线程未再采到，不能推断利用率为 0 | 未通过 | [cover/ui.sample](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/ui.sample) · [cover/engine.sample](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/engine.sample) · [cover/time-toc.xml](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/time-toc.xml) |
| 6.2 活动 ANE | <10% | NaN | NaN，无可归属活动计数 | 未通过 | [cover/idle.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/idle.log) · [cover/metal-toc.xml](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metal-toc.xml) |
| 6.3 ANE 预算 | 与 CPU、GPU、内存同账 | NaN | NaN，局部预算无 ANE 计数 | 未通过 | [macos/backend_work_budget.hpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/src/platform/macos/backend_work_budget.hpp) · [cover/extras.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/extras.log) |
| 7.1 宿主新增帧时间 | <0.5 ms | NaN | NaN，无宿主前后帧样本 | 未通过 | [cover/idle.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/idle.log) · [cover/metal.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metal.log) |
| 7.2 宿主掉帧 | 0 | NaN | NaN，缺配对帧序列 | 未通过 | [cover/idle.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/idle.log) · [cover/analysis.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/analysis.txt) |
| 7.3 热回调 | <0.1 ms；尽量避免热回调 | NaN | NaN，预算门限不是回调实测 | 未通过 | [cover/idle.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/idle.log) · [macos/backend_work_budget.hpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/src/platform/macos/backend_work_budget.hpp) |
| 7.4 接入约束 | 仅 vtable，无 inline 改写 | NaN | NaN，未进行宿主接入核验 | 未通过 | [docs/macos-perf-handoff.md](/Users/dupi/Desktop/自动驾驶系统/Anomaly/docs/macos-perf-handoff.md) · [cover/idle.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/idle.log) |
| 8.1 冷启动到交互 | ≤100 ms | 首上屏 1071.006、AX 3167.618 ms | 同一签名包三次独立启动，首上屏 484.923 / 309.336 / 319.765 ms，首 AX 572.151 / 459.748 / 392.622 ms | 未通过 | [before2/cold.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/before2/cold.log) · [cover/cold.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/cold.log) · [三次复测命令和原始输出](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec13-ui/cold.rmuKTu) |
| 8.2 模块切换 | 停旧起新合计 ≤100 ms | 完整 NaN，双路关闭 161.505 ms | 完整 NaN，隔离双路关闭 1.163 ms，不含新模块就绪 | 未通过 | [perf-contract/before-liveness.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-liveness.txt) · [cover/checks.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/checks.log) |
| 8.3 空闲恢复 | ≤100 ms | NaN | 生产 NaN；调度请求首 tick 69.927 ms，不等于业务恢复 | 未通过 | [cover/enginecheck.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/enginecheck.log) · [cover/driver.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/driver.log) · [cover/extras.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/extras.log) |
| 9.1 静态 UI | 可降至 1 fps | 同一地图静止 4.005 s 内完成 228 帧，内容变化 0 | 无输入首页保留流光 41.9579 fps；静止地图 4.005 s 无新帧，429 个 idle 回执 | 通过 | [before3/bounds.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/before3/bounds.txt) · [screen7/windows.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen7/windows.txt) · [screen8/windows.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/windows.txt) · [screen8/frames.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/frames.log) |
| 9.2 连续拖动 | ≥24 fps | 鼠标 0 pt，fps NaN | 地图 X 实变 365.7，4.003707 s 内 223 个变化帧，55.6984 fps | 通过 | [before3/bounds.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/before3/bounds.txt) · [screen8/frames.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/frames.log) · [screen8/drag-check.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/drag-check.txt) · [screen8/test.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/test.log) · [verify-drag.rb](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/verify-drag.rb) |
| 9.3 大幅布局 | ≥30 fps | AX 宽变 192 pt，fps NaN | 240/240 受理，宽 960–1200 pt，182 个尺寸和内容均变的帧，45.4930 fps | 通过 | [before3/bounds.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/before3/bounds.txt) · [screen8/windows.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/windows.txt) · [screen8/frames.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/frames.log) · [windowstats.rb](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/windowstats.rb) |
| 9.4 刷新触发 | 按变化，不做无效重绘 | 99 次首页刷新，重绘 NaN | 空状态通知 6 → 0，盖住首页时 Hub 回调 8 → 0；全树无效重绘 NaN | 未通过 | [before2/stats.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/before2/stats.log) · [cover/stats.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/stats.log) · [NextUI/NextHubView.swift](/Users/dupi/Desktop/自动驾驶系统/Sources/NextUI/NextHubView.swift) · [idlebaseline/idlemodel.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/idlebaseline/idlemodel.log) · [cover/idlemodel.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/idlemodel.log) · [screen7/stderr.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen7/stderr.log) · [screen8/stderr.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/stderr.log) |
| 10.1 不可见、未调用 | 无轮询、定时器及线程 | 双路关闭后心跳 0，整机 NaN | 全覆盖时首页刷新、权限回调、光带均 0；共享计时器仍在，全局 NaN | 未通过 | [cover/motion.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/motion.log) · [cover/extras.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/extras.log) · [cover/source-scan.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/source-scan.txt) · [screen8/windows.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/windows.txt) |
| 10.2 停用功能 | 保留且可再启用 | 重开夹具总 3 线程 | 重开夹具 2 线程，实测重连两次、首页恢复；全局门控 NaN | 未通过 | [perf-contract/before-liveness.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-liveness.txt) · [cover/checks.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/checks.log) · [cover/extras.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/extras.log) · [cover/reconnect2.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/reconnect2.log) · [cover/motion.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/motion.log) |
| 10.3 切回恢复 | ≤100 ms | NaN | 关闭地图到首个首页回调 4.169 ms、首个内容变化 40.945 ms；完整恢复 NaN | 未通过 | [cover/motion.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/motion.log) · [dec12-ui/glow.swift](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/glow.swift) · [screen8/windows.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/windows.txt) · [screen8/frames.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/frames.log) |
| 11.1 线程分工 | 读写各 1，其余复用主回调 | 心跳 2，生产分工 NaN | 合并心跳 1，全生产读写线程数 NaN | 未通过 | [perf-contract/before-liveness.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-liveness.txt) · [EquipmentManager/channel_heartbeat.hpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/channel_heartbeat.hpp) · [cover/checks.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/checks.log) |
| 11.2 同步 | 共享双缓冲与原子交换 | v1 原位写 | 仍为 v1 原位 seq，进程内交接不算共享双槽 | 未通过 | [EquipmentManager/snapshot_channel_writer.hpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/snapshot_channel_writer.hpp) · [EquipmentManager/equip_shm_writer.hpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/equip_shm_writer.hpp) · [NextUI/AnomalyShm.swift](/Users/dupi/Desktop/自动驾驶系统/Sources/NextUI/AnomalyShm.swift) |
| 11.3 热路径锁 | 零竞争 | NaN | 写端仍有锁，生产争用次数 NaN | 未通过 | [EquipmentManager/equip_shm_writer.hpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/equip_shm_writer.hpp) · [EquipmentManager/channel_heartbeat.hpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/channel_heartbeat.hpp) |
| 11.4 反射 | 启动一次并缓存，运行时 0 | NaN | 仍有运行期查询路径，实际次数 NaN | 未通过 | [macos/memory_probe_runtime.cpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/src/platform/macos/memory_probe_runtime.cpp) · [cover/idle.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/idle.log) |
| 11.5 UTF-8 | 热路径零 std::string 构造 | 写端字段和状态字符串复制 | 写端借用字节、定长缓冲；全链构造次数 NaN | 未通过 | [perf-contract/before-active.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-active.txt) · [follow-up/writer-active.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/follow-up/writer-active.txt) · [EquipmentManager/snapshot_channel_writer.hpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/snapshot_channel_writer.hpp) |
| 11.6 JSON | 移出热路径或只复用预分配缓冲 | 回调构造快照 | 仍有回调组装 JSON，生产分配 NaN | 未通过 | [EquipmentManager/plugin.cpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/plugin.cpp) · [follow-up/writer-active.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/follow-up/writer-active.txt) |
| 12.1 UI 框架 | 原生 SwiftUI | SwiftUI | SwiftUI 控件，光带使用系统合成层 | 通过 | [NextUI/NextHubView.swift](/Users/dupi/Desktop/自动驾驶系统/Sources/NextUI/NextHubView.swift) · [NextUI/NextComponents.swift](/Users/dupi/Desktop/自动驾驶系统/Sources/NextUI/NextComponents.swift) · [cover/ui.sample](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/ui.sample) |
| 12.2 视图粒度 | 只重绘变化部分 | NaN | 空状态同值通知 6 → 0，静止地图完整帧 228 → 0；全视图统计 NaN | 未通过 | [NextUI/NextHubView.swift](/Users/dupi/Desktop/自动驾驶系统/Sources/NextUI/NextHubView.swift) · [cover/stats.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/stats.log) · [cover/time.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/time.log) · [idlebaseline/idlemodel.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/idlebaseline/idlemodel.log) · [cover/idlemodel.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/idlemodel.log) · [screen7/windows.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen7/windows.txt) · [screen8/windows.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/windows.txt) |
| 12.3 长列表 | 115 件 / 2033 行，无虚拟化硬要求 | NaN | 隔离面板已显示 2000 件，生产 2033 行实测 NaN | 未通过 | [cover/render.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/render.log) · [cover/inventory.png](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/inventory.png) |
| 12.4 流光 | 保留旧版独立周期，隐藏停 | 旧组件周期 6.021/9.209/5.942 s | 三卡 6.535/9.266/5.899 s，遮挡 0，返回 5，周期相位保留 | 通过 | [first/original.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/first/original.log) · [cover/motion.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/motion.log) · [cover/stats.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/stats.log) · [NextUI/NextComponents.swift](/Users/dupi/Desktop/自动驾驶系统/Sources/NextUI/NextComponents.swift) · [screen8/stderr.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/stderr.log) |
| 12.5 首屏 | 自适应 | NaN | 880×729 至 1200×800 四档各 68 个带标签子元素，关键缺失、越界、相交均 0 | 通过 | [screen8/windows.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/windows.txt) · [screen8/minimum.png](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/minimum.png) · [screen8/normal.png](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/normal.png) · [screen8/frames.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/screen8/frames.log) |
| 12.6 设计负载 | 2000 装备 / 50 角色实际界面 | 仅解码 2000/50 | 隔离 2000/50，实际面板首布局至提交 128.898/43.257 ms；宿主生产链 NaN | 未通过 | [perf-contract/before-swift-interface.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-swift-interface.txt) · [cover/render.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/render.log) · [cover/inventory.png](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/inventory.png) · [cover/party.png](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/party.png) · [cover/reconnect2.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/reconnect2.log) |
| 13.1 日志 I/O | 全链异步 | 500 条同步，首轮 29.3015 ms | 500 条异步，首轮 0.126459 ms，缺 logger 仍直接记录；全链 NaN | 未通过 | [follow-up/platform-log-baseline.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/follow-up/platform-log-baseline.log) · [follow-up/platform-log-final.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/follow-up/platform-log-final.log) · [macos/platform_host_macos.cpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/src/platform/macos/platform_host_macos.cpp) |
| 13.2 生产日志 | 仅错误级且限流 | 突发接受 info/error 200/200 | 隔离测试 0/16，生产全路径限流 NaN | 未通过 | [follow-up/logger-before.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/follow-up/logger-before.log) · [follow-up/logger-after.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/follow-up/logger-after.log) · [runtime/core_main.cpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/src/runtime/core_main.cpp) |
| 13.3 诊断 | 常开 <0.1% 单核 | NaN | 局部计时 260.850 ns/次，估算 0.00522%，生产总开销 NaN | 未通过 | [cover/extras.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/extras.log) · [follow-up/budget-perf.cpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/follow-up/budget-perf.cpp) |
| 13.4 探针 | 不占帧预算 | NaN | 无宿主帧对照，实际增量 NaN | 未通过 | [cover/idle.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/idle.log) · [macos/platform_host_macos.cpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/src/platform/macos/platform_host_macos.cpp) |
| 14.1 预算触发 | CPU >5% 或新增帧 >0.5 ms 立即关闭非必要功能 | NaN | 局部回调 1.269 ms 触发、CPU 45.012+10.003 ms 触发，全局响应 NaN | 未通过 | [macos/backend_work_budget.hpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/src/platform/macos/backend_work_budget.hpp) · [cover/extras.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/extras.log) · [macos/platform_host_macos.cpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/src/platform/macos/platform_host_macos.cpp) |
| 14.2 降级行为 | 立即硬切 | NaN | 局部泵末停两项，生产全链硬切耗时 NaN | 未通过 | [macos/platform_host_macos.cpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/src/platform/macos/platform_host_macos.cpp) · [cover/extras.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/extras.log) |
| 14.3 窗口失焦 | 行为不变 | NaN | 可见非关键窗仍有 5 层，完整行为 NaN | 未通过 | [cover/motion.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/motion.log) · [cover/idle.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/idle.log) |
| 15.1 协议布局 | 两端同步 | v1 | v1 布局未变，两端同读写 2000/50 | 通过 | [perf-contract/before-swift-interface.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-swift-interface.txt) · [cover/checks.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/checks.log) · [NextUI/AnomalyShm.swift](/Users/dupi/Desktop/自动驾驶系统/Sources/NextUI/AnomalyShm.swift) · [cover/reconnect2.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/reconnect2.log) |
| 15.2 新布局文档 | 有变更时记录 | v1 | 保留 v1，无新布局 | 通过 | [perf-contract/before-contract.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-contract.txt) · [cover/checks.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/checks.log) · [EquipmentManager/snapshot_channel_writer.hpp](/Users/dupi/Desktop/自动驾驶系统/Anomaly/plugins/EquipmentManager/snapshot_channel_writer.hpp) |
| 15.3 字段不变量 | NaN 未知、verified_mask 如实、不伪造 | 字段契约通过，错误后 seq 5 | 接口未知 hp=nil，已验证 102，错误后 seq 4，空快照 6 | 通过 | [perf-contract/before-contract.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-contract.txt) · [cover/checks.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/checks.log) · [perf-contract/swift_interface.swift](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/swift_interface.swift) |
| 16.1 阶段证据 | 各阶段数字、Instruments、复现 | 历史 9 次失败，后有补录 | 本轮完整三模板证据仍缺，逐阶段见正文 | 未通过 | [perf-contract/before-instruments-time.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/before-instruments-time.txt) · [follow-up/final-allocations-debug.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/follow-up/final-allocations-debug.log) · [cover/alloc.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/alloc.log) · [dec12-ui/run.sh](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/run.sh) · [cover/verify.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/verify.log) · [cover/follow.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/follow.log) · [cover/swift.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/swift.log) · [cover/package.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/package.log) |
| 16.2 测量方法 | Time Profiler、Allocations、Metal、内置计时 | 历史夹具补录成功，应用 Allocations 失败 | 最终包 Time、Metal、计时成功；Allocations 附加和同字节启动均超时，分配 NaN | 未通过 | [before2/alloc.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/before2/alloc.log) · [cover/time.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/time.log) · [cover/metal.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metal.log) · [cover/alloc.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/alloc.log) · [cover/stats.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/stats.log) · [cover/alloc-binary.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/alloc-binary.log) · [cover/analysis.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/analysis.txt) |
| 16.3 单项豁免 | 仅书面许可 | 无 | 0 项豁免，缺证据均未通过 | 通过 | [docs/macos-perf-handoff.md](/Users/dupi/Desktop/自动驾驶系统/Anomaly/docs/macos-perf-handoff.md) · [docs/macos-perf-contract.md](/Users/dupi/Desktop/自动驾驶系统/Anomaly/docs/macos-perf-contract.md) |
| 16.4 交付门槛 | 核心全达标或书面豁免 | 活动 CPU、内存、帧时间 NaN | 活动与宿主证据仍缺，线程超标，无豁免 | 未通过 | [cover/metrics.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/metrics.txt) · [cover/alloc.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/alloc.log) · [cover/idle.log](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/idle.log) · [cover/analysis.txt](/Users/dupi/Desktop/自动驾驶系统/Anomaly/.local/perf-contract/dec12-ui/cover/analysis.txt) |

## 历史未达成原因（原文，非现行判定）

- **同一通道的 5 ms 延迟与 2.5 Hz 实际发布相冲突。** 每 400 ms 只有一次提交机会。数据在上一次提交后约 1.26 ms 变化时，即使读取和写入耗时为零，也需等待约 398.74 ms 才遇到下一个提交，测得最终等待 403.558 ms，到共享字节可见 403.592 ms。样本还覆盖周期内 5、30、100、200、395 ms 的事件。真实端到端未测量，实验展示的是固定发布节拍本身的下界。[改前][bl] · [最终][fl]
- **120 Hz 容量还有超期。** 最终 480 次中 7 次超过 8.333 ms 的相应截止点。双路调用 p95 为 6.652 ms，最大 9.822 ms，最大调度迟到 2.362 ms。数据未定位其中每次超期来自哪段调度或写入开销。[改前][bc] · [最终][fc]
- **心跳年龄上升。** 5 s 夹具最大心跳年龄由约 105 ms 变为约 251 ms，仍低于 v1 的 750 ms stale 阈值。真实目标应用满负载时的心跳年龄未测量。[改前][bh] · [最终][fh]
- **无目标时整机卡顿的根因未验证。** 正常 UI 的代码在发现目标进程后才请求加载生产模块。当前给出的优化只在装备、角色写端加载并打开通道后生效。缺少现场进程和 Instruments、GPU/ANE、宿主帧采样，因此核心门槛仍缺证据。Swift 读端的定时器和界面帧率属于原请求排除的主项目。[环境][env] · [App 启动入口](../../Sources/AuroraDrive/App/AuroraDriveApp.swift#L270) · [阶段证据](#阶段证据与复现)

[bi]: ../.local/perf-contract/before-idle.txt
[ba]: ../.local/perf-contract/before-active.txt
[bc]: ../.local/perf-contract/before-capacity.txt
[bs]: ../.local/perf-contract/before-soak.txt
[bk]: ../.local/perf-contract/before-contract.txt
[bh]: ../.local/perf-contract/before-liveness.txt
[bl]: ../.local/perf-contract/before-latency.txt
[fi]: ../.local/perf-contract/final-idle.txt
[fa]: ../.local/perf-contract/final-active.txt
[fc]: ../.local/perf-contract/final-capacity.txt
[fs]: ../.local/perf-contract/final-soak.txt
[fk]: ../.local/perf-contract/final-contract.txt
[fh]: ../.local/perf-contract/final-liveness.txt
[fl]: ../.local/perf-contract/final-latency.txt
[sb]: ../.local/perf-contract/before-swift-interface.txt
[se]: ../.local/perf-contract/encoding-swift-interface.txt
[sf]: ../.local/perf-contract/final-swift-interface.txt
[life]: ../.local/perf-contract/final-lifecycle.txt
[env]: ../.local/perf-contract/environment.txt
[xit-1]: ../.local/perf-contract/before-instruments-time.txt
[xit-2]: ../.local/perf-contract/encoding-instruments-time.txt
[xit-3]: ../.local/perf-contract/final-instruments-time.txt
[xmetal]: ../.local/perf-contract/final-instruments-metal.txt
[scheduler]: ../plugins/EquipmentManager/channel_heartbeat.hpp
[uicons]: ../../Sources/NextUI/AnomalyRuntime.swift
