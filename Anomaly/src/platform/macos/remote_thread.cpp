// Win32 裸名 OpenThread / SuspendThread / ResumeThread 的实现。
//
// 为什么单独一个文件而不是写进 module.cpp：本文件需要同时看到两侧的词汇——
//   * 全局 DWORD/HANDLE/BOOL（来自 win32_compat.hpp）
//   * ue5mem::win32::ThreadHandle 等平台类型（来自 module.hpp）
// 而 module.cpp 刻意不包含 win32_compat.hpp（它自带一套字符串诊断通道，与头里的
// DWORD 版 SetLastError 同名但语义不同）。把转调放在独立的 TU 里，module.cpp 保持
// 只依赖平台层类型，避免两套 last-error 通道在同一编译单元里互相遮蔽。
//
// 与 memory.cpp:823-827 对裸名 VirtualAlloc 的做法完全相同：声明在 win32_compat.hpp
// 的 THREAD PROCESS LOCK 节，定义在这里，签名逐字一致。

#include "module.hpp"

// 裸名声明（以及全局 DWORD/HANDLE/BOOL）的来源。平台层的 module.hpp 只带
// ue5mem 命名空间内的类型，没有全局 HANDLE，所以这条 include 是定义所需的。
#include "anomaly/win32_compat.hpp"

// 返回值契约由平台层承担（(DWORD)-1 表示失败），这里只做名字与类型的转接：
// Win32 的 HANDLE 在本仓是 void*，而 ue5mem::win32::ThreadHandle 是
// ThreadControl*，两者是同一个指针值的两种写法。
HANDLE OpenThread(DWORD desired_access, BOOL inherit_handle, DWORD thread_id) noexcept {
    return reinterpret_cast<HANDLE>(
        ue5mem::win32::OpenThread(desired_access, inherit_handle != FALSE, thread_id));
}

DWORD SuspendThread(HANDLE thread) noexcept {
    return ue5mem::win32::SuspendThreadHandle(
        reinterpret_cast<ue5mem::win32::ThreadHandle>(thread));
}

DWORD ResumeThread(HANDLE thread) noexcept {
    return ue5mem::win32::ResumeThreadHandle(
        reinterpret_cast<ue5mem::win32::ThreadHandle>(thread));
}
