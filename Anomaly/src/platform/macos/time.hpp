#pragma once

#include <cstdint>

namespace anomaly::platform::macos {

// 对齐 Windows 的类型宽度：现有调用点用 GetTickCount() + 毫秒 与 GetTickCount() 做比较，
// 依赖 32 位无符号回绕（约 49.7 天），因此这里必须返回 uint32_t 而不是 uint64_t。
using TickCount = std::uint32_t;

// CLOCK_MONOTONIC 毫秒，32 位回绕，语义与 Windows GetTickCount 一致。
TickCount GetTickCount() noexcept;

// CLOCK_MONOTONIC 毫秒，64 位，不回绕。
std::uint64_t GetTickCount64() noexcept;

// 高精度计数器。macOS 用 mach_absolute_time，换算成 Windows 的"计数单位"：
// 调用方习惯用 (结束 - 开始) / 频率 计算秒数，因此这里把频率固定成 1e9，
// 让计数单位等价于纳秒，避免把 mach 时间基（48MHz 左右，随硬件变）泄漏给调用方。
class PerformanceCounter final {
public:
    // 等价于 QueryPerformanceFrequency，单位为计数/秒。
    [[nodiscard]] static std::int64_t Frequency() noexcept;

    // 等价于 QueryPerformanceCounter。
    [[nodiscard]] static std::int64_t Counter() noexcept;

    // 以秒为单位的间隔，供需要 double 的调用点直接使用。
    [[nodiscard]] static double SecondsBetween(std::int64_t begin, std::int64_t end) noexcept;
};

}  // namespace anomaly::platform::macos