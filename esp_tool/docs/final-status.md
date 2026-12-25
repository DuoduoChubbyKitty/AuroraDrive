# ESP 全链路最终状态（2026-12-19）

游戏：macOS《异环》1.6.1（build 0.0.63），主二进制 579,130,080 B（2026-12-18 17:39）。
本轮工作树改动未提交（由用户决定）。

## 已验证能力（真实 in-world 数据）

| 环节 | 状态 | 证据 |
| --- | --- | --- |
| 读取游戏内存 | ✅ | `sudo ./esp_read <pid>` → RC=0 |
| 主映像基址 | ✅ | `proc_pidpath` + `proc_regionfilename`；slide=0x4960000 |
| 符号解析 | ✅ | `--symbol-profile 1.6.1`：GUObjectArray/GWorld/FNamePool = 0x117def560 / 0x117e342b0 / 0x117ec8100 |
| 对象枚举 | ✅ | 世界 `XL_map_bigworld_test`，Actors=1004 |
| 真实类名 | ✅ | FNamePool 类名解析正常（如 NPC_Sub_fm_Simple_experiment_C） |
| 世界坐标 | ✅ | 反射 `RootComponent → RelativeLocation`；UE5 LWC 3×double |
| 相机 POV | ✅ | PlayerController → PlayerCameraManager → CameraCachePrivate；pos(37178.1,-2537.5,8632.4) rot(-5.0,-177.7,0.0) fov=80.0 |
| 归一化投影 | ✅ | 7 个 NPC 框全部在 [0,1]；投影复算与日志一致；box 尺寸合理 |
| 去重 / 剔除 | ✅ | 同世界坐标去重；远处 spawner 被剔除；越界裁剪到 [0,1] |
| ESP 通道 | ✅ | 真实 JSON → esp_publish rc=0（19 有效帧）→ `/aurora_esp_v1` |
| Swift 无头读端 | ✅ | 最新源码探针 n=7 invalid=0 reflection=1 collision=0 stale=0；raw 13/13 PASS |
| 失败语义 | ✅ | `--max-age` 陈旧 → invalid/count=0；offCollision=unknown；seq/心跳栅栏；mach 绝对秒心跳 |

真实读取摘要：
```
世界=XL_map_bigworld_test  实体数=1004
相机来源: PlayerController(BP_PlayerControllerBase_C) → PlayerCameraManager → CameraCachePrivate
相机: pos(37178.1, -2537.5, 8632.4) rot(-5.0, -177.7, 0.0) fov=80.0（水平）
共 8 个可挂框实体 → 已写出 JSON（7 个 NPC 框）
```

## 验证记录

- 构建：`cd esp_tool && bash build.sh` → rc=0（仅 1 个既存未使用常量警告）。
- 单测：`protocol_test` 17 passed / 0 failed；`projection_test` 20 passed / 0 failed。
- 合成端到端：`bash esp_tool/tests/run_e2e.sh` → 22 PASS / 0 FAIL（每次从最新源码重建 C++ 工具与 Swift 探针）。
- 真实通道：Swift 探针 n=7、invalid=0、reflection=1、collision=0、stale=0；raw shm checker 13/13 PASS；publish rc=0。
- 并发栅栏：ordering_test 15 passed / 0 failed；202,160 接受帧、0 错配（实现方报告）。

## 旧记录更正

2026-11-27 的 `Updater_P / 57 actors`、`REAL-TEST` 截图与“完全打通”说法只反映测试写端/手造 JSON 与旧构建；旧三条字节签名在 1.6.1 已全部失效。真实游戏数据直到 2026-12-19 才在 `XL_map_bigworld_test` 上验证通过。更详细证据见 `docs/pipeline-verified.md`。

## 已知限制 / 未验证

- **浮层实际窗口画面本轮未打开**：遵守不创建全屏/覆盖窗口的约束；只验证到 `EspIpc.readFrame`，没有做最终屏幕目视。
- **玩家/自车未枚举**：只遍历 `PersistentLevel->Actors`；玩家 Pawn 可能在流式关卡或其他 Level，所以当前没有自车框。
- **相机 POV 仅在正式关卡有效**：开始/更新器界面（`Updater_P`）读到的是非 gameplay 数据，不能用来判断投影正确性。
- 1.6.1 符号与布局是构建相关的；游戏再次更新后需要更新 profile。
- 工作树未提交：`git status` 显示多个已修改/未跟踪文件；是否提交由用户决定。
- 其他历史排查文档保留原样；当前有效状态以 `STATUS.md`、`docs/pipeline-verified.md` 与本文件为准。

## 工具清单（本轮后）

```
esp_tool/
  esp_read.cpp        读内存 + 相机 POV + 归一化投影 + JSON（需 sudo）
  esp_publish.cpp     严格 JSON → shm（普通用户）
  esp_projection.h    世界→归一化 [0,1] 投影（纯函数）
  esp_protocol.h      v1 通道写端契约：栅栏/心跳/UTF-8/JSON 转义/ChannelWriter
  build.sh            构建 esp_read + esp_publish
  tests/              protocol_test / projection_test / ordering_test / e2e + Swift 探针
  README.md           使用说明
  STATUS.md           状态
  docs/               排查记录（pipeline-verified.md / final-status.md 为最新）
```
