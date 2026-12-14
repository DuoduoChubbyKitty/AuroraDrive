#pragma once

#include "anomaly/adapter_service_registry.hpp"
#include "anomaly/sdk/anomaly_sdk.h"
#include "anomaly/symbol_resolver.hpp"
#include "anomaly/ue5_object_lookup.hpp"
#include "anomaly/ue5_process_event.hpp"
#include "anomaly/nte_navigation_input_policy.hpp"

// 非 Windows 平台改用项目内的 Win32 类型兼容层（定宽别名 + 同值常量），
// 避免把 <Windows.h> 传染给每个包含本头的 TU；平台实现见 src/platform/macos/。
#if defined(_WIN32)
#include <Windows.h>
#else
#include "anomaly/win32_compat.hpp"
#endif

#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>

namespace anomaly {

struct NteSnapshotSamplingOptions {
    // 采样间隔以 tick 计。这些默认值直接决定游戏主线程每帧要付多少次跨进程读取，
    // 所以只有"必须逐帧跟随"的项才允许是 1：
    //   player —— 本地玩家位置/朝向，ESP 与导航每帧都要用，保持逐帧。
    //   entity —— 世界实体枚举，开销随对象数增长；隔 1 帧（约 16 ms）对浮层无感。
    //   combat / skill —— 战斗与技能面板，6 帧（约 100 ms）足够。
    //   actor —— 反射对象表，60 帧（约 1 s）足够。
    std::uint32_t player_tick_interval{1};
    std::uint32_t entity_tick_interval{2};
    std::uint32_t combat_tick_interval{6};
    std::uint32_t skill_tick_interval{6};
    std::uint32_t actor_tick_interval{60};
};

struct NteCombatDiagnosticsSnapshot {
    bool damage_event_layout_ready{};
    bool combat_available{};
    bool combat_partial{};
    std::uint32_t process_event_binding_mask{};
    std::uint64_t damage_floaties_call_count{};
    std::uint64_t monster_damage_call_count{};
    std::uint64_t player_damage_queue_call_count{};
    std::uint64_t damage_widget_call_count{};
    std::uint64_t buff_call_count{};
    std::uint64_t crit_query_call_count{};
    std::uint64_t crit_query_success_count{};
    std::uint64_t crit_true_count{};
    std::uint64_t native_call_count{};
    std::uint64_t captured_event_count{};
    std::uint64_t dropped_count{};
    std::uint64_t attacker_resolution_failure_count{};
    std::uint64_t victim_resolution_failure_count{};
    std::uint64_t source_resolution_failure_count{};
    std::uint64_t saved_trigger_skill_mapping_count{};
    std::uint64_t trigger_ability_handle_mapping_count{};
    std::uint64_t damage_source_mapping_failure_count{};
    std::uint64_t delayed_damage_name_completion_count{};
    std::uint64_t combat_sample_sequence{};
    std::uint64_t world_pointer{};
    std::uint64_t player_pawn{};
    std::uint64_t combat_character_id{};
    std::uint64_t combat_character_generation{};
    std::uint32_t combat_refresh_failure{};
    std::uint64_t reflection_fault_count{};
    std::uintptr_t last_reflection_fault_function{};
    std::uint32_t last_reflection_fault_code{};
};

inline constexpr std::size_t kNteCombatExecFunctionCapacity = 14;

struct NteCombatExecFunctionTarget {
    std::uintptr_t function{};
    std::uintptr_t target{};
};

struct NteCombatExecFunctionTargetsSnapshot {
    std::array<NteCombatExecFunctionTarget, kNteCombatExecFunctionCapacity> entries{};
    std::size_t count{};
    bool discovery_complete{};
};

// Internal owned account observation; never contains live engine pointers.
// Canonical text, accepted width and the source priority are profile-driven and
// belong to the adapter, so this only carries the sampled values.
struct NteAccountSample {
    std::uint64_t hud_value{};
    std::uint64_t replicated_value{};
    [[nodiscard]] bool SourcesDisagree() const noexcept {
        return hud_value != 0 && replicated_value != 0 && hud_value != replicated_value;
    }
};

class Ue5NteAdapter final {
public:
    using TickCallback = std::function<void(double)>;
    // Invocation boundary for the separately verified generic UE5 ProcessEvent capability.
    // Tests inject this seam; production derives it from the active Profile and ABI validator.
    // It must never fall back to a Pawn vtable slot.
    using ProcessEventInvoker = Ue5ProcessEventInvoker;
    using ObjectLookup = Ue5ObjectLookup;

    Ue5NteAdapter(
        BuildFingerprint fingerprint,
        BuildProfile profile,
        ProfileResolutionSnapshot resolution,
        std::shared_ptr<const SymbolMemory> memory,
        AdapterServiceRegistry& services = ProcessAdapterServices(),
        NteSnapshotSamplingOptions sampling = {},
        FeatureLayoutValidatorRegistry feature_layout_validators = {},
        // Mutation services remain default-deny until the current module's ABI
        // and reflection validators supply an invocation bridge.
        ProcessEventInvoker process_event_invoker = {},
        ObjectLookup object_lookup = {},
        std::shared_ptr<NteNavigationInputPolicy> navigation_input_policy = {});
    ~Ue5NteAdapter();

    Ue5NteAdapter(const Ue5NteAdapter&) = delete;
    Ue5NteAdapter& operator=(const Ue5NteAdapter&) = delete;

    [[nodiscard]] bool Start(
        bool framework_hook_ready,
        bool ahud_hook_ready = false,
        bool process_event_hook_ready = false);
    // Republishes services after framework hooks only came up later than Start. Every flag
    // may only turn from false to true, and already published tables stay untouched, so this
    // is safe to call repeatedly instead of restarting the adapter (which would revoke and
    // republish every service table and disturb loaded plugins).
    [[nodiscard]] bool AttachHooks(
        bool framework_hook_ready,
        bool process_event_hook_ready,
        bool actor_process_event_ready);
    // Closes cached service tables, detaches callbacks, and revokes registry
    // entries before draining state/callback work. Callback target destruction
    // is deferred off the lifecycle caller. A false result keeps the generation
    // in stopping state until a later successful Stop call.
    bool Stop(
        std::chrono::milliseconds timeout = std::chrono::seconds(5)) noexcept;
    void SetTickCallback(TickCallback callback);
    // 每次 OnGameTick 的采样工作完成后回调一次，参数是本次 tick 采样花的墙钟时间。
    // 平台层用它把游戏主线程的真实开销接进 BackendWorkBudget，使既有的
    // 500 µs 熔断能覆盖这条路径（此前它只包住 game_pump 与插件 GameUpdate）。
    // 适配器本身不认识平台预算类型，只上报耗时，保持 src/game/ 不依赖平台层。
    using TickCostObserver = std::function<void(std::chrono::microseconds)>;
    void SetTickCostObserver(TickCostObserver observer);
    // 平台层注入的"是否已熔断"查询。返回 true 时适配器本 tick 不再做任何采样刷新，
    // 只保留最小必要工作，等预算窗口过去后自动恢复。这是熔断真正生效的关键：
    // 只记账不停止，游戏主线程的负担不会下降。
    using WorkSuppressedQuery = std::function<bool()>;
    void SetWorkSuppressedQuery(WorkSuppressedQuery query);
    // Removes the callback immediately, then waits for already-entered game
    // ticks. A finite timeout returns false while the callback is still in
    // flight; the callback has nevertheless been detached and will not be
    // entered by a later tick. Target destruction is deferred off the caller.
    bool ClearTickCallback(
        std::chrono::milliseconds timeout = std::chrono::milliseconds::max()) noexcept;
    void OnGameTick(double delta_seconds) noexcept;
    void OnDamageEvent(
        std::uintptr_t damage_event,
        std::uintptr_t victim,
        std::uintptr_t attacker,
        std::uintptr_t damage_causer) noexcept;
    [[nodiscard]] std::optional<float> ReadDamageHealth(
        std::uintptr_t attributes, std::uintptr_t victim) const noexcept;
    void OnAppliedDamage(std::uintptr_t damage_event, std::uintptr_t victim,
        std::uintptr_t attacker, float amount) noexcept;
    void OnReplicatedDamage(std::uintptr_t component, std::uintptr_t context,
        std::uintptr_t pending_hit, std::uintptr_t victim, float amount) noexcept;
    void SetAppliedDamageAvailable(bool available) noexcept;
    void OnCombatExecFunction(
        std::uintptr_t receiver,
        std::uintptr_t function,
        std::uintptr_t stack) noexcept;
    // Called by the shared UObject ProcessEvent detour after the original
    // function completes. Damage capture uses the exact native
    // CharacterOnDamaged broadcast and never enters through this broad hook.
    void OnProcessEvent(
        std::uintptr_t object,
        std::uintptr_t function,
        void* parameters,
        const ProcessEventInvoker& process_event) noexcept;
    void OnProcessEventPre(
        std::uintptr_t object, std::uintptr_t function,
        void* parameters) noexcept;

    [[nodiscard]] bool Started() const noexcept;
    [[nodiscard]] DWORD GameThreadId() const noexcept;
    [[nodiscard]] std::uint64_t TickSequence() const noexcept;
    [[nodiscard]] std::uint64_t RejectedThreadTicks() const noexcept;
    [[nodiscard]] bool AhudBindingReady() const noexcept;
    [[nodiscard]] std::uint64_t AhudFrameCount() const noexcept;
    [[nodiscard]] std::uint64_t AhudProcessEventCallCount() const noexcept;
    // Native combat capture stays dormant until the combat reflection gate
    // has completed on the game thread.
    [[nodiscard]] bool CombatFeatureAvailable() const noexcept;
    [[nodiscard]] NteCombatExecFunctionTargetsSnapshot
        CombatExecFunctionTargets() const noexcept;
    [[nodiscard]] NteCombatDiagnosticsSnapshot CombatDiagnostics() const noexcept;
    // Read-only diagnostic view used by anomaly-cli's ue combat/buffs commands.
    [[nodiscard]] std::string CombatEventsJson(bool buffs_only = false) const;
    // Worker reads a fresh owned snapshot; absent/stopped sessions return nullopt.
    [[nodiscard]] std::optional<std::string> AccountKey(bool* sources_disagree = nullptr) const;
    [[nodiscard]] ProfileResolutionSnapshot Resolution() const;

private:
    struct State;
    // A game tick may still be unwinding after the public adapter owner is
    // released. Each entry point takes a local shared owner before touching
    // State so teardown cannot invalidate the callback's bookkeeping.
    std::shared_ptr<State> state_;
};

}  // namespace anomaly
