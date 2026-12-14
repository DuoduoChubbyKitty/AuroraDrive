# 纠正：游戏停在登录界面（2026-11-27 19:02）

## 推翻之前的判断

此前我说「账号已登录，游戏停在更新器地图等按进入游戏」。
**这个判断错了。**

## 证据：152 个 UserWidget 实例中存在完整登录界面组件

```
BPUI_Login_C            登录界面主控件
UI_Button_Login         登录按钮        Visibility = 4（可见）
UI_Button_AccountLogin  账号登录按钮    Visibility = 4（可见）
UI_Button_ChooseServer  选服务器按钮    Visibility = 4（可见）
UI_Button_Account       账号按钮        Visibility = 4（可见）
UI_Button_LogOut        退出登录按钮
UI_Button_QuitGame      退出游戏
PreDownloadView         预下载页        Visibility = 1（隐藏）
BPUI_UpdaterBG_C        更新器背景
```

关键对比：登录相关按钮 **Visibility = 4（可见）**，
而 `PreDownloadView` **Visibility = 1（隐藏）**。

→ 说明当前显示的是**登录界面**，不是更新器界面，也不是「已登录」。

## 为什么之前判断错

界面上那行「进入游戏」文字，我误以为是「已在游戏中、等待点击进入」。
实际它是登录界面上的按钮文案。

## 登录需要什么

登录相关按钮存在，但没有找到真实的 EditableText 输入框实例
（扫到的都是 `/Script/InputCore` 这类类定义）。
说明这个游戏大概率走**第三方 SDK 授权登录**（微信/账号中心/设备登录），
不是本地账号密码输入框。

包里有 14 个 SDK 映像 + `WMLaohuMacSDK.bundle`
（account_center / bind_phone / bind_email / login_weixin / login_token）。

## 结论

登录必须走游戏自带的授权流程，需要真实账号凭据。
纯内存操作无法凭空产生有效凭据。
