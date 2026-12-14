// macOS 的纯后端平台宿主，对应 Windows 版 src/ui/platform_host.cpp 中的 RunPlatform。
//
// 为什么是"后端循环"而不是空实现：
// Windows 版 RunPlatform 除了开窗，还承担一件事——把 Core 变成一个长期存活的宿主，
// 在它的生命周期里加载插件、周期性驱动插件回调、并在收到停止请求时有序卸载。如果
// macOS 版只写个 `return;`，Core 会"启动成功但什么也不做"，插件永远不会加载，
// AnomalyStart 返回后进程立刻空转。那不是移植，是掩盖。
//
// 本实现刻意不做的事（用户硬约束）：
//   - 不创建任何窗口、不初始化 ImGui/D3D、不触碰 AppKit。GUI 由 AuroraDrive 负责，
//     而且用户明令禁止任何全屏/置顶覆盖窗口。
//   - 不实现 PlatformWindowAppearance 相关的外观/主题逻辑（那是窗口的属性）。
//
// 保留的能力（与 Windows 版在 platform_visible=false 时的行为对齐）：
//   - 插件由 anomaly.plugin.host 服务（PreparePluginHost -> PluginManager::LoadAll）
//     加载并发布；本循环不再重复加载，否则会撞出 duplicate plugin id；
//   - 周期性驱动 lifecycle/game 两个 dispatcher 域，让插件的 Update 回调真的跑起来；
//   - 响应 stop_token：请求停止后跳出循环并卸载插件，返回前完成清理；
//   - 通过 Core 的异步日志队列记录宿主生命周期。

#include "platform_host.hpp"
#include "backend_work_budget.hpp"
#include "../../ui/headless_ui_channel_runtime.hpp"

#include "anomaly/adapter_service_registry.hpp"
#include "anomaly/macos_headless_ui.hpp"
#include "anomaly/sdk/anomaly_sdk.h"
#include "anomaly/structured_logger.hpp"
#include "anomaly/ue5_nte_adapter.hpp"
#include "plugin_manager.hpp"

#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <os/log.h>
#include <string>
#include <thread>

namespace ue5mem {
namespace {

// 后端循环的 tick 间隔。Windows 版由渲染帧率驱动（约 60fps）；纯后端没有渲染帧，
// 用一个固定节拍驱动插件回调。1ms 太紧会让 idle 占用升高，16ms 与 60fps 对齐，
// 让插件的"每帧一次"语义在无界面时保持接近。
constexpr auto kBackendTickInterval = std::chrono::milliseconds(16);

// 停止时的插件卸载预算。与 Core 的 StopForRuntime 默认值一致，避免两边语义分叉。
constexpr auto kPluginStopTimeout = std::chrono::milliseconds(1000);

void AppendBackendLog(const PlatformDiagnostics& diagnostics, std::string message,
                      anomaly::LogLevel level = anomaly::LogLevel::Info) {
    if (diagnostics.logger != nullptr) {
        anomaly::LogDetails details;
        details.thread_domain = anomaly::LogThreadDomain::Worker;
        static_cast<void>(diagnostics.logger->Log(level, "platform-macos", std::move(message), std::move(details)));
    } else if (level >= anomaly::LogLevel::Error) {
        os_log_error(OS_LOG_DEFAULT, "Anomaly platform: %{private}s", message.c_str());
    }
}

}  // namespace

// 内存探测运行时（src/platform/macos/memory_probe_runtime.cpp）。
// 放在这里声明而不是新头文件：它只有本文件这一个消费者，加头文件是过度抽象。
bool StartMemoryProbeRuntime(std::filesystem::path profile_directory,
                             std::filesystem::path vtable_path,
                             anomaly::ProfileResolutionSnapshot resolution,
                             std::shared_ptr<anomaly::macos::BackendWorkBudget> budget);
void StopMemoryProbeRuntime();

void RunPlatform(
    const std::filesystem::path& root,
    const AnalyzerConfig& config,
    std::stop_token stop_token,
    anomaly::CoreMemoryServices memory_services,
    std::shared_ptr<anomaly::Ue5NteAdapter> adapter,
    PlatformDiagnostics diagnostics,
    std::shared_ptr<PluginManager> plugins,
    PlatformWindowAppearance appearance) {
    static_cast<void>(config);
    static_cast<void>(memory_services);
    static_cast<void>(appearance);
    auto work_budget = std::make_shared<anomaly::macos::BackendWorkBudget>();

    AppendBackendLog(diagnostics, "backend host started (no window, no GUI)");

    // The backend consumes player/combat snapshots even when no plugins are enabled.
    // Query through the registry so the adapter observes the usual sampling demand.
    const bool player_requested = anomaly::ProcessAdapterServices().Query(
        ANOMALY_NTE_PLAYER_SERVICE_V1_ID, ANOMALY_NTE_PLAYER_SERVICE_V1_VERSION) != nullptr;
    const bool combat_requested = anomaly::ProcessAdapterServices().Query(
        ANOMALY_NTE_COMBAT_SERVICE_V1_ID, ANOMALY_NTE_COMBAT_SERVICE_V1_VERSION) != nullptr;
    AppendBackendLog(diagnostics,
        "snapshot services requested player=" + std::to_string(player_requested) +
        " combat=" + std::to_string(combat_requested));

    // 启动内存探测。**必须在插件宿主检查之前**：探测只依赖 profile 与
    // mach_vm 读取，与插件宿主无关。早期把它放在 plugins==nullptr 的早退之后，
    // 结果是「没有插件宿主时探测永远不启动」——一个会让整条读内存链路
    // 静默失效的顺序错误。
    const std::filesystem::path profile_directory = root / "profiles" / "nte";
    const std::filesystem::path vtable_path = profile_directory / "nte-class-vtables.json";
    if (adapter != nullptr &&
        StartMemoryProbeRuntime(profile_directory, vtable_path, adapter->Resolution(), work_budget)) {
        AppendBackendLog(diagnostics, "memory probe runtime started");
    } else {
        AppendBackendLog(diagnostics,
                         "memory probe runtime not started");
    }

    if (plugins == nullptr) {
        // 与 Windows 版一致：没有插件宿主就没有需要驱动的生命周期。
        // 但探测已经启动，它自己会持续维护对象计数。
        AppendBackendLog(diagnostics, "no plugin host; stopping memory probe");
        StopMemoryProbeRuntime();
        return;
    }

    // 插件已由 anomaly.plugin.host 服务（PreparePluginHost）加载并发布：本函数只会在
    // PluginHostSnapshot 非空时走到这里，而快照在 LoadAll 之后才发布。此处不能再调
    // LoadAll——它不是幂等的，第二次会把已入列的 id 撞成 duplicate plugin id，并让
    // 第一个实例留在 waiting-for-service 上白等。
    AppendBackendLog(diagnostics, "plugins already loaded by plugin host service");

    auto plugin_mutex = std::make_shared<std::mutex>();
    if (adapter != nullptr) {
        // 采样开销上报：OnGameTick 内部的刷新跑在 SetTickCallback 之外，原先不在
        // BackendWorkBudget 的采样窗口里，熔断看不到它。这里把它接进来，使 500 µs
        // 的单次上限能对真实的游戏主线程开销生效。
        adapter->SetTickCostObserver([work_budget](std::chrono::microseconds cost) {
            // 采样已经在游戏主线程上花掉了这段时间，这里只把它记进预算，
            // 让 500 µs 的单次上限与每秒上限能覆盖这条路径。
            work_budget->ChargeMeasured(cost);
        });
        adapter->SetWorkSuppressedQuery([work_budget] {
            // 熔断后本 tick 跳过全部采样，直到预算窗口翻页。
            return work_budget->Exceeded() != anomaly::macos::BackendWorkBudget::Reason::None;
        });
        adapter->SetTickCallback([plugins, plugin_mutex, work_budget, game_pump = diagnostics.game_pump](double delta) {
            const anomaly::macos::BackendWorkBudget::Sample sample(*work_budget, true);
            if (game_pump) static_cast<void>(game_pump());
            std::scoped_lock lock(*plugin_mutex);
            plugins->GameUpdate(delta);
        });
    }

    // 挂载 headless UI 服务，对应 Windows 版 src/ui/platform_host.cpp:9327-9332：
    // 那里在 InitializePlatformUi 之后、进入渲染循环之前，于 plugin_mutex 下发布
    // HostUiServiceTable()。这里保持同样的相对顺序：先装好 tick 回调，再发布服务。
    // macOS 没有窗口/ImGui，发布的是一张不绘制、交互一律返回「未交互」的表
    // （src/ui/headless_ui_service_macos.cpp），使 46 个硬依赖 `anomaly.ui` 的
    // 插件不再停在 waiting-for-service。
    //
    // 必须在循环开始前发布：SetUiService 会重试仍在等待服务的插件（plugin_manager.cpp:6391），
    // 若等服务发布后再进循环，第一批 on_draw 会白白错过一轮。
    {
        std::scoped_lock lock(*plugin_mutex);
        plugins->SetUiService(anomaly::HeadlessUiServiceTable());
    }
    AppendBackendLog(diagnostics, "headless ui service published");

    // 导出通道常驻启动，不能只靠插件 begin_window 的懒启动：没有插件绘制窗口
    // （或插件全部处于 waiting-for-service）时那条路径永不执行，AuroraDrive 就
    // 看不到「已连接、等待插件数据」的状态，只会显示读端自己的「未连接」。
    // 通道本身发空帧（kFlagNoFrame + 心跳），语义与读端「已连接但无数据」一致。
    // 失败不阻断宿主：EnsureStarted 内部已兜住异常；插件之后首次 begin_window
    // 仍会走既有的懒启动重试。
    if (anomaly::EnsureUiChannelStarted()) {
        AppendBackendLog(diagnostics, "ui channel started");
    } else {
        AppendBackendLog(diagnostics, "ui channel not started (export disabled)");
    }

    std::uint64_t draw_frames{};
    const auto pump_callbacks = [&] {
        const anomaly::macos::BackendWorkBudget::Sample sample(*work_budget);
        // game_pump 由 Core 注入，负责在正确的线程上排空 Game 域的派发队列。
        // 没有注入时（例如诊断模式）跳过，不制造空指针调用。
        if (adapter == nullptr && diagnostics.game_pump) {
            static_cast<void>(diagnostics.game_pump());
        }
        // profile hook 的重试是"跑过一次就 settled"的一次性动作；用回调返回值
        // 决定是否继续轮询，避免每 tick 都重复调用同一个已完成的动作。
        if (diagnostics.retry_profile_hooks) {
            if (diagnostics.retry_profile_hooks()) {
                diagnostics.retry_profile_hooks = nullptr;
            }
        }
        const auto maintenance = [plugins, plugin_mutex] {
            plugins->RunLifecycleOperation(*plugin_mutex, [plugins] {
                static_cast<void>(plugins->MaintenancePluginState());
            });
        };
        if (diagnostics.lifecycle_invoke) {
            static_cast<void>(diagnostics.lifecycle_invoke(maintenance));
        } else {
            maintenance();
        }
        // 绘制泵：与 Windows 版 src/ui/platform_host.cpp:9393-9438 对齐——同一帧内
        // 先 MaintenancePluginState、再 plugins.Draw(...)，两者都在 plugin_mutex 下
        // 串行，保证插件状态在「维护」与「回调」之间不被并发改写（include/plugin_manager.hpp:206-220
        // 明确要求宿主把 Draw 与 GameUpdate/Maintenance 串行化）。
        //
        // 与 Windows 的差异只有一处：Windows 传 ImGui::GetCurrentContext()，macOS
        // 没有任何图形上下文，因此传 nullptr。PluginManager::Draw 的第一行就是
        // (void)imgui_context（src/plugin/plugin_manager.cpp:6263），不依赖真实上下文。
        //
        // 没有 UI 服务时这里安全地什么都不做：Draw 对 ui_service_ == nullptr 的插件
        // 逐个 continue（src/plugin/plugin_manager.cpp:6334-6335）。副作用是
        // draw_metrics 会记录每次回调耗时，正是「泵真的在转」的观测面。
        if (work_budget->Exceeded() != anomaly::macos::BackendWorkBudget::Reason::None) return;
        std::scoped_lock lock(*plugin_mutex);
        if (work_budget->Exceeded() == anomaly::macos::BackendWorkBudget::Reason::None) {
            plugins->Draw(nullptr);
            ++draw_frames;
        }
    };

    // Apply the budget at the end of the work that incurred it, before sleeping.
    bool optional_stopped = false;
    std::mutex wait_mutex;
    std::condition_variable_any wake;
    std::unique_lock wait_lock(wait_mutex);
    auto next_tick = std::chrono::steady_clock::now();
    while (!stop_token.stop_requested()) {
        pump_callbacks();
        const auto reason = work_budget->Exceeded();
        if (!optional_stopped && reason != anomaly::macos::BackendWorkBudget::Reason::None) {
            optional_stopped = true;
            anomaly::headless_ui::Stop();
            StopMemoryProbeRuntime();
            AppendBackendLog(diagnostics,
                reason == anomaly::macos::BackendWorkBudget::Reason::Cpu
                    ? "CPU budget exceeded; stopped ESP and headless UI export"
                    : "game callback exceeded 0.5 ms; stopped ESP and headless UI export",
                anomaly::LogLevel::Error);
        }
        next_tick += kBackendTickInterval *
            (1 + (std::chrono::steady_clock::now() - next_tick) / kBackendTickInterval);
        wake.wait_until(wait_lock, stop_token, next_tick, [] { return false; });
    }

    // 有序收尾：停止插件并等待它们退到安全点。StopForRuntime 返回 false 表示有
    // 插件被隔离（模块映射被保留），这不是本函数的失败，日志记录即可——与
    // Windows 版把隔离视为"已停止"的判定保持一致。
    AppendBackendLog(diagnostics, "stop requested; stopping memory probe");
    // 绘制泵的真实运行证据：本进程生命周期内 Draw 被调用过多少次。0 说明主循环
    // 一次都没转（停止信号在启动前就到达），非 0 说明泵按 16ms 节拍持续工作。
    AppendBackendLog(diagnostics, "draw frames pumped=" + std::to_string(draw_frames));
    if (!optional_stopped) anomaly::headless_ui::Stop();
    StopMemoryProbeRuntime();
    if (adapter != nullptr) static_cast<void>(adapter->ClearTickCallback());
    AppendBackendLog(diagnostics, "unloading plugins");
    const bool clean = [&] {
        std::scoped_lock lock(*plugin_mutex);
        // 与 Windows 版 src/ui/platform_host.cpp:9148 对齐：撤销 UI 服务发布发生在
        // 停止插件之前，且在同一把 plugin_mutex 下，避免 Draw 线程在撤表后仍读到它。
        plugins->SetUiService(nullptr);
        return plugins->StopForRuntime(kPluginStopTimeout);
    }();
    AppendBackendLog(diagnostics,
        clean ? "plugins stopped cleanly"
              : "at least one plugin generation was quarantined",
        clean ? anomaly::LogLevel::Info : anomaly::LogLevel::Error);
    AppendBackendLog(diagnostics, "backend host exiting");
}

void RunEmbeddedPlatform(
    const std::filesystem::path& root,
    const AnalyzerConfig& config,
    std::stop_token stop_token,
    anomaly::CoreMemoryServices memory_services,
    std::shared_ptr<anomaly::Ue5NteAdapter> adapter,
    PlatformDiagnostics diagnostics,
    std::shared_ptr<PluginManager> plugins) {
    // "嵌入式"在 Windows 上指的是把界面嵌进游戏窗口（绝不创建独立窗口）。macOS
    // 版两者都是无窗口后端，因此直接复用同一条循环，避免两套行为漂移。
    AppendBackendLog(diagnostics, "embedded request mapped onto backend loop");
    RunPlatform(root, config, stop_token, std::move(memory_services),
                std::move(adapter), std::move(diagnostics), std::move(plugins), {});
}

}  // namespace ue5mem
