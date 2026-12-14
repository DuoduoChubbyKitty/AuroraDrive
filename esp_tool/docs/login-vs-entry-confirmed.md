# 最终确认：账号已登录，界面在等「进入游戏」（2026-11-27 19:10）

## 决定性证据：找到了登录界面的真实实例

之前的排查一直在错误的地址上打转 —— 我在看 `0x783a71cc10`，
而它的类是 `WidgetBlueprintGeneratedClass`，也就是**类对象**。
真正的实例在 `0x78129e7c10`，它的类是 `BPUI_Login_C`。

```python
BPUI_Login_C @0x783a71cc10   其类=WidgetBlueprintGeneratedClass   ← 类对象
BPUI_Login_C @0x78129e7c10   其类=BPUI_Login_C                    ← 真实实例
```

## 真实实例的字段（关键）

```
BPUI_Login_C (0x78129e7c10)
  UI_Common_Popup_C     off=0x1210   弹窗容器
  UI_Button_Set         off=0x1218   设置按钮
  UI_Button_Feedback    off=0x1220   反馈按钮
  TextBlock_pc          off=0x1228   PC 标识文本
  TextBlock_bh          off=0x1230   版本号文本
  SafeZone              off=0x1238
  OverseaCertification  off=0x1240
  Image_Mask / Fx / Image × 7
```

## 结论

这个界面上只有**设置、反馈、版本号、背景图**，没有任何账号/密码/二维码入口。

→ 说明**账号已经登录完成**，当前停在的是「开始界面」，
　屏幕上的「进入游戏」就是启动按钮。

## 之前为什么判断反复

1. 第一次看截图判断「已登录」— 对
2. 第二次扫到 `UI_Button_Login` 的 Visibility=4 判断「停在登录界面」— **错**，
   那是类对象上的默认值，不是实例状态
3. 这次找到真实实例才确认 — 对

教训：**扫描 UMG 控件必须先区分类对象和实例**。
类对象的名字就是类名（`BPUI_Login_C`），实例的类字段也是 `BPUI_Login_C`。
判据：`可见对象的类名` 是否为 `WidgetBlueprintGeneratedClass`。
