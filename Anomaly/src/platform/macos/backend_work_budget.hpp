#pragma once

#include <atomic>
#include <chrono>
#include <cstdint>
#include <ctime>

namespace anomaly::macos {

// CPU charged by the platform pump, its Game callback, and the optional probe.
// Frame time is the wall time added by the Game callback, including lock wait.
class BackendWorkBudget final {
public:
    using Clock = std::chrono::steady_clock;
    enum class Reason { None, Cpu, GameCallback };

    Reason Exceeded() const noexcept { return reason_.load(std::memory_order_acquire); }

    // 直接记账：调用方已经在别处测好了某段工作的耗时，这里把它并入同一个预算。
    // 用于 OnGameTick 采样——它在 Sample 的包装范围之外执行，只能事后上报。
    // 注意这里只记账、不熔断：熔断是永久性的（Trip 后不再恢复），而采样本身会随
    // 场景变化波动，用单次超时去永久关停功能会误杀正常负载。超预算的降载由
    // OnGameTick 内部的每帧闸门与各刷新的 tick 间隔负责。
    void ChargeMeasured(std::chrono::microseconds cost) noexcept {
        if (cost.count() <= 0) return;
        Charge(Clock::now(), static_cast<std::uint64_t>(cost.count()) * 1000ULL);
    }

    class Sample final {
    public:
        explicit Sample(BackendWorkBudget& budget, bool on_game_thread = false) noexcept
            : budget_(budget), on_game_thread_(on_game_thread),
              started_(budget.Exceeded() == Reason::None ? Clock::now() : Clock::time_point{}),
              cpu_started_(started_ == Clock::time_point{} ? 0 : ThreadCpuNanoseconds()) {}

        Sample(const Sample&) = delete;
        Sample& operator=(const Sample&) = delete;

        ~Sample() noexcept {
            if (started_ == Clock::time_point{} || budget_.Exceeded() != Reason::None) return;
            const auto now = Clock::now();
            if (on_game_thread_ && now - started_ > std::chrono::microseconds(500)) {
                budget_.Trip(Reason::GameCallback);
                return;
            }
            const auto cpu_finished = ThreadCpuNanoseconds();
            if (cpu_started_ != 0 && cpu_finished > cpu_started_)
                budget_.Charge(now, cpu_finished - cpu_started_);
        }

    private:
        static std::uint64_t ThreadCpuNanoseconds() noexcept {
            timespec value{};
            if (::clock_gettime(CLOCK_THREAD_CPUTIME_ID, &value) != 0) return 0;
            return static_cast<std::uint64_t>(value.tv_sec) * 1'000'000'000 +
                   static_cast<std::uint64_t>(value.tv_nsec);
        }

        BackendWorkBudget& budget_;
        bool on_game_thread_;
        Clock::time_point started_;
        std::uint64_t cpu_started_;
    };

private:
    void Trip(Reason value) noexcept {
        auto expected = Reason::None;
        reason_.compare_exchange_strong(expected, value, std::memory_order_release, std::memory_order_relaxed);
    }

    void Charge(Clock::time_point now, std::uint64_t elapsed_cpu_ns) noexcept {
        constexpr std::uint64_t limit_ns = 50'000'000;
        // Pack the one-second window and charged CPU in one atomic increment.
        const auto second = static_cast<std::uint64_t>(
            std::chrono::duration_cast<std::chrono::seconds>(now.time_since_epoch()).count());
        auto prior = usage_.load(std::memory_order_relaxed);
        do {
            const auto prior_second = prior >> 32;
            if (prior_second > second) return;
            const auto used = (prior_second == second ? static_cast<std::uint32_t>(prior) : 0) + elapsed_cpu_ns;
            if (used > limit_ns) {
                Trip(Reason::Cpu);
                return;
            }
            const auto next = (second << 32) | used;
            if (usage_.compare_exchange_weak(prior, next, std::memory_order_relaxed)) return;
        } while (true);
    }

    static_assert(std::atomic<std::uint64_t>::is_always_lock_free);
    std::atomic<std::uint64_t> usage_{};
    std::atomic<Reason> reason_{Reason::None};
};

}  // namespace anomaly::macos
