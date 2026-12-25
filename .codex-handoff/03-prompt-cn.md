# TEXT 3 — 给 Codex 的提示词（中文，直接复制）

读同目录附件 `01-project-overview.md`（项目全貌）、`02-task-goal.md`（任务目标），然后修复《异环》1.6.1 macOS 端 Anomaly 组件不出实体数据的问题。

现象：游戏进程在跑，Core 已注入；诊断显示 runtimeState=running、profileState=ready、tickHookReady=true、ntePlayerPublished=true、22/23 feature 可用；但 `/aurora_char_v1` 与 `/aurora_esp_v1` 共享内存通道从未创建，AuroraDrive 面板无数据。日志证据与上游差异见 `02-task-goal.md`。

先读实时诊断与日志：
- `~/Library/Application Support/AuroraDrive/observation-runtime/bin/Anomaly/state/diagnostics-summary.json`
- 同目录 `logs/anomaly-runtime.jsonl`

优先查两条根因：`pipe_prepare=failed code=50`；`game callback exceeded 0.5 ms` / `CPU budget exceeded` → `stopped ESP and headless UI export`（`backend_work_budget.hpp`、`platform_host_macos.cpp:135-143,222-236`，永久停止不重启）；以及 `EquipmentManager: Get local controller failed (status 2): player object handle prerequisites are unavailable`。

工作区 `/Users/dupi/Desktop/自动驾驶系统`。改源码 → `cmake --build --preset macos-arm64 --target anomaly_core` → 把 `Anomaly/build-macos/bin/Anomaly/Anomaly.Core.dylib` 与 `Anomaly/profiles/nte/*.json` 拷到运行时目录 → 请用户重启游戏（Core 启动时加载一次）。sudo 读内存，密码由用户提供。上游参考在 `/tmp/Anomaly-upstream`（已克隆，不用联网）。

约束：工作区有大量未提交改动（`Anomaly/`、`Sources/`、`esp_tool/` 等），全部保留，禁止 commit / reset / checkout；不改游戏文件；禁止全屏/置顶/遮罩窗口实验；不用用户模型 Key；只改根因，不做无关重构；已排除的死胡同见 `02-task-goal.md`，不要重查。

验收：游戏重进世界后 `/var/tmp/aurora_char_v1` 存在且有数据、AuroraDrive 队伍面板显示角色；`diagnostics-summary.json` 无不可用 feature。汇报：根因(file:line) → 改动 → 构建/部署 → 实测证据。
