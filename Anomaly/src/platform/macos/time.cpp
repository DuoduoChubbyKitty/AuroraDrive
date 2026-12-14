#include "time.hpp"

#include <ctime>
#include <mach/mach_time.h>

namespace anomaly::platform::macos {
namespace {

// clock_gettime(CLOCK_MONOTONIC) 只在第一次调用时可能失败，失败时返回 0 会让
// 超时计算退化成"立刻超时"，因此单独包一层：失败时退回 mach_absolute_time。
// 这里不做缓存，避免引入需要线程安全的静态状态（Core 不支持 loader TLS）。
std::int64_t MonotonicNanoseconds() noexcept {
    timespec now{};
    if (clock_gettime(CLOCK_MONOTONIC, &now) == 0) {
        return static_cast<std::int64_t>(now.tv_sec) * 1000000000LL +
            static_cast<std::int64_t>(now.tv_nsec);
    }
    return static_cast<std::int64_t>(mach_absolute_time());
}

}  // namespace

TickCount GetTickCount() noexcept {
    // 32 位截断就是 Windows 的行为，调用方已按回绕编写比较逻辑。
    return static_cast<TickCount>(MonotonicNanoseconds() / 1000000LL);
}

std::uint64_t GetTickCount64() noexcept {
    return static_cast<std::uint64_t>(MonotonicNanoseconds() / 1000000LL);
}

std::int64_t PerformanceCounter::Frequency() noexcept {
    // 固定 1e9：计数单位即纳秒，调用方按 QPC 惯例算 (end - begin) / Frequency 得到秒，
    // 不必关心 macOS 的 mach 时间基，也不会因为机器不同而改变比例。
    return 1000000000LL;
}

std::int64_t PerformanceCounter::Counter() noexcept {
    return static_cast<std::int64_t>(MonotonicNanoseconds());
}

double PerformanceCounter::SecondsBetween(std::int64_t begin, std::int64_t end) noexcept {
    return static_cast<double>(end - begin) / static_cast<double>(Frequency());
}

}  // namespace anomaly::platform::macos