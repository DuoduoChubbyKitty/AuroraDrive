#pragma once

// macOS 的"进程/模块"单元，对应 Windows 侧散落在 Win32 头里的这几组 API：
//   OpenProcess / ReadProcessMemory / WriteProcessMemory / VirtualAllocEx /
//   VirtualProtectEx / CreateRemoteThread
//   GetModuleHandle / LoadLibrary / GetProcAddress
//
// 为什么保留 win32 的调用形状：runtime、services 和 game 层的调用点都是按
// "先拿句柄、再按地址读写"的 Windows 顺序写的。若改成 mach_* 的直调风格，每个
// 调用点都要分平台改写，改动面会扩散到整个工程。这里把平台差异关在本文件背后。
//
// 一条硬约束贯穿本单元：禁止 task_for_pid。实测它会触发 macOS 的本地网络/隐私
// 授权弹窗，用户不会授予，等于把整个功能做死。因此本单元只操作当前进程——
// Anomaly Runtime 被注入游戏进程后，"读取游戏内存"读的就是自己的地址空间，
// 与 Windows 版 ReadProcessMemory(GetCurrentProcess(), ...) 的前提一致。
// 任何指向其它 pid 的请求都明确失败，而不是静默降级成读自己。

#include "memory.hpp"

#include <cstddef>
#include <cstdint>
#include <string_view>

namespace ue5mem {
namespace win32 {

// GetCurrentProcess() 的等价物。Windows 用 (HANDLE)-1 表示当前进程，这里保持同样
// 的哑句柄约定，使断言与日志里的值可读。
using ProcessHandle = void*;
// 用整型承载 (-1) 而不是直接 constexpr 一个指针：reinterpret_cast 不是常量表达式，
// 顺着写会变成命名空间作用域的动态初始化。
inline constexpr std::uintptr_t kCurrentProcessHandleValue = static_cast<std::uintptr_t>(-1);
inline constexpr ProcessHandle kInvalidProcessHandle = nullptr;

[[nodiscard]] inline ProcessHandle CurrentProcessHandle() noexcept {
    return reinterpret_cast<ProcessHandle>(kCurrentProcessHandleValue);
}
[[nodiscard]] inline bool IsCurrentProcessHandle(ProcessHandle process) noexcept {
    return process != nullptr && reinterpret_cast<std::uintptr_t>(process) == kCurrentProcessHandleValue;
}

inline constexpr DWORD PROCESS_VM_READ = 0x0010;
inline constexpr DWORD PROCESS_VM_WRITE = 0x0020;
inline constexpr DWORD PROCESS_VM_OPERATION = 0x0008;
inline constexpr DWORD PROCESS_QUERY_INFORMATION = 0x0400;
inline constexpr DWORD PROCESS_ALL_ACCESS = 0x1F0FFF;

// OpenProcess：只接受 0（约定为当前进程）或 getpid()。其它 pid 一律失败并把原因
// 写进 LastProcessError，供调用方带上下文报错——不做"悄悄读自己"的降级，否则
// 上层会把错误的地址当成有效数据。
ProcessHandle OpenProcess(DWORD desired_access, bool inherit_handle, std::uint32_t process_id);

// CloseHandle 对进程句柄的等价物。
void CloseProcessHandle(ProcessHandle process);

// ReadProcessMemory / WriteProcessMemory 的等价物，语义与 Windows 对齐：
// 成功时写 *bytes_read/*bytes_written，失败返回 false 且计数为 0。
//
// 区别仅在于实现：读走 mach_vm_read_overwrite（直接拷入目标缓冲区，不需要
// vm_deallocate 回收中间对象），写走 mach_vm_protect + mach_vm_write。
bool ReadProcessMemory(ProcessHandle process, std::uintptr_t address, void* buffer,
                       std::size_t size, std::size_t* bytes_read);
bool WriteProcessMemory(ProcessHandle process, std::uintptr_t address, const void* source,
                        std::size_t size, std::size_t* bytes_written);

// VirtualAllocEx：allocation_type 支持 MEM_COMMIT|MEM_RESERVE（VirtualAlloc 的常规
// 用法）。address 非空时是"向该地址分配"的建议，macOS 不保证；返回实际基址。
void* VirtualAllocEx(ProcessHandle process, void* address, std::size_t size,
                     DWORD allocation_type, DWORD protection);

// VirtualFreeEx：只支持 MEM_RELEASE（整段释放），与 VirtualFree 常规用法对应。
bool VirtualFreeEx(ProcessHandle process, void* address, DWORD free_type);

// VirtualProtectEx：输出 previous 便于调用方恢复。size 必须页对齐范围内才有效，
// 与 Windows 一样按覆盖区域整段修改保护属性。
bool VirtualProtectEx(ProcessHandle process, void* address, std::size_t size,
                      DWORD protection, DWORD* previous);

struct ThreadControl;
using ThreadHandle = ThreadControl*;

// CreateRemoteThread：跨进程创建线程无实现路径（与 task_for_pid 同一道 TCC 限制），
// 只支持当前进程，行为等价于 CreateThread：新线程立即开始执行 start(parameter)。
// 返回句柄用于 CloseThreadHandle；等待/同步由 platform-sync 单元提供，此处不做。
ThreadHandle CreateRemoteThread(ProcessHandle process, unsigned long (*start)(void*),
                                void* parameter, std::uint64_t* thread_id);

// CloseHandle 对线程句柄的等价物。只释放句柄，不等待线程退出。
void CloseThreadHandle(ThreadHandle thread);

// SuspendThread / ResumeThread 的"失败"哨兵，与 Win32 的 (DWORD)-1 同值。
// 合同（8 个调用点只做 `== (DWORD)-1` 判断，见 manual_map.cpp:1876/1919）：
// **返回 -1 当且仅当线程没有被挂起**。挂起成功但读不到计数时返回 0 而不是 -1——
// 否则调用点会把一个已经冻结的线程当成"没动过"继续用，这是真正的危险分支。
inline constexpr DWORD kThreadOperationFailed = static_cast<DWORD>(-1);

// OpenThread 的等价物：按**系统级线程标识**取线程句柄。
//
// Windows 的线程 id 全系统唯一，所以 OpenThread 没有 pid 参数；macOS 的线程标识只在
// 一个 task 内有意义，跨进程挂起必须同时知道 pid。这个缺口在这里补：句柄内部携带
// (pid, thread_id)，由 TrackProcessThreads 填好的登记表解析得到。
//
// 因此调用顺序是硬约束：**先 TrackProcessThreads(pid)，再 OpenThread(thread_id)**。
// 未登记的 id 返回 nullptr 并写清原因（不猜 pid、不默认当前进程）。
ThreadHandle OpenThread(DWORD desired_access, bool inherit_handle, DWORD thread_id);

// 线程句柄的 SuspendThread / ResumeThread，返回**之前的挂起计数**（Win32 语义）。
// pid 取自句柄，所以调用方不必重复提供。
DWORD SuspendThreadHandle(ThreadHandle thread);
DWORD ResumeThreadHandle(ThreadHandle thread);

// 枚举 pid 的线程并登记 thread_id -> pid，供 OpenThread 解析。
// 本进程走 task_threads，其它进程走 root 特权代理（AgentThreads）。
// count 输出实际登记的线程数。失败返回 false，原因见 LastProcessError()。
bool TrackProcessThreads(std::uint32_t pid, std::size_t& count);

// GetModuleHandleW 的等价物：只查已加载镜像，不触发加载。name 为空表示主可执行文件。
// 比较时忽略大小写，并同时匹配文件名与完整路径，兼容调用点两种写法。
std::uintptr_t GetModuleHandle(std::wstring_view name);

// LoadLibrary / LoadLibraryW 的等价物：按需加载共享库，失败返回 0。
// 路径先转 UTF-8 再交给 dlopen。
//
// 返回值是"模块句柄"，不是映像基址：Windows 上两者恰好相同，但 macOS 的 dlopen
// handle 是不透明值，无法反查基址。GetProcAddress / FreeLibrary 同时接受句柄与
// 映像基址；需要基址做地址运算时请用 GetModuleHandle。
std::uintptr_t LoadLibrary(std::wstring_view path);

// GetProcAddress 的等价物：在指定模块内解析符号，失败返回 nullptr。
// module 为 0 时按 RTLD_DEFAULT 全局解析，与 GetProcAddress(GetModuleHandle(NULL)) 的
// 常见用法区分开，避免调用方误用空句柄。
void* GetProcAddress(std::uintptr_t module, std::string_view name);

// FreeLibrary 的等价物：dlclose。主可执行文件的句柄不可卸载，此时返回 false。
bool FreeLibrary(std::uintptr_t module);

// 最近一次失败的具体原因（拒绝跨进程、dlopen 失败原因等）。
const char* LastProcessError() noexcept;

}  // namespace win32
}  // namespace ue5mem