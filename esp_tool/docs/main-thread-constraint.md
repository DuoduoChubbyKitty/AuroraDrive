# 主线程约束：为什么不能简单注入调用（2026-11-27 19:50）

## 核心技术障碍

UE 的 UI 与关卡切换函数**必须在游戏主线程执行**。从注入的新线程直接调用会崩溃。

### 证据：函数实现里的引擎状态访问

`UHTUI_Button::DoClickEvent()` @0x10ac91ed0：
```asm
10ac91f14: bl  UWorld::GetGameViewport()        ; 访问全局世界
10ac91f50: bl  UHTGameViewportClient::IsDisableInput()
```
这些都依赖主线程的 GEngine/GWorld 状态和渲染上下文。

`UHTUI_Button::NativeOnClicked()` @0x10ac911e8：
```asm
10ac91204: ldr x8, [x0, #0x1b50]   ; 前置：必须非空
10ac91208: cbz x8, +0xcc            ; 空则直接返回
```
实测该字段 = 0，**调用不会产生任何效果**。

## 两个前置条件的实测值

| 函数 | 前置字段 | 当前值 | 结论 |
| --- | --- | --- | --- |
| `NativeOnClicked` | `this+0x1b50` | **0（空）** | 调用后直接返回，无效果 |
| `DoClickEvent` | `this+0x1b59` | **1（满足）** | 会执行，但需主线程 |

## 主线程信息

```
游戏线程总数：58-59
主线程索引：0
初始 pc：0x18fb1cc20（libsystem，等待状态）
```

## 可行的执行方式

### 方式 A：挂起主线程 → 改 pc → 恢复（危险）
```
thread_suspend(main)
thread_set_state(main, pc=payload, sp=新栈)
thread_resume(main)
```
**风险**：如果 payload 不等价于原 pc 位置的继续执行，主线程会崩。
需要保存完整寄存器上下文并在 payload 末尾恢复。

### 方式 B：往主线程的 RunLoop 队列投递任务（安全但需要引擎接口）
需要调用 UE 的 `AsyncTask(GameThread, ...)` 或 Slate 的 tick 队列。
同样需要先能执行代码才能调用，形成鸡生蛋。

### 方式 C：修改 UMG 状态，让游戏自己认为按钮被点击
找到 CommonButtonBase 的 `bIsPressed` / Slate 的点击状态字段，
写入后让 Slate 的 Tick 自己去处理。
**这是唯一不需要主线程执行的路径。**

## 结论

方式 C 最有希望：Slate 每帧会检查按钮的按下状态，
如果我们把状态位改成「已按下」，下一帧 Slate 自己会触发点击。

需要找到：
1. `UCommonButtonBase` 里表示按下的字段
2. Slate 层 `SButton` 的 `IsPressed` 状态
