# CODEX HANDOFF — ROUND 2 — TEXT 3: 触发提示词（中文，直接复制给 Codex）

按顺序执行：先完整读 `r2-01-project-overview.md`（项目全貌），再完整读 `r2-02-task-goal.md`（任务目标），然后开始工作。

四项任务：①修网络定位回归（locate 通道又没数据了）；②ESP 通道发布与读取双侧限频 5Hz（能力 120Hz，限到 5：发布端 kPublishInterval→200ms、读端 espRefreshHz 默认→5）；③验证诊断面板 ESP 开关（持久化、立即生效、不回弹）；④内存读取全域深度性能优化（按 TEXT 2 第 4 节清单逐项测前后数字并实施）。

工作区 `/Users/dupi/Desktop/自动驾驶系统`。改 Anomaly 后 `cmake --build --preset macos-arm64 --target anomaly_core`，部署拷贝 Core dylib 与 profile 到 `~/Library/Application Support/AuroraDrive/observation-runtime/bin/Anomaly/`，改 Swift 后 `swift build -c release --disable-sandbox --scratch-path .build/scratch` 并替换四个产物（根 `AuroraDrive`、`AuroraDrive.app`、`AuroraDriveUI`、`AuroraDriveUI.app`）。改 profile/dylib 需重启游戏生效，需要时提示用户。sudo 读内存，密码由用户提供。

约束：所有现有未提交改动全部保留，禁止 commit/reset/checkout；不改游戏文件；禁止全屏/置顶/遮罩窗口实验；不用用户模型 Key；只改根因，不做无关重构；TEXT 2 已排除的方向不要重查。

验收：`/aurora_locate_v1` 有数据；ESP 发布与读取均 ≤5Hz；面板 ESP 开关可用；party=4、equipment=115、ESP 推进无回归；每项优化给出前后测量数字。汇报格式：根因(file:line) → 改动 → 构建/部署 → 实测证据。
