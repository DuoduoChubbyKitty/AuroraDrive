#pragma once

// ============================================================================
//  headless_ui_channel_runtime.hpp — headless UI 状态登记与发布（内部头文件）
//
//  【为什么需要「登记表」而不是「每次 begin_window 就发一帧」】
//    PluginManager::Draw() 在一次调用里按顺序绘制**所有**插件，每个插件各调
//    一次 begin_window/end_window。若在每个 end_window 只发布"当前这个窗口"，
//    后画的插件会把先画的覆盖掉，前端永远只看到最后一个插件。
//    因此这里维护一张按「插件 ID + 窗口标题」索引的登记表：每个插件更新自己
//    那一行，发布时把**所有最近出现过的窗口**整体发出去。
//
//  【插件卸载 / 窗口关闭怎么消失】
//    没有"帧结束"钩子可挂（plugin_manager 不回调 UI 服务），所以用**超时**
//    判定：某窗口超过 kWindowTtlSeconds 没有被再次 begin_window，就从登记表
//    移除，下一帧自然不再出现。代价是最多晚 kWindowTtlSeconds 秒消失；
//    收益是不需要改 src/plugin/ 与 src/platform/macos/（本任务文件边界）。
//
//  【线程模型】
//    · BeginWindow/EndWindow/控件调用：只在 Render 线程（plugins->Draw 内）发生；
//    · 心跳线程：每 20ms 刷新 heartbeat，并清理超时窗口；
//    · 两者用一把互斥锁串行，写端 Writer 本身不加锁（由本模块保证串行）。
// ============================================================================

#include "anomaly/ui_channel_writer.hpp"

#include <string_view>

namespace anomaly::headless_ui {

/// 启动通道（幂等）。打不开共享内存不算失败：headless UI 服务照常工作，
/// 只是没有导出。返回是否成功建立通道。
bool EnsureStarted() noexcept;

/// 关闭通道并停止心跳线程（仅测试与优雅退出使用；宿主不强制调用，
/// 进程退出时由内核回收）。
void Stop() noexcept;

/// 以下三个在 Render 线程调用。BeginWindow 的 raw_title 是宿主改写过的标题
/// （含 `###anomaly-plugin:<hex>` 后缀），插件 ID 从中还原。
void BeginWindow(std::string_view raw_title, bool open_state) noexcept;
void EndWindow() noexcept;
void EmitControl(ui_channel::FrameControl control) noexcept;

}  // namespace anomaly::headless_ui