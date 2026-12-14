# 触发「进入游戏」的技术路径分析（2026-11-27 19:45）

## 已确认

### 1. 按钮点击委托的真实结构

`UI_Button_Login` 的 `OnButtonBaseClicked`（off=0x4c8）里有 1 个绑定：

```
委托项 @0x783a9636d0:
  +0x00  ObjectIndex    = 101629   → 解析出 0x7833534010 = UI_Button_Login 自己
  +0x04  SerialNumber   = 7735
  +0x08  FunctionName   = "HandleOnButtonClicked"
```

**即：点击处理函数是按钮自己的 `HandleOnButtonClicked`。**

### 2. UObject 类虚表（可用于定位 ProcessEvent）

```
UObject 类 = 0x12d267748
vtable     = 0x10fbc04e8
[ 0] 0x101168d58   [ 1] 0x101168d5c   [ 2] 0x10115d43c
[ 3] 0x10116649c   [ 4] 0x1013177b4   [ 5] 0x1010c1a4c
...
```

UE5 里 `ProcessEvent` 是 UObject 的虚函数，但**不确定具体槽位**。
盲调任何一个槽位都可能崩溃。

### 3. 二进制里没有符号

```
nm <二进制> | grep ProcessEvent   → 空
nm <二进制> | grep HandleOnButto  → 空
```

游戏被 strip 了，只能靠特征扫描或虚表索引推断。

## 风险清单

| 方案 | 崩溃风险 | 需要什么 |
| --- | --- | --- |
| 确认 ProcessEvent 槽位后调用 | 中（槽位错=必崩） | 知道确切槽位 |
| 直接调用按钮的 HandleOnButtonClicked | 高（需要正确构造 UFunction 调用） | ProcessEvent 或 native func 地址 |
| 跳转虚表某槽 | 极高（盲猜） | 无 |

## 结论

技术上可行，但**当前信息不足以安全执行**。
盲调虚表函数是拿用户进程当赌注，这不符合「验证后再操作」的原则。

需要先确定 ProcessEvent 的确切地址，再谈调用。
可用手段：
1. 从 UE5 源码知识推断槽位（ProcessEvent 通常是 UObject 虚表第 68 项左右，但版本相关）
2. 用特征码扫描函数体（比较 `mov w?, #0x400; tst/tbz` 模式）
3. 从 UFunction 对象的 Func 字段直接取 native 函数地址（如果它是 native 实现）
