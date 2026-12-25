# ESP 工具状态报告

更新时间：2026-12-19（真实 in-world 验证）
游戏版本：1.6.1（build 0.0.63；主二进制 579,130,080 B，mtime 2026-12-18 17:39）
本轮工作树改动：未提交（由用户决定）

## 已验证（本次真实游戏数据）

| 能力 | 状态 | 证据 |
| --- | --- | --- |
| 主二进制基址 | ✅ | `proc_pidpath` + `proc_regionfilename` 选主映像；slide=0x4960000，`__TEXT` 0x104960000–0x114e8c000 |
| 符号解析 1.6.1 | ✅ | `--symbol-profile 1.6.1`：运行时 GUObjectArray=0x117def560、GWorld=0x117e342b0、FNamePool=0x117ec8100 |
| 对象枚举 | ✅ | 世界 `XL_map_bigworld_test`，Actors=1004 |
| 相机 POV | ✅ | `PlayerController(BP_PlayerControllerBase_C) → PlayerCameraManager → CameraCachePrivate`；pos(37178.1,-2537.5,8632.4) rot(-5.0,-177.7,0.0) fov=80.0 |
| 投影 / 归一化 | ✅ | 8 个可挂框实体 → JSON 7 个 NPC 框，全部在 [0,1]；远处 spawner 被剔除；同坐标去重 |
| 通道发布 | ✅ | 真实 JSON → `esp_publish` rc=0（19 有效帧）→ `/aurora_esp_v1` |
| Swift 无头读端 | ✅ | 最新源码探针：n=7 invalid=0 reflection=1 collision=0 stale=0；raw shm checker 13/13 PASS |
| 陈旧帧 / 碰撞 / 心跳 | ✅ | `--max-age` → invalid/count=0；offCollision 显式写 unknown；seq/心跳加栅栏，mach 绝对秒 |

真实 JSON 7 个框示例（x/y 为左上角）：

- `NPC_Sub_fm_Simple_experiment_C` (0.766549, 0.368878, w 0.006654, h 0.021193)
- `NPC_Sub_fm_Simple_discuss_C` (0.481229, 0.348190, w 0.010008, h 0.031877)
- `NPC_Mass_mm_Simple_akimbostand_loop_C` ×2 (0.702094 / 0.473499)
- `NPC_Sub_mm_Simple_checkorder_loop_C` (0.648988, 0.365765)
- `NPC_Sub_fm_Simple_naotou_C` (0.773059, 0.369141)
- `NPC_Sub_fm_Simple_crossstand_loop_C` (0.687646, 0.360998)

投影复算（实际 `esp_projection.h`，相机与日志中 NPC 世界坐标）与日志中心/尺寸一致；深度 5,358–8,104 cm，1.8 m NPC 在 fov 80 / aspect 1.592 下的归一化高度 0.021–0.032 与实测一致。

## 构建与测试

- `bash build.sh` → rc=0（仅 1 个既存未使用常量警告；另 1 个已在重构中使用）。
- `protocol_test` 17 passed / 0 failed；`projection_test` 20 passed / 0 failed。
- `bash tests/run_e2e.sh`（合成端到端，最新源码重建）→ 22 PASS / 0 FAIL。
- 并发栅栏 ordering_test：15 passed / 0 failed；202,160 接受帧、0 错配（实现方报告）。
- 真实数据：见上表；真实 JSON 经 esp_publish 的 Swift 探针与 raw checker 均通过。

## 旧结论更正

2026-11-27 的 `Updater_P`/“完全打通”记录已被本次真实 in-world 结果取代。旧截图证据来自 `esp_probe_test_writer` 常量或手造 `REAL-TEST` JSON，不是真实游戏数据；旧字节签名在 1.6.1 已全部失效，符号改为 `--symbol-profile 1.6.1`。

## 已知限制 / 未验证

- **玩家自身未枚举**：当前只遍历 `PersistentLevel->Actors`，玩家 Pawn 可能在流式关卡/其他 Level，故无自车框。
- **相机 POV 仅在正式关卡有效**：在 `Updater_P` 等开始/更新器界面读到的是非 gameplay 数据（或未初始化值）。
- **浮层实际窗口未打开**：遵守不创建全屏/覆盖窗口约束，仅无头验证到 `EspIpc.readFrame`。
- 1.6.1 符号/布局为构建相关；游戏再更新需重新推导 profile。
- 工作树改动未提交（`git status` dirty；由用户决定）。
- 其他历史排查文档仍保留过程记录；当前状态以本文件与 README.md 为准。
