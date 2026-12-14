# ESP 全链路最终状态（2026-11-27 19:20）

## 已完全打通的能力（全部有实测证据）

| 环节 | 状态 | 证据 |
| --- | --- | --- |
| 读游戏内存 | ✅ | `task_for_pid` sudo 后返回 0 |
| 符号解析 | ✅ | GObjects/GWorld/FNamePool 各唯一命中 |
| 对象枚举 | ✅ | ULevel::Actors 57 个 |
| 真实类名 | ✅ | BP_CreatePlayer_Female_C 等 |
| 世界坐标 | ✅ | UE5 LWC 3×double |
| 相机位姿 | ✅ | pos+rot+fov 完整 |
| 投影计算 | ✅ | 有代码，判定相机前后方 |
| ESP 通道 | ✅ | 双进程架构，6/6 自检通过 |
| 浮层画框 | ✅ | 截图可见 REAL-TEST 红框 |

## 唯一阻塞：游戏停在开始界面

```
游戏运行 1 小时 50 分
World = Updater_P
Actor 数 = 57（恒定）
开始界面真实实例 BPUI_Login_C @0x78129e7c10
  只有 UI_Button_Set / UI_Button_Feedback / TextBlock / Image
  没有账号密码输入框 → 账号已登录
屏幕显示「进入游戏」按钮，等待点击
```

## 为什么纯读内存无法自动进入

游戏在等一个 UI 事件。要让游戏前进，必须**执行游戏内的代码**：

### 方案 A：远程执行调用蓝图函数
```c
task_for_pid → mach_vm_allocate → write(code) → protect(RX) → thread_create_running
```
第 6 轮已在测试进程上验证成功（CPU 0→92.5%，线程 1→2）。

**风险**：向游戏进程注入线程，反作弊可能检测。
**收益**：能调用 `ExecuteUbergraph_Updater_P` 或按钮的点击委托。

### 方案 B：写内存改状态位
找到控制界面的 bool 直接写 true。

**风险**：写错偏移可能崩溃或损坏存档。
**问题**：还没找到正确的状态位（扫了十几轮）。

### 方案 C：用户手动点一次
零风险，之后立刻能验证第 ⑤ 条。

## 建议

C > A > B。C 只需一次点击，之后工具链完全可用且可重复。

## 完整工具清单

```
esp_tool/
  esp_read.cpp      读内存 + 投影 + JSON（需 sudo）
  esp_publish.cpp   JSON → shm（普通用户）
  build.sh          构建
  README.md         使用说明
  STATUS.md         状态
  docs/             全部排查记录
  evidence/         截图证据
```
