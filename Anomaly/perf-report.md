# Anomaly macOS arm64 性能实测报告

测量时间：2026-11-29（Asia/Shanghai）。源码基点 `4a84e45`，目标 PID **89900**。用户确认与历史基线相同场景、角色静止。全程只使用现有目标进程，没有启动、重启或关闭目标，没有 sudo、联网、修改游戏内存或代码段。

## 结论摘要

已交付三项有前后实测的优化：去掉重复区域查询、缓存位置属性偏移、复用扫描缓冲并缓存类型解析。**整体验收尚未全部通过**，下表保留未达标项；没有将估计收益列为成果。

| 指标 | 本次 Before | After | 判定 |
| --- | --- | --- | --- |
| 通道 60s ×3 中位数 | 2.1166 Hz（历史 1.867） | 4.9992 Hz | 三窗均≥4.8Hz；严格中位数≥5.0Hz未通过 |
| 扫描 + collect p95 | 599.713ms，124 帧 | 76.083ms，902 帧 | 下降 87.3%；≤100ms 目标通过；After 为临时计时版 |
| 扫描 p95 | 98.851ms | 75.104ms | 本次原始基线对照；P0-1 的直接前序为 157.624ms |
| 启动返回 → ready | 137.690 / 102.107 / 117.243ms | 117.327 / 98.241 / 106.773ms | 中位数 117.243 →106.773ms，<2000ms |
| 槽位 / 有效对象 / 页数（三次中位数） | 432685 / 395323 / 21213 | 432685 / 395178 / 21213 | 对本次基线无回退；有效对象仍未满足历史验收 |
| RSS 首个 60s 窗口增量 | −63.72MiB，整进程 | +39.89MiB | 初始两窗超过20MB，未全面通过；后续固定窗口+13.25MiB低于20MB |
| RSS 后续固定 60s 窗口 | — | +13.25MiB | 见全部窗口及测量条件 |
| RSS 10min | 未做历史对照 | 净增+29.02MiB，非单调 | 11点没有单调增长；不能据此证明无泄漏 |
| preset 增量构建中位数 | 4.74s | 2.46s | 未慢于基线，通过 |
| 全量构建基线 | 72.29s，隔离树，单次 | 未改构建图，未重测全量 | 已记录基线，无构建加速成果 |
| 离线测试 | selftest PASS；contract 128/0 | selftest PASS；contract 128/0 | 通过 |

最终通道测量使用**移除临时计时和审计日志后的实际交付版本**。p95 来自相同算法、含临时观测日志的 P0-1 阶段，未把最终无计时版本虚构成另有 902 帧计时。交付版保持 200ms 调度周期；按原采样器报告精度判定严格 5.0Hz 门槛，未改采样器或周期来凑数字。

## 按热点的前后对照

顺序为 **P0-2 → P0-3 → P0-1（含 P1-2）**。每次独立构建、成功停止旧会话并加载新路径后再测；中间版本未达到目标也照实列出。

| 编号 | 优化项 / 最终文件:行 | Before | After | Δ | 测量条件 | 风险 / 回滚 |
| --- | --- | --- | --- | --- | --- | --- |
| P0-2 | `macos_memory_probe.cpp:130`，指针读取取消目标区域预查询 | 2.0665Hz；total p95 599.713ms；collect p95 509.062ms；region 栈占比 26.749% | 2.5333Hz；total p95 534.067ms；collect p95 417.237ms；region 0.697% | Hz +22.6%；total −10.9%；region 占比相对 −97.4% | 各 60s×1；124 /153 计时帧；sample 各10s | 预检查语义放宽，下游仍须成功读取；回滚 `5515a7b` 并重新构建、热重载 |
| P0-3 | `macos_memory_probe.cpp:324`、`:1366`，按实际 UClass 缓存属性偏移和宽度 | 2.5333Hz；collect p95 417.237ms；total p95 534.067ms；ResolveName 41.786% | 4.9832Hz 中位数；collect 1.495ms；total 158.766ms；ResolveName 0.305% | collect −99.64%；total −70.3%；名称解析占比相对 −99.3% | Before 60s×1，After 60s×3；153 /901 帧 | generation 内反射布局须稳定；回滚 `7e82f9d` 后热重载 |
| P0-1 + P1-2 | `macos_memory_probe.cpp:274`、`:534`，缓冲/排序复用、类型缓存、类别索引缓存 | 4.9832Hz；scan p95 157.624ms；total 158.766ms；四缓冲每次新取得容量 10400824B | 4.9997Hz；scan 75.104ms；total 76.083ms；四缓冲热后新取得容量 0B | scan −52.35%；total −52.08%；四缓冲重复容量取得 −100% | 两阶段各60s×3，901 /902 帧；容量独立只读 fixture 各5次 | 增加常驻缓存；每帧仍读所有槽位/vptr，地址及当前 vptr 同时匹配；回滚 `a201799` 后热重载 |

P0-2 的 scan p95 **98.851→121.123ms，反而升高**；它的收益主要出现在收集路径，未将所有波动归因为改动。P0-3 阶段 scan p95 为157.624ms，P0-1 用这个直接前序比较。游戏后台负载和对象生命周期仍会产生波动，未声称单次栈样本具有统计置信区间。

P1-2 按用户允许并入 P0-1 测量与提交，**没有独立的 1–3ms 收益数字**。P1-3 未顺带修改。

## 原始帧率与计时证据

所有原始输出保存在本机忽略目录 [`.local/perf/live/`](.local/perf/live/)，不提交 fixture、游戏地址或大体积栈样本。

| 阶段 | 60s 窗口帧率（Hz） | 中位数 | 原始文件前缀 |
| --- | --- | --- | --- |
| 原会话基线重测 | 2.1166 /2.0499 /2.1499 | 2.1166 | `baseline-fps-{1,2,3}.txt` |
| 加临时计时后的基线 | 2.0665 | 单次 | `base-fps-1.txt` |
| P0-2 | 2.5333 | 单次 | `p02-fps-1.txt` |
| P0-3 | 4.9832 /4.9829 /5.0000 | 4.9832 | `p03-fps-{1,2,3}.txt` |
| P0-1，含临时审计 | 4.9996 /4.9997 /4.9999 | 4.9997 | `p01-fps-{1,2,3}.txt` |
| 最终交付版 | 4.9992 /4.9995 /4.9992 | 4.9992 | `final-fps-{1,2,3}.txt` |

通道 count 在有效测量中保持22，writer PID 为89900。最终协议读取见 [final-channel.json](.local/perf/live/final-channel.json)：version1、header4096、capacity256、stride64、逻辑总长20480，seq 为偶数；最终各60s序号增量见采样器原始输出。三个窗口均新增300帧（seq增量600）；用固定60s作分母是5.0000Hz，但原采样器用实际略超60s的时长，本报告按其frame_rate判定。协议源文件未改。

p95 使用 nearest-rank，合计耗时是**逐帧 scan+collect 后再取 p95**，没有把两个 p95 相加。跳过启动前5帧；P0-1/P0-3 数据只截取采样窗口。基线精确窗口另存 [baseline-window-timing.json](.local/perf/live/baseline-window-timing.json)。早先 `base-timing.json` 包含窗口外206帧、p95为576.936ms；`5515a7b` 提交正文记录的是这个较宽集合，本报告统一使用精确窗口599.713ms，不改写已提交记录。

每阶段计时和栈：`{base,p02,p03,p01}-timing.json`、`*-window-probe.log` / `base-probe.log`、`*-sample.txt`。[sample-summary.json](.local/perf/live/sample-summary.json) 按发布线程统计 inclusive 栈样本，**百分比不是系统调用次数**。被内联的 ClassFromVptr/ForEachProperty 没有独立栈帧，0不能解释为未执行。

## 正确性、分配与启动

静态核对类型描述表5004项、符号锚点12/12。macOS启动仍只做profile锚点校验，没有代码段整段扫描回退；相机链仍走现有偏移直读，两项均未改动，也未列为优化收益。

对象页结果（优化前 /最终，各三次）原文：

```text
Before count=432685 objects=395323 pages=21212 objects_per_page=18.64
Before count=432685 objects=395294 pages=21213 objects_per_page=18.63
Before count=432685 objects=395610 pages=21224 objects_per_page=18.64
After  count=432685 objects=395278 pages=21212 objects_per_page=18.63
After  count=432685 objects=395176 pages=21213 objects_per_page=18.63
After  count=432685 objects=395178 pages=21213 objects_per_page=18.63
```

来源 `baseline-object-pages-{1,2,3}.txt`、`final-object-pages-{1,2,3}.txt`。对本次基线，有效对象 −0.0367%，槽位及页数中位数不变。相对历史398049，本次**优化前已 −0.685%**，最终 −0.721%，超出±0.5%；不能把历史完整性验收写成通过。最终页数相对历史21315为−0.479%，平均18.63≥18.0。

24类逐类中位数完全一致（每阶段均按原顺序、上限32收集），逐类表见 [class-comparison.md](.local/perf/live/class-comparison.md)，原日志及 min/max 见 [class-summary.json](.local/perf/live/class-summary.json)。类别1+3+6+7+7、collect自身→载具→行人→物品→危险物、max_objects_to_scan=2000000 未改。通道22是投影后结果，不能与115个候选混为一谈。

P0-1 临时审计累计 **255744次新读校验，10000个不同地址，0不一致**（包括 ClassFromVptr 未命中的结果），见 [p01-cache-audit.txt](.local/perf/live/p01-cache-audit.txt)。缓存每帧均读取全部 vptr，以 registry slot 存储 `{object,vptr,class}`，同时比较当前地址及当前 vptr，超出仅 generation 键的保护；items/count/num_chunks 任一变化清空。交付版保留每帧最多256命中的新读校验，移除计数集合和文件输出。

每项 live verifier 均以原始实现捕获真实读取字节、候选重放同一字节，避免比较时游戏对象移动：**115对象、455属性 kind/value、230世界坐标、220投影比较，差异均0**，投影阈值<1e-3。见 `p02-verify.txt`、`p03-verify.txt`、`p01-verify.txt`；冷/热偏移缓存均覆盖。fixture不写目标内存。另有独立进程公开接口用例，覆盖同地址/同generation变vptr、换类别清单、顺序、重复/空类名、limit=0、generation变更、槽位增减与空槽，见 [cache-contract.txt](.local/perf/live/cache-contract.txt)：`checks=12 failures=0`。

缓冲容量 fixture 依次执行原P0-3与候选各5次真实注册表扫描，不加载类型表，观测四个主要vector容量；不拦截malloc。原版每次 `newly_acquired=10400824`；候选首次相同，随后四次为0，见 [buffer-capacity.txt](.local/perf/live/buffer-capacity.txt)。这是**四缓冲新取得容量**，不等于整帧malloc流量；返回map、桶和字符串仍分配，缓存额外保留对象类型数组。**整帧总临时分配≤1MB尚未证明。**

启动使用公开 ABI stop/wait/start 状态机，10ms轮询。原g23三次为同映像重启；最终三次第一回为首次加载新Core，117.327ms，随后同映像两次98.241/106.773ms。没有重启目标进程，因而未测进程冷启动、也未取得三次首次加载样本。原始日志：[baseline-start-load.txt](.local/perf/live/baseline-start-load.txt)、[final-startup.txt](.local/perf/live/final-startup.txt)。所有热重载均明确收到 `DONE session running`，没有失败后重启。

## 内存、构建与可复现命令

RSS使用 `ps -o rss= -p 89900`，单位KiB换算MiB；是**整个游戏进程**，不能归因于Core。基线三个60s增量分别−63.72/−149.53/−21.06MiB，已经显示较大背景波动。最终三窗口为 +39.89 /+21.75 /+0.52MiB，全部保留在 [final-rss.csv](.local/perf/live/final-rss.csv)，不挑选最优窗口。

交付版10分钟每60秒采样11点：[final-rss-10min.csv](.local/perf/live/final-rss-10min.csv)。11点RSS为 1400432, 1442560, 1464944, 1464912, 1481872, 1454336, 1436480, 1458144, 1449088, 1437536, 1430144 KiB；范围 1367.61–1447.14MiB，末值相对起点+29.02MiB。后续固定60s窗口见 [final-steady-rss.csv](.local/perf/live/final-steady-rss.csv)，`vmmap`摘要见 `final-vmmap-{before,after}.txt`，`footprint`见 `final-footprint.txt`。前三个FPS窗口期间没有运行sample/vmmap或编译；后续RSS观察期间执行了离线构建、一次sample和两次vmmap/footprint，不能当作隔离进程的泄漏证明。

构建固定CLT编译器、指定SDK、arm64、RelWithDebInfo、部署14.0，只构建core依赖或两个指定fixture；同一时刻只有一个CMake build。没有clean现有build-macos。全量基线用新建隔离树 `/tmp/anomaly-build-perf`，72.29s（164步骤，已删除临时树），原始 [baseline-full-build.txt](.local/perf/baseline-full-build.txt)。同树增量3.34/3.07/3.06s仅作参考，不与preset混用。

指定preset的受控增量Before为5.98/4.74/3.35s，中位4.74s，After为 2.55 /2.42 /2.46s，中位2.46s。每次仅touch探测源文件、执行time命令，再恢复mtime。来源 `baseline-preset-incremental-{1,2,3}.txt`、`final-incremental-{1,2,3}.txt`。早先带`uncontrolled`文件与调试器有重叠，已排除。没有声称这些波动来自构建加速改动。

```sh
cmake --preset macos-arm64 -DANOMALY_BUILD_TEST_FIXTURES=ON
/usr/bin/time -p cmake --build --preset macos-arm64 --target anomaly_core --parallel 8
cmake --build --preset macos-arm64 --target anomaly_probe_selftest anomaly_win32_compat_contract_test --parallel 8
./build-macos/anomaly_probe_selftest
./build-macos/anomaly_win32_compat_contract_test
/tmp/esp_sampler 60 2
sample 89900 10 1 -file /tmp/anomaly-sample.txt  # 与帧率采样错开
```

新增本机工具均在 `.local/perf/`：`reload.py`/`controller.cpp`负责单活动会话stop/wait及10ms启动轮询；`measure.py`调用原采样器；`summarize.py`统计p95；`final_checks.py`调用原object_pages脚本。临时计时patch为 `metrics.patch`，类型审计patch为 `p01-audit.patch`；可在同源代码重建计时版本，不改历史fixture。

两项离线测试每项优化后保持PASS /128通过0失败，最终原始证据 `final-tests-build.txt`、`final-selftest.txt`、`final-compat.txt`。`git diff --check`通过，无无关格式化，未改profile、工具链、快照协议或插件维护周期。

## 未完成项与风险

- 严格最终≥5.0Hz门槛：三窗均≥4.8Hz；严格中位数≥5.0Hz未通过。P0-2中间版本2.5333Hz也未满足“每项优化后≥4.8Hz”。
- 历史有效对象完整性：未通过，优化前已偏离历史；本次前后未退化，不能替代历史验收。
- RSS：初始两窗超过20MB，未全面通过；后续固定窗口+13.25MiB低于20MB；11点没有单调增长；不能据此证明无泄漏。未取得Core独占RSS或隔离泄漏结论。
- 整帧临时分配≤1MB：未完成，只有四个主要缓冲容量前后测量。
- 三次首次加载/进程冷启动：未完成；保持不重启目标的约束，仅测现有进程内新映像加载和会话重启。
- P1-1合并页读、P1-3合并头读取：未实施、无前后数据；当前扫描p95已达到100ms目标，未扩展改动。
- P2-1诊断写入p95、P2-2维护域锁等待：未完成专项测量，未改频率。发布线程sample中无mutexwait，不足以推断插件维护域不存在竞争。
- P2-3构建加速：未实施；全量低于10分钟评估阈值，工具链及构建图保持。

属性缓存依赖一个array generation内类布局稳定；热加载若原地址重用且generation不变，仍有布局风险。类型缓存同时核验新读vptr，且本次抽样未见地址复用误判；这些不是所有未来场景的证明。新增内部暂存非线程安全，仅发布线程使用，已在头文件注释。

模块磁盘副本：历史12份/68.28MiB；本次热重载临时达到17份，已清理15份、85.56MiB，最终2份合计11.52MiB。保留活动最终映像及前一份，未删活动文件，未尝试强行卸载旧映像。停止的旧Core及测量fixture仍可能被dyld映射，本报告不声称删除文件会立即回收进程RSS。原始清理清单见 [core-copy-cleanup.json](.local/perf/live/core-copy-cleanup.json)。

## 可审查提交

1. `5515a7b perf(probe): drop redundant range queries in pointer validation` — P0-2，正文含实测、验证和回滚。
2. `7e82f9d perf(probe): cache class property slots for world location` — P0-3。
3. `a201799 perf(probe): reuse scan buffers and validate cached object classes` — P0-1与允许合并的P1-2。
4. 本报告更新提交 — 完整实测与未通过项；替代旧 `49c797a` 中已解除的权限阻塞说明。

2026-11-29 报告时活动运行模块：`/tmp/anomaly-core-copies/Anomaly.Core.perf-final.dylib`；2026-11-30 同进程复测后为 `/tmp/anomaly-core-copies/Anomaly.Core.recheck.dylib`（见下节）。交付源码没有临时逐帧计时/审计文件输出；用户原有未跟踪`macos-port/`保持原样。

## 同进程复测（2026-11-30）

本节按“当前会话”口径复测。该游戏进程由 launcher 常驻复用，PID 不随启动次数变化，因此不以进程创建时刻作为测量边界；“冷启动”统一表述为**新 Core 会话加载时间**（`AnomalyStart` 调用至 `state=5`）。复核时进程身份：PID **89900**，lstart `Sun Nov 29 18:59:24 2026`，etime `05:20:55`（2026-11-30 00:20 +0800）。

### 对象完整性（3 次）

| 次数 | count | objects | pages | objects_per_page |
| --- | --- | --- | --- | --- |
| 1 | 432685 | 395047 | 21208 | 18.63 |
| 2 | 432685 | 395051 | 21208 | 18.63 |
| 3 | 432685 | 395048 | 21208 | 18.63 |
| 中位数 | 432685 | 395048 | 21208 | 18.63 |

原始输出：`recheck-object-pages-{1,2,3}.txt`（`.local/perf/live/`）。与同场景同进程前值比较：相对上一轮优化前 `objects=395323` 偏差 −0.070%，相对优化后 `395178` 偏差 −0.033%，均 ≤0.5%，**无回退**。与历史值 `398049 / 21315` 相比为 −0.754% / −0.502%，超出 ±0.5%；该差异在优化前已存在（上一轮 Before 即 395323），本轮不归因于优化，可能是场景/任务状态不同。

### 帧率（3×60 秒）

| 窗口 | frame_rate (Hz) | period (s/frame) | count | writer_pid |
| --- | --- | --- | --- | --- |
| 1 | 4.9997 | 0.200 | 22 | 89900 |
| 2 | 4.9999 | 0.200 | 22 | 89900 |
| 3 | 4.9998 | 0.200 | 22 | 89900 |
| 中位数 | **4.9998** | 0.200 | — | — |

三窗均 ≥4.8Hz，**工程达标**；严格中位数 ≥5.0Hz **未通过**（差 0.0002Hz）。每窗 `seq_gained=600`、`frames=300`、`span=60.0s`。原始输出：`recheck-fps-{1,2,3}.txt`。

### RSS（3 个连续 60 秒窗口）

| 窗口 | 起点 (KiB) | 终点 (KiB) | 增量 |
| --- | --- | --- | --- |
| 1 | 1475504 | 1491904 | +16.02 MiB |
| 2 | 1491904 | 1485296 | −6.45 MiB |
| 3 | 1485296 | 1497376 | +11.80 MiB |

起点 1440.92MiB → 终点 1462.28MiB，净增 +21.36MiB。限制：测量时进程内有 9 份历史 Core 映像，整进程 RSS 包含历史映像和游戏自身波动，**不能把这些增量当作优化引入的内存增量，也不代表当前会话独占 RSS**；原始采样 `recheck-rss.csv`。

### 同进程新会话加载时间

新副本 `/tmp/anomaly-core-copies/Anomaly.Core.recheck.dylib`（由当前 `build-macos/bin/Anomaly/Anomaly.Core.dylib` 复制，SHA-256 `810cbeceee9d63a11778dea5d3667dc394fd58fe0d0ec5b86c9c979cdc60f4fe`）。先对原活动会话执行 stop/wait，再 dlopen 新副本并计时：

| 次数 | elapsed_ms | generation | 说明 |
| --- | --- | --- | --- |
| 1 | 209.883 | 1 | 首次加载新映像 |
| 2 | 97.445 | 2 | 同映像再次启动 |

两次均到 `state=5`。加载后 `runtimeState=running`、`profile.state=ready`、`profileHash=8ef78e3e`，`tickSequence` 476→566（3 秒），游戏 PID 89900 存活。原始记录：`recheck-startup-load.txt`、`recheck-startup-timed.txt`、`recheck-startup-status.txt`。该数值是**同进程内新 Core 会话加载**，不是进程冷启动。

### 仍无法验证的项

- 进程冷启动（进程创建口径）：launcher 常驻复用同一进程，PID 不随启动次数变化；本报告只测新 Core 会话加载时间，不能作为进程冷启动数据。
- 整进程干净 RSS：整进程 RSS 始终含历史 Core 映像与游戏自身波动，无法取得当前会话独占的干净基线。
- 整帧临时分配预算（≤1MB）：本轮未测量，维持上一轮“未证明”结论。
