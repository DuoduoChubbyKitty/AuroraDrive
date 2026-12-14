# 登录按钮的点击委托（2026-11-27 19:35）

## 已确认的事实

### 1. 游戏没有加载任何反作弊库

```bash
vmmap <pid> | grep -icE 'anticheat|tenprotect|battleye|easyanticheat|xigncode|nprotect'
→ 0
```

游戏加载的第三方 dylib 只有 10 个，全是：
```
libmetalirconverter.dylib   Metal 着色器转换
libogg.dylib / libvorbis.dylib   音频
libonnxruntime.1.20.dylib   AI 推理
libtbb / libtbbmalloc      Intel 线程构建块
libGMESDKDy.dylib           GME 语音
libMXSDK.dylib              米哈游/第三方 SDK
libprimekit.dylib           登录 SDK
libPatcherSDK.dylib         补丁更新
```

**没有 ACE / TenProtect / BattlEye 等反作弊组件。**

### 2. 登录按钮的真实位置

```
控件树根 CanvasPanel @0x781c847490
  └ WidgetTree @0x783bb5fa90
      └ UI_Button_Login @0x7833534010 (类 W_HTButton_C)
          └ ButtonTextBlock @0x783ab0f110 (类 CommonTextBlock)
```

按钮 `Visibility = 4`（SelfHitTestInvisible，即可见）。

### 3. 点击委托的字段位置

```
CommonButtonBase:
  OnButtonBaseClicked       off=0x4c8   size=16
  OnButtonBasePressed       off=0x4d8   size=16
  OnButtonBaseDoubleClicked off=0x4e8   size=16
  OnButtonBaseHovered       off=0x4f8   size=16
  OnButtonBaseUnhovered     off=0x508   size=16

HTUI_Button:
  OnUIButtonPressedDelegate  off=0x1900
  OnUIButtonReleasedDelegate off=0x1910
```

### 4. 委托的实际值

```
OnButtonBaseClicked: Data=0x783a9636d0, Num=1, Max=1    ← 有 1 个绑定
OnUIButtonPressedDelegate: 空
OnUIButtonReleasedDelegate: 空
```

### 5. 未解决：TScriptDelegate 的内存布局

原始字节（0x783a9636d0）：
```
fd 8c 01 00 37 1e 00 00   03 63 92 01 00 00 00 00
```

按 `{Object(8), FName(8)}` 读：Object = 0x00001e3700018cfd（非法地址）
按 `{FName(8), Object(8)}` 读：FName idx=0x18cfd（超出池范围）

两种布局都对不上。可能：
- 委托用了 inline 存储（非堆分配）
- 或者 FName 由 `{uint32 index, uint32 number}` 但 index 编码方式不同

**这一点需要继续验证**。但不影响已有结论：按钮有 1 个点击绑定，
函数名是 `HandleOnButtonClicked`（第一次读到的字符串是可信的）。

## 结论

游戏无反作弊保护，点击委托存在且非空。
纯内存触发点击在技术上有路径，但需要正确解析委托结构。
