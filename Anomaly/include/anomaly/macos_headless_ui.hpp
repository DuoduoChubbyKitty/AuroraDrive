#pragma once

#include "anomaly/sdk/anomaly_sdk.h"

namespace anomaly {

// macOS 无窗口（headless）UI 服务表。
//
// 用途：macOS 后端不创建任何窗口，也不初始化 ImGui/D3D/Metal，但插件 ABI
// 要求 `anomaly.ui` 可用（46 个 manifest 硬依赖它）。这张表满足服务解析
// （plugin_manager.cpp 的 UI 分支只要求表非空且 service_version 达标），
// 所有函数都给出合法实现：不绘制、不读非法指针、交互一律返回「未交互」。
//
// 语义边界：
//   · 窗口/控件调用只允许发生在插件 on_draw 内，与 Windows 实现一致；
//   · 控件类返回值恒为 0（未点击/未修改），插件据此走「无输入设备」路径，
//     不会误以为用户改了配置；
//   · 出参型函数（get_window_size / overlay_viewport_size / overlay_measure_text）
//     写入 0，调用方按「无可用尺寸」自行降级。
//
// 返回的表是进程生命周期的静态对象，调用方只读，不得释放。
[[nodiscard]] const AnomalyUiServiceV1* HeadlessUiServiceTable() noexcept;

// 启动 /aurora_ui_v1 导出通道（幂等）。失败不致命：headless UI 服务照常工作，
// 只是没有导出；再次调用会重试。
//
// 为什么需要显式入口：通道原本只在插件 begin_window 时懒启动
// （headless_ui_channel_runtime.cpp:296）。没有任何插件绘制窗口时那条路径
// 永远不执行，读端就看不到「已连接、等待插件数据」的状态。平台宿主在发布
// UI 服务之后调用本函数，让通道常驻发布空帧与心跳。
bool EnsureUiChannelStarted() noexcept;

}  // namespace anomaly
