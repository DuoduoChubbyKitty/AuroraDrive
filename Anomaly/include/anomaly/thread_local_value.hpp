#pragma once

// 线程本地值的跨平台封装。
//
// 为什么不用 thread_local：Core 以手工映射方式进入进程，映像不能携带
// loader-managed 静态 TLS（会引入 .tls 段与 TLS 目录，手工映射后无法正确注册）。
// AGENTS.md 因此要求链接进 Core 的代码一律走本文件的封装。Windows 用 FLS 模拟，
// macOS 用 pthread_key_t——两者都是运行期注册的槽位，不产生静态 TLS。
//
// 语义差异必须写清：pthread key 的析构函数只在 pthread_exit 或线程正常返回时执行，
// 进程主线程从 main 返回时不会走；FLS 在 Windows 上也有同样的边界。调用方不应把
// 析构当作可靠的清理点（例如不要把需要落盘的资源只放在这里）。
#if defined(_WIN32)
#include <Windows.h>
#else
#include "anomaly/win32_compat.hpp"

#include <pthread.h>
#endif

#include <cstdint>
#include <exception>
#include <memory>
#include <new>
#include <type_traits>
#include <utility>

namespace anomaly {

namespace detail {

#if defined(_WIN32)
using ThreadLocalKey = DWORD;
inline ThreadLocalKey CreateThreadLocalKey(void (*destroy)(void*)) noexcept {
    return FlsAlloc(destroy);
}
inline void* GetThreadLocalValue(ThreadLocalKey key) noexcept { return FlsGetValue(key); }
inline bool SetThreadLocalValue(ThreadLocalKey key, void* value) noexcept {
    return FlsSetValue(key, value) != FALSE;
}
inline bool IsInvalidKey(ThreadLocalKey key) noexcept { return key == FLS_OUT_OF_INDEXES; }
#else
using ThreadLocalKey = pthread_key_t;
inline ThreadLocalKey CreateThreadLocalKey(void (*destroy)(void*)) noexcept {
    pthread_key_t key{};
    if (pthread_key_create(&key, destroy) != 0) return static_cast<pthread_key_t>(-1);
    return key;
}
inline void* GetThreadLocalValue(ThreadLocalKey key) noexcept { return pthread_getspecific(key); }
inline bool SetThreadLocalValue(ThreadLocalKey key, void* value) noexcept {
    return pthread_setspecific(key, value) == 0;
}
inline void FreeThreadLocalKey(ThreadLocalKey key) noexcept {
    static_cast<void>(pthread_key_delete(key));
}
// pthread_key_t 在 macOS 上是 4 字节无符号整数（_opaque_pthread_key_t 的展开）。
// 用 all-ones 值表示无效，与 Windows 的 FLS_OUT_OF_INDEXES 语义对齐。
inline bool IsInvalidKey(ThreadLocalKey key) noexcept {
    return key == static_cast<pthread_key_t>(~static_cast<pthread_key_t>(0));
}
#endif

}  // namespace detail

template <typename T>
class ThreadLocalObject final {
public:
    ThreadLocalObject() : ThreadLocalObject(T{}) {}

    explicit ThreadLocalObject(T initial)
        : slot_(detail::CreateThreadLocalKey(&Destroy)), initial_(std::move(initial)) {
        if (detail::IsInvalidKey(slot_)) throw std::bad_alloc();
    }

    // 【为什么不释放 key】这些实例全部是进程生命周期的静态对象：析构只会在
    // exit() 的 __cxa_finalize / DLL_PROCESS_DETACH 静态拆除期运行，而此时
    // Core 的工作线程（lifecycle 泵、dispatcher worker 等）仍在调用 Set/Get。
    // 先删除 key 会让它们下一次 pthread_setspecific 拿到 EINVAL、FlsSetValue
    // 拿到 FALSE，Set 的 fail-fast 路径随即 std::terminate —— 进程在退出瞬间
    // SIGABRT（2026-12-09 异环退出崩溃即此路径）。key 只随进程结束回收，
    // 槽位数量由静态实例个数封顶（约 20 个），泄漏可控；与 probe_lifetime、
    // headless_ui_channel_runtime::Instance() 的"进程级状态不释放"是同一约定。
    // 当前线程的值仍就地销毁；其它线程的值由注册的 destroy 回调在线程退出时回收。
    ~ThreadLocalObject() {
        if (detail::IsInvalidKey(slot_)) return;
        if (void* current = detail::GetThreadLocalValue(slot_); current != nullptr) {
            static_cast<void>(detail::SetThreadLocalValue(slot_, nullptr));
            Destroy(current);
        }
    }

    ThreadLocalObject(const ThreadLocalObject&) = delete;
    ThreadLocalObject& operator=(const ThreadLocalObject&) = delete;

    [[nodiscard]] T& Get() {
        if (void* current = detail::GetThreadLocalValue(slot_); current != nullptr) {
            return *static_cast<T*>(current);
        }
        auto value = std::make_unique<T>(initial_);
        if (!detail::SetThreadLocalValue(slot_, value.get())) throw std::bad_alloc();
        return *value.release();
    }

private:
    static void Destroy(void* value) noexcept { delete static_cast<T*>(value); }

    detail::ThreadLocalKey slot_{};
    T initial_;
};

template <typename T>
class ThreadLocalScalar final {
    static_assert(
        (std::is_integral_v<T> || std::is_enum_v<T> || std::is_pointer_v<T>) &&
        sizeof(T) <= sizeof(void*));

public:
    ThreadLocalScalar() : slot_(detail::CreateThreadLocalKey(nullptr)) {
        if (detail::IsInvalidKey(slot_)) throw std::bad_alloc();
    }

    // 与 ~ThreadLocalObject 同理：静态拆除期不得删除 key，否则仍在运行的
    // 工作线程下一次 Set 会因 key 失效直接 std::terminate（退出瞬间 SIGABRT）。
    ~ThreadLocalScalar() = default;

    ThreadLocalScalar(const ThreadLocalScalar&) = delete;
    ThreadLocalScalar& operator=(const ThreadLocalScalar&) = delete;

    [[nodiscard]] T Get() const noexcept {
        const auto value = reinterpret_cast<std::uintptr_t>(detail::GetThreadLocalValue(slot_));
        if constexpr (std::is_pointer_v<T>) {
            return reinterpret_cast<T>(value);
        } else {
            return static_cast<T>(value);
        }
    }

    void Set(T value) noexcept {
        std::uintptr_t encoded{};
        if constexpr (std::is_pointer_v<T>) {
            encoded = reinterpret_cast<std::uintptr_t>(value);
        } else {
            encoded = static_cast<std::uintptr_t>(value);
        }
        if (!detail::SetThreadLocalValue(slot_, reinterpret_cast<void*>(encoded))) {
            std::terminate();
        }
    }

private:
    detail::ThreadLocalKey slot_{};
};

}  // namespace anomaly
