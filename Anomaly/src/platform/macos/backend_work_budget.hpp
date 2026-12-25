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
    enum class Reason : std::uint32_t { None, Cpu, GameCallback };

    struct Pause {
        Reason reason{};
        Clock::time_point until{};
    };

    // Expire on read: all of the producers may be asleep after a trip.
    Pause CurrentPause() const noexcept {
        const auto window = window_.load(std::memory_order_acquire);
        if (window.reason == Reason::None) return {};
        const Clock::time_point until{std::chrono::seconds{window.second} + std::chrono::seconds{1}};
        return Clock::now() < until ? Pause{window.reason, until} : Pause{};
    }

    Reason Exceeded() const noexcept { return CurrentPause().reason; }

    // 直接记账：调用方已经在别处测好了某段工作的耗时，这里把它并入同一个预算。
    // 用于 OnGameTick 采样——它在 Sample 的包装范围之外执行，只能事后上报。
    // Sampling has its own per-frame gate; only the cumulative limit applies here.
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
                budget_.Charge(now, 0, Reason::GameCallback);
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
    // Publish the time bucket, charge and trip together. A late sample cannot
    // re-latch an expired trip or clear a trip from a newer window.
    struct Window {
        std::uint32_t second;
        std::uint32_t cpu_ns : 30;
        Reason reason : 2;
    };
    static_assert(std::atomic<Window>::is_always_lock_free);
    std::atomic<Window> window_{};

    void Charge(Clock::time_point now, std::uint64_t elapsed_cpu_ns,
                Reason reason = Reason::None) noexcept {
        constexpr std::uint32_t limit_ns = 50'000'000;
        const auto second = static_cast<std::uint32_t>(
            std::chrono::duration_cast<std::chrono::seconds>(now.time_since_epoch()).count());
        auto prior = window_.load(std::memory_order_relaxed);
        do {
            if (prior.second > second || (prior.second == second && prior.reason != Reason::None)) return;
            const auto used = (prior.second == second ? prior.cpu_ns : 0U) + elapsed_cpu_ns;
            const Window next{second, used > limit_ns ? limit_ns : static_cast<std::uint32_t>(used),
                              used > limit_ns ? Reason::Cpu : reason};
            if (window_.compare_exchange_weak(prior, next, std::memory_order_release,
                                             std::memory_order_relaxed)) return;
        } while (true);
    }
};

}  // namespace anomaly::macos
