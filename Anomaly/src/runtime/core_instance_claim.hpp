#pragma once

// 进程内单实例仲裁：同一个进程里只允许一个 Core 映像持有控制权。
//
// Windows 用命名内核互斥量（CreateMutexW + ERROR_ALREADY_EXISTS）实现。
// macOS 没有等价的命名互斥量，但它提供的保证本质上是"进程内互斥"——同一进程里
// 只有一份 Control 的状态需要互斥，跨进程的互斥在这里没有意义（注入只发生一次）。
// 因此 macOS 侧用一个进程内静态互斥标志实现同样的"第二次 Acquire 返回
// ERROR_ALREADY_INITIALIZED"语义，不引入文件锁（文件锁会在进程异常退出后残留）。
#if defined(_WIN32)
#include <Windows.h>
#else
#include "anomaly/win32_compat.hpp"
#endif

#include <string>

namespace anomaly {

// A Core image has its own C++ globals, including RuntimeControl's mutex. The
// named kernel object arbitrates ownership across images in the same process.
// Retain it across session stops: process-lifetime hooks still belong to Core.
class CoreInstanceClaim final {
public:
    CoreInstanceClaim() = default;
    CoreInstanceClaim(const CoreInstanceClaim&) = delete;
    CoreInstanceClaim& operator=(const CoreInstanceClaim&) = delete;
    ~CoreInstanceClaim() = default;

    // Serialized by RuntimeControl; called outside Loader Lock before startup.
    DWORD Acquire() {
        if (claimed_) return ERROR_SUCCESS;
#if defined(_WIN32)
        if (!handle_) {
            const auto name = L"Local\\Anomaly.Core.Owner." + std::to_wstring(GetCurrentProcessId());
            const HANDLE candidate = CreateMutexW(nullptr, FALSE, name.c_str());
            const DWORD error = GetLastError();
            if (!candidate) return error;
            if (error == ERROR_ALREADY_EXISTS) {
                CloseHandle(candidate);
                return ERROR_ALREADY_INITIALIZED;
            }
            handle_ = candidate;
        }
#else
        // 进程内静态标志：acquire 一次后保持到进程结束。与 Windows 的"持有到 Core
        // 卸载"语义一致——注释里已说明 stop 之后仍然保留，因为进程级 Hook 属于 Core。
        static bool process_owner_claimed = false;
        if (process_owner_claimed) return ERROR_ALREADY_INITIALIZED;
        process_owner_claimed = true;
#endif
        claimed_ = true;
        return ERROR_SUCCESS;
    }

private:
    bool claimed_{false};
#if defined(_WIN32)
    HANDLE handle_{};
#endif
};

} // namespace anomaly
