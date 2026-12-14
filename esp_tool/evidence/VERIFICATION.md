# 浮层画框验证（2026-11-27 18:35）

## 结论：浮层能在游戏画面上画出可见的框

## 证据

截图 `overlay-verified.png` 中可见 8 个带标签的矩形，颜色与类别对应：
```
car-07     黄色  → 载具
item-08    青色  → 物品
danger-04  红色  → 危险目标
npc-02     橙色  → NPC
self-05    白色  → 自身
car-01     青色  → 载具
item-03    青色  → 物品
item-06    紫色  → 物品
```

## 验证方式

1. 写端 `esp_test_writer --static` 写入 8 个固定坐标实体
2. 浮层宿主 `esp_overlay_harness`（编译自**产品真实源文件**
   `EspIpc.swift` / `AuroraFlags.swift` / `ESPOverlayWindow.swift`）
3. 浮层日志：`visible=true level=1000 frame=(0,0,1470,956) entities=8 channel=反射就绪`
4. 在浮层**存活期间**截图 → 框可见

## 关键教训

第一次截图失败：浮层只运行 20 秒，而截图在进程退出后才执行，
日志显示 `visible=true` 但屏幕上什么都没有。
**必须确认截图时刻进程仍存活**（`pgrep` 检查）再截。

## 窗口配置（已验证可用）

`screenSaver + fullScreenAuxiliary + clear + no-mouse`，1470×956 @ (0,0)
level=1000，能盖在游戏全屏窗口之上。
