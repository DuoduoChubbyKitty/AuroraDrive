# Anomaly macOS 性能工作交接

当前状态为 **构建恢复，整体验收未通过，无书面豁免**。本文件记录截至构建恢复的工作，保留 [历史契约与 61 项逐项表](macos-perf-contract.md)。最新要求采用 5 Hz 节拍，历史契约中的 2.5 Hz 和旧延迟口径仍待正式更新。

## 最新工作树与构建

- `EquipShmWriter::NameResolvesToOwnedObject` 改为静态成员，与进程级映射状态和 `CloseMapping` 的访问方式一致。关闭仍只尝试解除自己拥有的共享内存名称。
- `PublishChannels` 接收 `ChannelHeartbeat::MappingAccess`，对齐 `StartPublisher` 的回调签名。内部装备发布复用已有映射访问权限。直接发布的兜底调用通过 `WithMapping` 取得权限，避免发布线程重复进入同一把互斥锁。角色写端仍有自己的互斥锁。
- 在 `Anomaly/` 执行 `CMAKE_BUILD_PARALLEL_LEVEL=4 cmake --build --preset macos-arm64`。退出码 0，EquipmentManager 已重新链接，编译生成 17 条 warning。随后显式构建 `--target anomaly_core anomaly_builtin_equipment_manager`，退出码 0，仅执行配置同步，Core 沿用已有产物。两次构建的完整输出都已保存。 [默认构建](../.local/perf-contract/resume/build-first.log) · [显式构建](../.local/perf-contract/resume/build-first-core.log)
- 两个修复文件的修改时间均为 2026-12-12 12:28:03 +0800。EquipmentManager 产物为 12:29:02 +0800，SHA-256 为 `c7fa35472d41f61fd06d9eeeef48d7fb5a94420cb53d3b66d008be4341398163`。Core 产物为 01:09:47 +0800，SHA-256 为 `851a98808a0caaf1800051860ab4393c885f96191d9fb76479a1359f167fcb09`。只核实了新插件晚于两个修复文件，全源文件依赖时间审计未做。
- 本轮完成了 `git diff --check` 和 `git diff --cached --check`，均无输出。构建修复后的生命周期、接口及性能复测尚未运行。本轮没有修改 Swift 源码或提交。

复核产物可在 `Anomaly/` 执行：

```sh
stat -f '%Sm %N' -t '%Y-%m-%dT%H:%M:%S%z' plugins/EquipmentManager/equip_shm_writer.hpp plugins/EquipmentManager/plugin.cpp build-macos/bin/Anomaly/Anomaly.Core.dylib build-macos/bin/Anomaly/plugins/EquipmentManager/plugin.dylib
shasum -a 256 build-macos/bin/Anomaly/Anomaly.Core.dylib build-macos/bin/Anomaly/plugins/EquipmentManager/plugin.dylib
```

## 历史改动和效果

| 已做工作 | 改前 → 改后或实测范围 |
| --- | --- |
| 装备和角色写端预留排序空间、借用 UTF-8 字节、定长写状态、建链只初始化头部 | 每次发布最多 C++ `new` 从装备 18,002／角色 52 降到 0／0。建链驻留页从 129／9 降到 1／1。输入 JSON 在计时前构造。 |
| 共用心跳线程、绝对截止时间等待、最后一条关闭时回收线程 | 隔离夹具空闲 CPU 0.0545% → 0.0098%，唤醒 19.24 → 4.08 次/秒，线程 3 → 2，双路关闭 161.505 → 4.772 ms。最大心跳年龄约 105 → 251 ms。 |
| 写入异常恢复、保留 v1 协议和未知值语义 | 错误后序号恢复到偶数。Swift 读端通过 2000 件装备和 50 个角色解码验证。历史生命周期测试通过，续做批次出现心跳线程数断言失败。 |
| 装备、角色快照交接、角色定长记录、发布任务拆出 | 续测活动写端成对写入 p95 为 5.062 ms，CPU 为 1.0009% 单核，C++ `new` 为 0／0。生产采样、共享内存真双缓冲和 Swift 渲染仍待验收。 |
| macOS 宿主异步日志、限频和预算触发器 | 隔离日志空队列工作线程 8 秒内 31 → 0 次唤醒，压测接受 16 条错误、0 条 Info。预算触发器只在局部验证，生产全链硬切待测。 |
| 补录 Instruments | 历史三个版本的 Time Profiler、Metal System Trace 和 Allocations 各三份成功。Allocations 应使用 `*-allocations-debug.log` 对应的成功采集，`*-allocations-signed.log` 为退出码 54 的尝试。成功夹具报告不构成当前版本生产验收。 |

[历史分阶段数字和命令](macos-perf-contract.md#分阶段原始结果) · [活动续测](../.local/perf-contract/follow-up/writer-active.txt) · [生命周期失败](../.local/perf-contract/follow-up/lifecycle.log) · [日志复测](../.local/perf-contract/follow-up/logger-after.log) · [Allocations 成功命令示例](../.local/perf-contract/follow-up/final-allocations-debug.log)

## 已知不达标与根因证据

| 条款 | 实测与剩余工作 |
| --- | --- |
| §1.3 | 历史 2.5 Hz 夹具可见延迟 403.592 ms，续测 408.525 ms。按最新五项定义重新测量，5 ms 和 5 Hz 的新口径目前无数据。 |
| §2.1 | 旧夹具 7/480 次超过 8.333 ms，最大成对写入 9.822 ms。续测 65/2400 次超期。1 次写前已迟到，14 次写入墙钟耗时本身超预算，50 次为启动迟到与写耗时叠加，线程 CPU 超预算为 0 次。目标为 480 次成对发布、0 超期。 |
| §3.1、§3.3、§3.4 | 无目标应用时，正式版 AuroraDrive 和引擎 30 秒内合计 0.5713% 单核、109.9631 次/秒、18 条线程。门槛分别为 <0.5%、≤5 次/秒、≤4 条。 |
| §8.1 | 调试构建首次辅助功能响应 4164.110 和 7189.262 ms，第三次 NaN。正式版到可交互 ≤100 ms 仍须测。 |
| 原始卡顿 | Time Profiler 查到 `NXHubLiveData.refreshPrivilegeStatus` 路径有 12 个采样簇，约每秒一次。正式包 `sample` 捕获 Swift 主线程在权限检查中同步等待外部任务退出，路径经 `PrivilegePill.isFullyAuthorized` 到 `launchctl`。调用者、定时来源和每次阻塞墙钟时间仍需完整量化。采样已证实主线程阻塞，整机卡顿的归因及修复效果仍需前后对照。 |

[延迟](../.local/perf-contract/follow-up/writer-latency.txt) · [容量逐次记录](../.local/perf-contract/follow-up/capacity-continued-summary.txt) · [正式版空闲](../.local/perf-contract/follow-up/aurora-bundle-idle/app-open.txt) · [冷启动](../.local/perf-contract/follow-up/aurora-live/cold.log) · [Time Profiler](../.local/perf-contract/follow-up/aurora-idle/time-summary.txt) · [正式版 sample](../.local/perf-contract/follow-up/aurora-bundle-idle/sample-8381.txt)

## 其余验收状态

| 条款 | 当前状态及缺口 |
| --- | --- |
| §1.1–1.2、§1.4、§2.2–2.3 | 无生产端事件驱动加 5 ms 兜底证据。阻塞等待只核对了心跳。当前发布常量仍为 400 ms，5 Hz 的生产间隔和漂移未测。 |
| §3.2、§4、§11.5 | 写端已有夹具结果。全链活动 CPU、≤100 MB 内存、零增长、零热循环分配及 UTF-8 路径仍缺生产数据。 |
| §5–7 | GPU/ANE 空闲 <1%、活动 <10%，GPU 争用、ANE 预算、宿主新增帧 <0.5 ms、掉帧 0、回调 <0.1 ms 及接入约束未完成生产验收。Core ML 空表不能推导 ANE 为 0%。 |
| §8.2–8.3、§9–10、§12.2、§12.5–12.6 | 双路关闭/重开和容量解码已有夹具覆盖。完整模块切换、恢复、切回、全局可见性门控、视图重绘、首屏和设计负载渲染待验收。UI 拖动位移为 0，240 次缩放请求全部被拒绝，帧率未知。 |
| §11.1–11.4、§11.6 | 已有应用内快照交接，生产共享内存槽位仍需真双缓冲与原子交换。线程分工、零锁竞争、运行时零反射、JSON 移出热路径尚未完整验证。 |
| §12.1、§12.3–12.4、§15 | 原生 SwiftUI 和现有 v1 布局、字段不变量在现有测试范围内已验证。长列表虚拟化和动画无独立性能门槛。新协议如改布局，须同步生产端和 Swift 读端并记录。 |
| §13–14 | 宿主日志异步化与限流已有局部结果。全生产日志、诊断 <0.1%、探针帧预算、超预算立即硬切和窗口失焦行为仍须验证。 |
| §16 | 当前修改后的完整分阶段采集、证据回填与 61 项最终判定仍缺。报告第 75 行的历史采集状态须补后续记录，脚注中的 Swift 相对路径须修复。无书面豁免。 |

[完整历史逐目标表](macos-perf-contract.md#逐目标结果) · [拖动测量](../.local/perf-contract/follow-up/aurora-interaction/drag-action.log) · [缩放测量](../.local/perf-contract/follow-up/aurora-interaction/resize-action.log)

所有未取得的数值按 NaN 处理。另附 [接手模型提示词](macos-perf-resume-prompt.md)。
