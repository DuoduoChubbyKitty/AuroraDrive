#pragma once

#include <cstdint>
#include <functional>
#include <string>
#include <string_view>

namespace anomaly::platform::macos {

// macOS 没有 Windows 句柄体系：这里用显式所有权对象替代 HANDLE。
// 对象不可拷贝，析构时回收底层 pthread/dispatch 资源，避免把所有权语义交给裸整数。
class Thread final {
public:
    // 线程名在 macOS 上只能是当前线程自己设置（pthread_setname_np 不接受目标线程），
    // 因此名字由入口函数在启动后第一时间设置，而不是由创建者赋值。
    static Thread Start(std::string name, std::function<void()> entry);

    // 默认构造表示"无效线程"，对应用户代码里空的 HANDLE。
    Thread() = default;
    ~Thread();

    Thread(const Thread&) = delete;
    Thread& operator=(const Thread&) = delete;
    Thread(Thread&& other) noexcept;
    Thread& operator=(Thread&& other) noexcept;

    [[nodiscard]] bool IsValid() const noexcept;
    [[nodiscard]] bool Join();
    [[nodiscard]] const std::string& Name() const noexcept;

private:
    struct State;
    explicit Thread(State* state) noexcept : state_(state) {}

    // 入口函数需要访问私有 State，因此声明成静态成员而不是匿名命名空间函数。
    static void* EntryPoint(void* argument);

    State* state_{};
};

// 对齐 Windows 的 WaitForSingleObject 返回码，调用方现有分支不需要改写。
enum class WaitResult {
    Object0 = 0,   // WAIT_OBJECT_0：对象已发信号
    Timeout = 1,   // WAIT_TIMEOUT：超时
    Failed = 2,    // WAIT_FAILED：调用失败
};

// 手动重置事件：pthread_cond_t + mutex + 标志位。Set 后保持发信号状态，
// 直到显式 Reset，与调用方把 WaitForSingleObject 用作完成信号的习惯一致。
class Event final {
public:
    Event();
    ~Event();

    Event(const Event&) = delete;
    Event& operator=(const Event&) = delete;

    void Set() noexcept;
    void Reset() noexcept;
    [[nodiscard]] bool IsSignaled() noexcept;

    // timeout_ms < 0 表示无限等待；0 表示只探测当前状态（非阻塞）。
    // 必须在单次调用内完成状态判定与等待，因此用条件变量循环而不是信号量。
    [[nodiscard]] WaitResult Wait(std::int64_t timeout_ms) noexcept;

private:
    struct State;
    State* state_{};
};

// Sleep(0) 在 Windows 上的语义是让出剩余时间片而非空等，mac 用 sched_yield 对应；
// 非零值走 nanosleep 以便被信号中断时返回实际未睡完的时间。
void Sleep(std::uint32_t milliseconds) noexcept;

}  // namespace anomaly::platform::macos