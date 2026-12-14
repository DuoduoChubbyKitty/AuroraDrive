# 阻塞分析：游戏为何停在 Updater_P（2026-11-27 19:05）

## 已排除的假设（每条都有证据）

### 1. 不是「等网络」
```
游戏进程 socket: 只有 TCP 127.0.0.1:52001/52002 (LISTEN)
外网连接数: 0
```
之前 `netstat` 看到的那些 112.53.x.x / 116.205.x.x 是**其他程序**的连接，
`lsof -a -p <游戏PID> -i` 精确过滤后游戏没有任何外网连接。

### 2. 不是「卡在加载」
```
游戏 RSS 稳定 434MB，CPU 56%，主线程在 UE 主循环
GameInstance 内无 Loading/Pending/Transition/Travel 类对象
```

### 3. 不是「有弹窗挡住」
所有 UserWidget 的 Visibility 都是 4（可见），但 `ExitButton` / `UpdateButton`
这些是更新器界面的旧实例，不是当前遮挡物。

### 4. 不是「账号未登录」
内存里扫到的 `AccessToken` / `PlayerId` 全部是 UE 引擎文档字符串：
```
"OAuthAccessTokenEnvOverride: The name of a command line switch..."
"args: bIncludeActions, bIncludeChildren, bIncludeInactive, LocalPlayerId..."
```
本地化资源键 `S-5701_NickName` 也不是玩家名。

### 5. 不是「等服务器列表」
`HTGameMode.HasGetServersFinish` / `HasGetRankServersFinish` 连续 10 秒恒为 0，
不变化。在更新器模式下这两个字段本来就不置位。

## 当前状态的准确描述

游戏**已经达到稳态**：
- World = `Updater_P`（更新器地图）
- MatchState = `InProgress`（更新器自己的游戏模式在正常运行）
- 57 个 Actor，其中 2 个是角色创建预览（`BP_CreatePlayer_Female_C` / `Male_C`）
- 画面是 **UI 视频**（79 Video / 38 MediaPlayer 实例，7.5 秒循环）
- 场景静止（相机 3.5 秒位移 = 0），但画面在变

## 结论

游戏在等**用户按「进入游戏」**。这不是缺陷，是设计。

要通过内存绕过，只能：
1. 远程执行代码调用蓝图函数（已验证技术可行，但会往游戏进程注入线程）
2. 或者找到 UI 按钮的点击处理函数并调用（同样需要远程执行）

两条路都需要用户授权，因为会往游戏进程写内存并执行代码。
