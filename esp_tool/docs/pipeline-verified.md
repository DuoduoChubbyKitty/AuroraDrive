# ESP 全链路验证（2026-12-19，真实游戏数据）

## 结论

真实游戏数据已跑通到消费端：

```
esp_read（sudo）→ JSON → esp_publish（普通用户）→ /aurora_esp_v1 → EspIpc.readFrame
```

本轮按约束**没有打开浮层窗口**（不创建全屏/覆盖窗口），因此“浮层实际屏幕画面”未在本次重新目视；通道与读端用无头 Swift 探针 + raw shm 检查器验证。

2026-11-27 的“完全打通”与 `REAL-TEST` 截图结论已作废：那些框来自 `Probe/esp_test_writer` 固定数据或手造 JSON，且旧 `esp_read` 输出像素而非归一化坐标。本文取代旧版 `pipeline-verified.md`。

## 真实数据证据（本次）

- 游戏：macOS 1.6.1（build 0.0.63）；主二进制 579,130,080 B，mtime 2026-12-18 17:39。
- 基址：`proc_pidpath` + `proc_regionfilename` 选主可执行映像；slide=0x4960000。
- 符号（`--symbol-profile 1.6.1`）：运行态 `GUObjectArray=0x117def560`、`GWorld=0x117e342b0`、`FNamePool=0x117ec8100`（旧三条字节签名在新二进制里全部不存在）。
- 世界：`XL_map_bigworld_test`，Actors=1004。
- 相机：`PlayerController(BP_PlayerControllerBase_C) → PlayerCameraManager → CameraCachePrivate` 的 `POV`（`CameraCachePrivate+16`；Location@0、Rotation@24 各 3×double；FOV@48）。
  `pos(37178.1, -2537.5, 8632.4)  rot(-5.0, -177.7, 0.0)  fov=80.0（水平）`
- 投影：8 个可挂框实体 → JSON 7 个 NPC 框（1 个远处 spawner 被剔除；同世界坐标去重）。全部在 [0,1]：

| 实体 | x | y | w | h |
| --- | --- | --- | --- | --- |
| NPC_Sub_fm_Simple_experiment_C | 0.766549 | 0.368878 | 0.006654 | 0.021193 |
| NPC_Sub_fm_Simple_discuss_C | 0.481229 | 0.348190 | 0.010008 | 0.031877 |
| NPC_Mass_mm_Simple_akimbostand_loop_C | 0.702094 | 0.360466 | 0.008014 | 0.025528 |
| NPC_Mass_mm_Simple_akimbostand_loop_C | 0.473499 | 0.348155 | 0.009760 | 0.031089 |
| NPC_Sub_mm_Simple_checkorder_loop_C | 0.648988 | 0.365765 | 0.007318 | 0.023310 |
| NPC_Sub_fm_Simple_naotou_C | 0.773059 | 0.369141 | 0.006617 | 0.021078 |
| NPC_Sub_fm_Simple_crossstand_loop_C | 0.687646 | 0.360998 | 0.008144 | 0.025941 |

- 投影复算：用实际 `esp_projection.h` 按相机与日志世界坐标复算，中心/尺寸一致（例如 experiment (29220,-6510,8860) → 中心 (0.7698,0.3901)，h=0.0212；depth 8,060 cm）。JSON 的 x/y 为左上角（中心减半宽/全高）。深度 5,358–8,104 cm 下 1.8 m 高度对应 h≈0.021–0.032，与实测一致；w/h≈0.314，与 0.5/aspect 一致。
- 读取诊断：文本扫描读失败=0 / 相机候选=1 / 相机探测失败=0 / Actor 指针读失败=0 / 类读失败=0 / 类名读失败=0 / 坐标读失败=0 / 坐标非有限=0 / 超出容量丢弃=0。

## 通道验证（真实 JSON）

- `esp_publish`：rc=0，19 有效帧 / 0 无效帧。
- Swift 无头探针（用最新 `Sources/AuroraDrive/Core/EspIpc.swift` + `AuroraFlags.swift` 源码重建）：`n=7 invalid=0 reflection=1 collision=0 stale=0`；7 个实体标签/坐标与 JSON 一致。
- raw shm checker：13/13 PASS（magic、version、headerSize、capacity、stride、seq 偶与读前读后一致、flags 合法、collision 三态、count≤capacity、heartbeat 有限且年龄在阈值内、全部坐标有限/宽高>0/标签合法 UTF-8）。

## 架构（解决 sudo/权限冲突）

```
┌─────────────────────────────────────────┐
│ sudo esp_read <pid> --json <path>        │  ← 读游戏内存（需特权）
│   --viewport 1470x923 --symbol-profile 1.6.1 │
│   task_for_pid + mach_vm_read             │
│   符号配置/旧签名 → 实体 → 相机 POV → 归一化投影 │
│   ↓ 原子写 JSON（tmp + rename）
└─────────────────────────────────────────┘
              ↓ (文件)
┌─────────────────────────────────────────┐
│ ./esp_publish --json <path> --loop        │  ← 普通用户（不加 sudo）
│   --seconds N --max-age N                 │
│   严格 JSON 解析 → 写 /aurora_esp_v1       │
│   （mtime 超龄 → invalid 帧，count=0）      │
└─────────────────────────────────────────┘
              ↓ (共享内存)
┌─────────────────────────────────────────┐
│ AuroraDrive EspChannelReader.readFrame    │  ← 无头探针已验证
│ （浮层窗口本身本轮未打开）
└─────────────────────────────────────────┘
```

## 为什么必须拆两个进程

读游戏内存需要 sudo（`task_for_pid` 无特权返回 KERN_FAILURE）。但 sudo 创建的 shm 归 root 所有、mode 0600，AuroraDrive 以普通用户 `shm_open(O_RDONLY)` 会得到 errno=13。于是读内存用特权、写共享内存用普通身份。

## 坐标与契约要点

- 协议要求**归一化 [0,1]、左上原点**（不是像素）；`esp_read` 输出前已把世界坐标投影并裁剪到 [0,1]。
- 心跳是 **mach 绝对秒**；写端 seq 奇偶两侧各一个 release 栅栏，Swift 读端 seq 前后各一个 `OSMemoryBarrier()` acquire。
- `offCollision` 两工具无碰撞观测源，显式写 unknown=0；`invalid` 帧 count=0。
- 标签按 UTF-8 字符边界截断；JSON 字符串转义。

## 本轮未验证 / 限制

- 浮层实际窗口画面本轮未打开（仅验证到 `EspIpc.readFrame`）。
- 只枚举 `PersistentLevel->Actors`：玩家/自车 Pawn 可能不在该数组，故没有自车框。
- 相机 POV 只在正式关卡有效；`Updater_P` 等开始界面不能作为 gameplay 投影验证。
- 1.6.1 的符号地址是构建相关的；游戏更新后需要新 profile。
- 工作树改动未提交。
