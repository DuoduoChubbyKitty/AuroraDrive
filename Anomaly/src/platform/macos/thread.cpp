#include "thread.hpp"

#include <cerrno>
#include <chrono>
#include <ctime>
#include <pthread.h>
#include <sched.h>
#include <stdexcept>
#include <utility>

namespace anomaly::platform::macos {

struct Thread::State {
    pthread_t handle{};
    std::string name;
    std::function<void()> entry;
};

namespace {

// 线程名长度上限：macOS 的 pthread_setname_np 只接受 63 字节加结尾，
// 超长截断而不是报错，避免调用方因为一个诊断字段让线程创建失败。
constexpr std::size_t kMaxThreadNameLength = 63;

}  // namespace

void* Thread::EntryPoint(void* argument) {
    auto* state = static_cast<State*>(argument);
    // 名字必须由线程自己设置：pthread_setname_np 在 macOS 上只作用于调用线程。
    if (!state->name.empty()) {
        pthread_setname_np(state->name.c_str());
    }
    // 入口函数抛出的异常不能穿过 C 调用边界（会 std::terminate），
    // 在这里兜住，线程本身视为已结束。
    try {
        state->entry();
    } catch (const std::exception&) {
        // 异常信息已由调用方的日志通道负责；此处只保证不 terminate 整个进程。
    } catch (...) {
    }
    return nullptr;
}

Thread Thread::Start(std::string name, std::function<void()> entry) {
    if (!entry) {
        throw std::invalid_argument("cannot start a macOS thread without an entry function");
    }
    auto* state = new State{};
    state->name = std::move(name);
    if (state->name.size() > kMaxThreadNameLength) {
        state->name.resize(kMaxThreadNameLength);
    }
    state->entry = std::move(entry);

    const int created = pthread_create(&state->handle, nullptr, &Thread::EntryPoint, state);
    if (created != 0) {
        const std::string failure = state->name;
        delete state;
        throw std::runtime_error(
            "pthread_create failed while starting thread '" + failure + "'");
    }
    return Thread(state);
}

Thread::~Thread() {
    if (state_ == nullptr) return;
    // 未 Join 就析构时不能 pthread_detach 后直接 delete：线程仍在读 State。
    // 这里等它结束，保证 State 的生命周期覆盖线程运行期。
    if (state_->handle != 0) {
        pthread_join(state_->handle, nullptr);
        state_->handle = 0;
    }
    delete state_;
}

Thread::Thread(Thread&& other) noexcept : state_(other.state_) {
    other.state_ = nullptr;
}

Thread& Thread::operator=(Thread&& other) noexcept {
    if (this == &other) return *this;
    if (state_ != nullptr) {
        if (state_->handle != 0) {
            pthread_join(state_->handle, nullptr);
        }
        delete state_;
    }
    state_ = other.state_;
    other.state_ = nullptr;
    return *this;
}

bool Thread::IsValid() const noexcept { return state_ != nullptr; }

bool Thread::Join() {
    if (state_ == nullptr || state_->handle == 0) return false;
    const int joined = pthread_join(state_->handle, nullptr);
    state_->handle = 0;
    return joined == 0;
}

const std::string& Thread::Name() const noexcept {
    static const std::string empty;
    return state_ == nullptr ? empty : state_->name;
}

struct Event::State {
    pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
    pthread_cond_t condition = PTHREAD_COND_INITIALIZER;
    bool signaled = false;
};

Event::Event() : state_(new State{}) {}

Event::~Event() {
    if (state_ == nullptr) return;
    pthread_cond_destroy(&state_->condition);
    pthread_mutex_destroy(&state_->mutex);
    delete state_;
}

void Event::Set() noexcept {
    pthread_mutex_lock(&state_->mutex);
    state_->signaled = true;
    pthread_mutex_unlock(&state_->mutex);
    // 手动重置语义：唤醒所有等待者，状态保持到 Reset。
    pthread_cond_broadcast(&state_->condition);
}

void Event::Reset() noexcept {
    pthread_mutex_lock(&state_->mutex);
    state_->signaled = false;
    pthread_mutex_unlock(&state_->mutex);
}

bool Event::IsSignaled() noexcept {
    pthread_mutex_lock(&state_->mutex);
    const bool signaled = state_->signaled;
    pthread_mutex_unlock(&state_->mutex);
    return signaled;
}

WaitResult Event::Wait(std::int64_t timeout_ms) noexcept {
    // 对齐 Windows 的语义：负值等于 INFINITE，0 只做一次状态探测。
    if (timeout_ms == 0) {
        return IsSignaled() ? WaitResult::Object0 : WaitResult::Timeout;
    }
    const bool infinite = timeout_ms < 0;

    // macOS 没有 pthread_condattr_setclock，cond_timedwait 只能按 CLOCK_REALTIME 解释
    // abstime，且 abstime 必须是"绝对时间"而不是剩余时长——传相对值会让它把
    // 1970 年附近的时间当成截止点，立即返回 ETIMEDOUT。因此这里换算绝对 deadline。
    timespec limit{};
    if (!infinite) {
        const auto deadline = std::chrono::system_clock::now() +
            std::chrono::milliseconds(timeout_ms);
        const auto seconds = std::chrono::duration_cast<std::chrono::seconds>(
            deadline.time_since_epoch());
        limit.tv_sec = static_cast<time_t>(seconds.count());
        limit.tv_nsec = static_cast<long>(
            std::chrono::duration_cast<std::chrono::nanoseconds>(
                deadline.time_since_epoch() - seconds).count());
    }

    pthread_mutex_lock(&state_->mutex);
    while (!state_->signaled) {
        // 用绝对 deadline 循环等待，被虚假唤醒或信号打断后仍按同一截止点继续，
        // 不会因为一次提前唤醒而把总等待时间放大。
        const int waited = infinite
            ? pthread_cond_wait(&state_->condition, &state_->mutex)
            : pthread_cond_timedwait(&state_->condition, &state_->mutex, &limit);
        if (waited == ETIMEDOUT) {
            // 实时时钟可能已被调整；在超时点再确认一次状态，避免信号恰好
            // 与超时同时发生却报 Timeout。
            const bool signaled = state_->signaled;
            pthread_mutex_unlock(&state_->mutex);
            return signaled ? WaitResult::Object0 : WaitResult::Timeout;
        }
        if (waited != 0 && waited != EINTR) {
            pthread_mutex_unlock(&state_->mutex);
            return WaitResult::Failed;
        }
    }
    pthread_mutex_unlock(&state_->mutex);
    return WaitResult::Object0;
}

void Sleep(std::uint32_t milliseconds) noexcept {
    if (milliseconds == 0) {
        // 对应 Windows Sleep(0)：放弃剩余时间片，让同级线程有机会运行。
        sched_yield();
        return;
    }
    timespec request{};
    request.tv_sec = static_cast<time_t>(milliseconds / 1000);
    request.tv_nsec = static_cast<long>(milliseconds % 1000) * 1000000L;
    timespec remaining = request;
    // nanosleep 可能被信号打断：按剩余时间继续睡，等价于 Windows 的完整超时语义。
    while (nanosleep(&remaining, &remaining) != 0 && errno == EINTR) {
    }
}

}  // namespace anomaly::platform::macos