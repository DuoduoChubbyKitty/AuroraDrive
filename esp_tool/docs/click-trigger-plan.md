# 触发「进入游戏」的完整技术路径（2026-11-27 19:40）

## 突破：找到 native 点击函数，不需要 ProcessEvent

### 1. 二进制符号完整（推翻之前判断）

之前我用错路径（`Contents/UE/HT/Binaries/Mac/异环`），导致 `nm` 返回 0。
真实路径是 `Contents/MacOS/异环`，**230 万个符号完整保留**。

```bash
nm "/Volumes/游戏/Applications/异环_nosandbox.app/Contents/MacOS/异环" | wc -l
→ 2301257
```

### 2. 关键函数地址

```
__ZN7UObject12ProcessEventEP9UFunctionPv   @0x10121592c   （备用）
__ZN12UHTUI_Button14CallClickEventEv       @0x10ac8f2e4
__ZN12UHTUI_Button12DoClickEventEv         @0x10ac91ed0   ← 主入口
```

### 3. DoClickEvent 的反汇编（节选）

```asm
10ac91ed0: sub  sp, sp, #0x120
10ac91f10: ...
10ac91ef4: ldrb w8, [x21, #0xb59]     ; this+0x1b59 前置条件
10ac91ef8: cmp  w8, #0x1
10ac91efc: b.ne +0xc8                  ; != 1 就退出
...
10ac91f14: bl   UWorld::GetGameViewport   ; 检查视口
10ac91f50: bl   UHTGameViewportClient::IsDisableInput
```

### 4. 前置条件已满足

```
按钮+0x1b59 = 1   ✓ 满足，会执行点击
按钮+0x17f1 = 0   （CallClickEvent 会把它设为 1）
```

### 5. 调用方式

```
this  = 0x7833534010  (UI_Button_Login)
func  = 0x10ac91ed0   (UHTUI_Button::DoClickEvent 运行时代址)
```

运行时代址 = 静态地址 - 0x100000000 + 实际基址

## 风险

| 项 | 评估 |
| --- | --- |
| 反作弊 | 无（严格匹配 0 个） |
| 崩溃可能 | 低——调用的是游戏自己的点击函数，前置条件满足 |
| 需要写内存 | 是（远程注入代码页） |
| 可恢复 | 崩溃后重启游戏即可 |

## 为什么要这么做

目标第 ① 条要求「程序自己能启动游戏并自动进入游戏世界，不靠人工点按钮」。
这是唯一的实现路径。
