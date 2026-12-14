#include "module.hpp"

#include "privilege_agent_client.hpp"

#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/thread_act.h>
#include <mach/thread_info.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <unistd.h>

#include <atomic>
#include <cstring>
#include <limits>
#include <mutex>
#include <new>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace ue5mem {
namespace win32 {

// 线程句柄的实体。**必须定义在本命名空间而不是匿名命名空间**：module.hpp:79 前置
// 声明的是 ue5mem::win32::ThreadControl，匿名命名空间里的同名结构是另一个类型。
// 原实现用 ThreadControlImpl 放在匿名命名空间并靠 reinterpret_cast 互转，能跑但
// 类型上并不成立；这里让它与前置声明是同一个类型，转换也就不再需要。
//
// 两个身份域必须同时携带，这是本文件最容易混淆的一点：
//   * thread：pthread_t，只在**本进程**内有效，用于 CreateRemoteThread 造出的本地线程
//     （Set/GetThreadPriority 经 pthread_setschedparam 使用它）。
//   * pid + remote_thread_id：跨进程身份。Windows 的线程 id 全系统唯一，OpenThread
//     不需要 pid；macOS 的线程标识只在一个 task 内有意义，所以 pid 必须由枚举时
//     登记下来、由 OpenThread 写进句柄、SuspendThread 再从这里取回。
// 两者互斥：本地线程没有远程身份，远程线程没有可用的 pthread_t。
struct ThreadControl final {
    pthread_t thread{};
    std::uint64_t id{};
    // 0 表示"本进程的线程"（CreateRemoteThread 产物）；非 0 表示远程目标进程。
    std::uint32_t owner_pid{};
    // 远程线程的系统级标识；0 表示未登记为远程线程。
    std::uint64_t remote_thread_id{};
};

namespace {

// 按线程保存最近一次失败原因：并发的读写失败不应该互相覆盖对方的错误文本。
thread_local std::string t_last_error;

void SetLastError(std::string message) {
    t_last_error = std::move(message);
}

// 哪些指针确实是本单元线程句柄（ThreadControl），而不是别的 HANDLE。
//
// 为什么必须有它：Win32 的 SuspendThread 收的是裸 HANDLE，而本仓有两套线程句柄对象
// （win32_compat.hpp 里 CreateThread 的 ThreadHandleState 与本单元的 ThreadControl），
// 结构完全不同。不做判定直接把 HANDLE 当 ThreadControl* 用，会把对方结构的字段
// 解释成 pid/thread_id，再拿垃圾值去调 thread_suspend —— 那是静默错误，不是防御性冗余。
// 与 win32_compat.hpp 的 ProcessHandleTable / ThreadHandleTable 同一模式。
//
// 本类必须先于 CloseThreadHandle/SuspendThreadHandle 出现：C++ 要求类在使用它的
// 成员之前先声明（实测把定义放在后面会得到「use of undeclared identifier」）。
class ThreadControlRegistry final {
public:
    static void Register(ThreadControl* control) noexcept {
        if (control == nullptr) return;
        std::lock_guard<std::mutex> lock(Mutex());
        Set().insert(control);
    }
    [[nodiscard]] static bool Contains(ThreadControl* control) noexcept {
        if (control == nullptr) return false;
        std::lock_guard<std::mutex> lock(Mutex());
        return Set().count(control) != 0;
    }
    static void Remove(ThreadControl* control) noexcept {
        if (control == nullptr) return;
        std::lock_guard<std::mutex> lock(Mutex());
        Set().erase(control);
    }

private:
    // 与 HandleReaper / ThreadHandleTable 一样故意泄漏：进程退出阶段仍可能有线程查表。
    static std::mutex& Mutex() noexcept {
        static std::mutex* const mutex = new std::mutex();
        return *mutex;
    }
    static std::unordered_set<ThreadControl*>& Set() noexcept {
        static auto* const set = new std::unordered_set<ThreadControl*>();
        return *set;
    }
};

// 当前进程的 pid，用于把"0 表示当前进程"的约定与显式传 getpid() 两种写法统一。
const std::uint32_t g_process_id = static_cast<std::uint32_t>(::getpid());

// 只接受当前进程。这是本单元的核心拒绝点，但拒绝的理由必须写准确：
// 跨进程访问需要 task_for_pid，而 task_for_pid 要求 root；本进程是被注入游戏的
// dylib，以宿主（游戏）的权限运行，永远拿不到 root。实测在本机：无特权调用
// 返回 KERN_FAILURE(5)，sudo 下返回 0，且**不会**弹 TCC 授权框（只有
// get-task-allow 具名签名的路径才会弹，本代码从不使用那条路径）。所以真正的规则
// 是"缺少 root 权限"，不是"会弹框被用户拒绝"。
//
// 跨进程能力由以 root 常驻的特权代理承担（privilege_agent_client.hpp）。
// 它的门在这里：本单元不内建任何绕过——没有代理就明确失败。OpenProcess 只会返回
// 当前进程哑句柄；能走到这里的其它值一律拒绝，不做"读自己"的静默降级。
bool IsCurrentProcess(ProcessHandle process) {
    return IsCurrentProcessHandle(process);
}

}  // namespace

ProcessHandle OpenProcess(DWORD desired_access, bool inherit_handle, std::uint32_t process_id) {
    // 0 沿用 Windows 里"自己"的常见写法；显式传 getpid() 同样认。
    if (process_id != 0 && process_id != g_process_id) {
        SetLastError(
            "OpenProcess(" + std::to_string(process_id) +
            "): cross-process access requires task_for_pid, which needs root; this process "
            "runs with the injected host's privileges and does not have it. Cross-process "
            "work must go through the root privilege agent "
            "(/private/var/run/aurora-anomaly-agent.sock)");
        return kInvalidProcessHandle;
    }
    // 自进程不需要真正请求权限位；VM_READ/VM_WRITE 对自己恒成立。
    static_cast<void>(desired_access);
    static_cast<void>(inherit_handle);
    return CurrentProcessHandle();
}

void CloseProcessHandle(ProcessHandle process) {
    // 当前进程的哑句柄无需释放；保留接口形状以对应 CloseHandle。
    static_cast<void>(process);
}

bool ReadProcessMemory(ProcessHandle process, std::uintptr_t address, void* buffer,
                       std::size_t size, std::size_t* bytes_read) {
    if (bytes_read != nullptr) *bytes_read = 0;
    if (!IsCurrentProcess(process)) {
        SetLastError("ReadProcessMemory: only the current process is addressable");
        return false;
    }
    if (address == 0 || buffer == nullptr || size == 0) {
        SetLastError("ReadProcessMemory: null address, null buffer, or zero size");
        return false;
    }
    // 走 ue5mem 层而不是直接调 mach：那一层已带区域校验与按线程 TTL 缓存，
    // 逐帧上万次读取时不会再为每次访问付一次 mach_vm_region 的内核往返。
    if (!ue5mem::ReadMemoryInto(address, buffer, size)) {
        SetLastError("ReadProcessMemory: address range is not readable");
        return false;
    }
    if (bytes_read != nullptr) *bytes_read = size;
    return true;
}

bool WriteProcessMemory(ProcessHandle process, std::uintptr_t address, const void* source,
                        std::size_t size, std::size_t* bytes_written) {
    if (bytes_written != nullptr) *bytes_written = 0;
    if (!IsCurrentProcess(process)) {
        SetLastError("WriteProcessMemory: only the current process is addressable");
        return false;
    }
    if (address == 0 || source == nullptr || size == 0) {
        SetLastError("WriteProcessMemory: null address, null source, or zero size");
        return false;
    }
    // 复用 PatchMemory：它会按区域临时放开写权限、写完恢复并失效指令缓存。
    // WriteProcessMemory 在 Windows 上对只读页会失败，而这里选择放开再恢复——
    // 因为 Runtime 写游戏代码段（hook）是本框架的核心用例，硬性维持只读会让
    // hook 全线不可用。这是有意的语义放宽，已在此说明而非默默偏离。
    if (!ue5mem::PatchMemory(address, source, size)) {
        SetLastError("WriteProcessMemory: address range is not writable");
        return false;
    }
    if (bytes_written != nullptr) *bytes_written = size;
    return true;
}

void* VirtualAllocEx(ProcessHandle process, void* address, std::size_t size,
                     DWORD allocation_type, DWORD protection) {
    if (!IsCurrentProcess(process)) {
        SetLastError("VirtualAllocEx: only the current process is addressable");
        return nullptr;
    }
    // 与 VirtualAlloc 一致：MEM_COMMIT | MEM_RESERVE 是常规用法，单独 MEM_RESERVE
    // 或 MEM_COMMIT 在 macOS 上没有对应状态（保留即已映射），明确拒绝而不是猜测。
    if (allocation_type != (MEM_COMMIT | MEM_RESERVE)) {
        SetLastError("VirtualAllocEx: only MEM_COMMIT|MEM_RESERVE is supported");
        return nullptr;
    }
    // address 是建议地址。mach_vm_allocate(VM_FLAGS_FIXED) 会在被占用时失败且可能
    // 破坏已有映射，风险高于收益，所以这里忽略建议地址、由内核选址。
    static_cast<void>(address);
    void* region = ue5mem::AllocateMemory(size, protection);
    if (region == nullptr) {
        SetLastError("VirtualAllocEx: mach_vm_allocate failed");
        return nullptr;
    }
    return region;
}

bool VirtualFreeEx(ProcessHandle process, void* address, DWORD free_type) {
    if (!IsCurrentProcess(process)) {
        SetLastError("VirtualFreeEx: only the current process is addressable");
        return false;
    }
    // 只支持 MEM_RELEASE：MEM_DECOMMIT 在 mach 里没有"保留但不提交"的等价状态。
    if (free_type != MEM_RELEASE) {
        SetLastError("VirtualFreeEx: only MEM_RELEASE is supported");
        return false;
    }
    if (!ue5mem::FreeMemory(address)) {
        SetLastError("VirtualFreeEx: mach_vm_deallocate failed");
        return false;
    }
    return true;
}

bool VirtualProtectEx(ProcessHandle process, void* address, std::size_t size,
                      DWORD protection, DWORD* previous) {
    if (!IsCurrentProcess(process)) {
        SetLastError("VirtualProtectEx: only the current process is addressable");
        return false;
    }
    if (address == nullptr || size == 0) {
        SetLastError("VirtualProtectEx: null address or zero size");
        return false;
    }
    DWORD current{};
    if (!ue5mem::ProtectMemory(reinterpret_cast<std::uintptr_t>(address), size, protection,
                               current)) {
        SetLastError("VirtualProtectEx: mach_vm_protect failed");
        return false;
    }
    if (previous != nullptr) *previous = current;
    return true;
}

namespace {

struct StartContext {
    unsigned long (*start)(void*){};
    void* parameter{};
};

void* ThreadEntry(void* raw) {
    auto* context = static_cast<StartContext*>(raw);
    const auto start = context->start;
    void* const parameter = context->parameter;
    delete context;
    if (start != nullptr) start(parameter);
    return nullptr;
}

}  // namespace

ThreadHandle CreateRemoteThread(ProcessHandle process, unsigned long (*start)(void*),
                                void* parameter, std::uint64_t* thread_id) {
    if (!IsCurrentProcess(process)) {
        SetLastError(
            "CreateRemoteThread: cross-process thread creation requires task_for_pid, "
            "which needs root; this process does not have it");
        return nullptr;
    }
    if (start == nullptr) {
        SetLastError("CreateRemoteThread: null start routine");
        return nullptr;
    }
    auto* context = new (std::nothrow) StartContext{start, parameter};
    if (context == nullptr) {
        SetLastError("CreateRemoteThread: cannot allocate thread context");
        return nullptr;
    }
    auto* control = new (std::nothrow) ThreadControl{};
    if (control == nullptr) {
        delete context;
        SetLastError("CreateRemoteThread: cannot allocate thread handle");
        return nullptr;
    }
    // pthread_create 失败时 context 仍归本函数所有，必须回收。
    const int status = pthread_create(&control->thread, nullptr, &ThreadEntry, context);
    if (status != 0) {
        delete context;
        delete control;
        SetLastError("CreateRemoteThread: pthread_create failed with " + std::to_string(status));
        return nullptr;
    }
    control->id = static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(control->thread));
    // 登记为线程句柄，使 SuspendThread/ResumeThread 也能作用于它。
    // Windows 的 SuspendThread 对"任何线程句柄"都成立，不区分它来自 OpenThread 还是
    // CreateThread；若这里不登记，这类句柄会被下面的成员校验拒绝，等于把 Win32 的
    // 一种合法用法变成静默失败。它的身份是 pthread_t（owner_pid 保持 0），
    // 走 LocalMachPort 的本地分支。
    ThreadControlRegistry::Register(control);
    if (thread_id != nullptr) *thread_id = control->id;
    return reinterpret_cast<ThreadHandle>(control);
}

void CloseThreadHandle(ThreadHandle thread) {
    if (thread == nullptr) return;
    // 只释放句柄本身；不 join、不 cancel，与 CloseHandle 对线程的行为一致。
    ThreadControlRegistry::Remove(thread);
    delete thread;
}

// ---------------------------------------------------------------------------
// 跨进程线程身份：thread_id -> pid 登记表
// ---------------------------------------------------------------------------
//
// 为什么需要这张表：Win32 的 OpenThread 只有 thread_id（Windows 的线程 id 全系统
// 唯一），而 macOS 的线程标识只在一个 task 内有意义，挂起远端线程必须同时给出 pid。
// 唯一同时知道两者的时刻就是"枚举目标进程线程"的那一刻，所以由 TrackProcessThreads
// 记录、由 OpenThread 解析。未登记的 id 明确失败，不猜 pid、不默认当前进程。
//
// 与 win32_compat.hpp 的 ThreadHandleTable 的分工（刻意不复用）：那张表存的是
// pthread_t，只对本进程线程有意义，拿它去挂起远端线程会得到一个无意义的 pthread_t
// 并静默失败。本表存的是 (pid, 系统级 thread_id)，是跨进程身份。两者不是一回事。
namespace {

class RemoteThreadRegistry final {
public:
    static void Record(std::uint64_t thread_id, std::uint32_t pid) noexcept {
        if (thread_id == 0) return;
        std::lock_guard<std::mutex> lock(Mutex());
        Table()[thread_id] = pid;
    }
    [[nodiscard]] static bool Lookup(std::uint64_t thread_id, std::uint32_t& pid) noexcept {
        if (thread_id == 0) return false;
        std::lock_guard<std::mutex> lock(Mutex());
        const auto position = Table().find(thread_id);
        if (position == Table().end()) return false;
        pid = position->second;
        return true;
    }

private:
    // 与 HandleReaper / ThreadHandleTable 一样故意泄漏：进程退出阶段仍可能有线程查表，
    // 静态对象析构会造成 use-after-destruction。
    static std::mutex& Mutex() noexcept {
        static std::mutex* const mutex = new std::mutex();
        return *mutex;
    }
    static std::unordered_map<std::uint64_t, std::uint32_t>& Table() noexcept {
        static auto* const table = new std::unordered_map<std::uint64_t, std::uint32_t>();
        return *table;
    }
};

// 当前任务里 thread_id 对应的 mach 线程端口。
//
// 为什么每次调用都重新枚举而不缓存端口：mach port 会随线程退出而失效，缓存一个
// 失效端口会让后续 thread_suspend 以 KERN_INVALID_ARGUMENT 失败，且无法区分
// "线程没了"与"端口过期"。W12 的纪律要求挂起窗口逐个开关、不跨调用持有状态，
// 每次重查正好满足该约束。代价是每次挂起多一次 task_threads，相对一次内核挂起可忽略。
bool MachPortForThreadId(std::uint64_t thread_id, mach_port_t& port) noexcept {
    port = MACH_PORT_NULL;
    const mach_port_t task = ::mach_task_self();
    thread_act_array_t threads = nullptr;
    mach_msg_type_number_t thread_count = 0;
    if (::task_threads(task, &threads, &thread_count) != KERN_SUCCESS) return false;

    bool found = false;
    for (mach_msg_type_number_t index = 0; index < thread_count; ++index) {
        thread_identifier_info_data_t info{};
        mach_msg_type_number_t info_count = THREAD_IDENTIFIER_INFO_COUNT;
        const bool matches =
            ::thread_info(threads[index], THREAD_IDENTIFIER_INFO,
                          reinterpret_cast<thread_info_t>(&info), &info_count) == KERN_SUCCESS &&
            info.thread_id == thread_id;
        if (matches && !found) {
            port = threads[index];  // 所有权转出：不能在下面被 deallocate
            found = true;
            continue;
        }
        static_cast<void>(::mach_port_deallocate(task, threads[index]));
    }
    // 端口数组本身也要还：task_threads 把列表放在本任务的地址空间里。
    static_cast<void>(::vm_deallocate(task, reinterpret_cast<vm_address_t>(threads),
                                      static_cast<vm_size_t>(thread_count) * sizeof(thread_act_t)));
    return found;
}

// 线程当前的内核挂起计数，-1 表示查不到。
int SuspendCountOf(mach_port_t port) noexcept {
    thread_basic_info_data_t info{};
    mach_msg_type_number_t count = THREAD_BASIC_INFO_COUNT;
    if (::thread_info(port, THREAD_BASIC_INFO, reinterpret_cast<thread_info_t>(&info), &count) !=
        KERN_SUCCESS) {
        return -1;
    }
    return info.suspend_count;
}

// 本进程线程句柄 -> mach 线程端口。
//
// must_release 区分两种端口来源，这一点弄错就是 use-after-free 级别的错误：
//   * task_threads 找到的端口：我们持有引用，用完必须 mach_port_deallocate；
//   * pthread_mach_thread_np 借出的端口：属于 pthread 运行时，**不能**释放。
// 远程线程没有本进程端口，返回 false（它们走代理）。
bool LocalMachPort(const ThreadControl* control, mach_port_t& port, bool& must_release) noexcept {
    port = MACH_PORT_NULL;
    must_release = false;
    if (control->remote_thread_id != 0) {
        if (!MachPortForThreadId(control->remote_thread_id, port)) return false;
        must_release = true;
        return true;
    }
    // CreateRemoteThread 造出的本地线程没有系统级 id，身份就是 pthread_t 本身。
    if (control->thread == nullptr) return false;
    port = ::pthread_mach_thread_np(control->thread);
    return MACH_PORT_VALID(port) != 0;
}

}  // namespace

DWORD SuspendThreadHandle(ThreadHandle thread) {
    if (thread == nullptr) {
        SetLastError("SuspendThread: null thread handle");
        return kThreadOperationFailed;
    }
    // 先确认它确实是我们造的线程句柄：裸 HANDLE 可能是 CreateThread 的另一种结构，
    // 直接解引用会把对方字段当成 pid/thread_id 用。
    if (!ThreadControlRegistry::Contains(thread)) {
        SetLastError(
            "SuspendThread: handle is not an OpenThread handle; SuspendThread needs a thread "
            "handle produced by OpenThread");
        return kThreadOperationFailed;
    }
    // 本进程的线程：直接走 mach，并如实返回内核记录的前一个计数。
    if (thread->owner_pid == 0 || thread->owner_pid == g_process_id) {
        mach_port_t port = MACH_PORT_NULL;
        bool must_release = false;
        if (!LocalMachPort(thread, port, must_release)) {
            SetLastError("SuspendThread: thread is not alive in this process");
            return kThreadOperationFailed;
        }
        const int previous = SuspendCountOf(port);
        const kern_return_t status = ::thread_suspend(port);
        if (must_release) static_cast<void>(::mach_port_deallocate(::mach_task_self(), port));
        if (status != KERN_SUCCESS) {
            SetLastError("SuspendThread: thread_suspend failed with " + std::to_string(status));
            return kThreadOperationFailed;
        }
        // 计数读不到但挂起成功时返回 0：-1 表示"没挂起"，此处绝不能回 -1，
        // 否则调用点会把一个已冻结的线程当成没动过（见 module.hpp 的合同说明）。
        return previous < 0 ? 0u : static_cast<DWORD>(previous);
    }

    // 远端线程：必须经 root 特权代理。
    if (!anomaly::platform::macos::AgentSuspendThread(thread->owner_pid,
                                                      thread->remote_thread_id)) {
        SetLastError("SuspendThread(pid " + std::to_string(thread->owner_pid) + ", thread " +
                     std::to_string(thread->remote_thread_id) +
                     "): privilege agent refused or unavailable: " +
                     anomaly::platform::macos::AgentLastError());
        return kThreadOperationFailed;
    }
    // 代理协议只回成功/失败，不回挂起计数（AagResponse.value 在 Suspend 上未使用）。
    // 因此远端路径返回 0 表示"已挂起、前一个计数未知"，而不是回 -1 —— -1 的语义是
    // "没挂起"。调用点只用 `== (DWORD)-1` 判断，故该取舍不影响其分支。
    return 0u;
}

DWORD ResumeThreadHandle(ThreadHandle thread) {
    if (thread == nullptr) {
        SetLastError("ResumeThread: null thread handle");
        return kThreadOperationFailed;
    }
    if (!ThreadControlRegistry::Contains(thread)) {
        SetLastError(
            "ResumeThread: handle is not an OpenThread handle; ResumeThread needs a thread "
            "handle produced by OpenThread");
        return kThreadOperationFailed;
    }
    if (thread->owner_pid == 0 || thread->owner_pid == g_process_id) {
        mach_port_t port = MACH_PORT_NULL;
        bool must_release = false;
        if (!LocalMachPort(thread, port, must_release)) {
            SetLastError("ResumeThread: thread is not alive in this process");
            return kThreadOperationFailed;
        }
        const int previous = SuspendCountOf(port);
        // 计数为 0 时调 thread_resume 会返回 KERN_FAILURE(5)（实测），而 Win32 的
        // ResumeThread 对未挂起的线程返回 0 且不报错。按 Win32 语义短路，
        // 让重复 resume 成为幂等成功，而不是把"本来就没挂起"报成错误。
        if (previous == 0) {
            if (must_release) static_cast<void>(::mach_port_deallocate(::mach_task_self(), port));
            return 0u;
        }
        const kern_return_t status = ::thread_resume(port);
        if (must_release) static_cast<void>(::mach_port_deallocate(::mach_task_self(), port));
        if (status != KERN_SUCCESS) {
            SetLastError("ResumeThread: thread_resume failed with " + std::to_string(status));
            return kThreadOperationFailed;
        }
        return previous < 0 ? 0u : static_cast<DWORD>(previous);
    }

    if (!anomaly::platform::macos::AgentResumeThread(thread->owner_pid,
                                                     thread->remote_thread_id)) {
        SetLastError("ResumeThread(pid " + std::to_string(thread->owner_pid) + ", thread " +
                     std::to_string(thread->remote_thread_id) +
                     "): privilege agent refused or unavailable: " +
                     anomaly::platform::macos::AgentLastError());
        return kThreadOperationFailed;
    }
    return 0u;
}

bool TrackProcessThreads(std::uint32_t pid, std::size_t& count) {
    count = 0;
    const bool is_self = pid == 0 || pid == g_process_id;
    const std::uint32_t effective_pid = is_self ? g_process_id : pid;

    if (is_self) {
        const mach_port_t task = ::mach_task_self();
        thread_act_array_t threads = nullptr;
        mach_msg_type_number_t thread_count = 0;
        if (::task_threads(task, &threads, &thread_count) != KERN_SUCCESS) {
            SetLastError("TrackProcessThreads: task_threads failed for this process");
            return false;
        }
        for (mach_msg_type_number_t index = 0; index < thread_count; ++index) {
            thread_identifier_info_data_t info{};
            mach_msg_type_number_t info_count = THREAD_IDENTIFIER_INFO_COUNT;
            if (::thread_info(threads[index], THREAD_IDENTIFIER_INFO,
                              reinterpret_cast<thread_info_t>(&info), &info_count) == KERN_SUCCESS &&
                info.thread_id != 0) {
                RemoteThreadRegistry::Record(info.thread_id, effective_pid);
                ++count;
            }
            static_cast<void>(::mach_port_deallocate(task, threads[index]));
        }
        static_cast<void>(::vm_deallocate(
            task, reinterpret_cast<vm_address_t>(threads),
            static_cast<vm_size_t>(thread_count) * sizeof(thread_act_t)));
        return true;
    }

    // 远端：线程列表只能由代理提供（服务端用 task_threads 取到的是系统级标识）。
    std::vector<std::uint64_t> thread_ids(4096);
    std::size_t reported = 0;
    if (!anomaly::platform::macos::AgentThreads(pid, thread_ids.data(), thread_ids.size(),
                                                reported)) {
        SetLastError("TrackProcessThreads(pid " + std::to_string(pid) +
                     "): privilege agent unavailable or refused: " +
                     anomaly::platform::macos::AgentLastError());
        return false;
    }
    for (std::size_t index = 0; index < reported; ++index) {
        RemoteThreadRegistry::Record(thread_ids[index], pid);
    }
    count = reported;
    return true;
}

ThreadHandle OpenThread(DWORD desired_access, bool inherit_handle, DWORD thread_id) {
    static_cast<void>(inherit_handle);  // macOS 无句柄继承概念（与 CreateThread 一致）
    if (thread_id == 0) {
        SetLastError("OpenThread: zero thread id");
        return nullptr;
    }
    std::uint32_t owner_pid = 0;
    if (!RemoteThreadRegistry::Lookup(thread_id, owner_pid)) {
        SetLastError("OpenThread(thread " + std::to_string(thread_id) +
                     "): unknown thread id; macOS thread ids are only meaningful within a task, "
                     "so the owning pid must be recorded first by TrackProcessThreads");
        return nullptr;
    }
    auto* control = new (std::nothrow) ThreadControl{};
    if (control == nullptr) {
        SetLastError("OpenThread: cannot allocate thread handle");
        return nullptr;
    }
    control->owner_pid = owner_pid;
    control->remote_thread_id = thread_id;
    control->id = thread_id;
    // 登记后才能通过 SuspendThread/ResumeThread 的"确为本单元线程句柄"校验。
    ThreadControlRegistry::Register(control);
    // 请求的访问位在 macOS 上无法逐位校验：没有 ACL 这个概念，mach 端口也没有对应的
    // 权限细分。**因此 desired_access 被忽略**，不据此拒绝——这是与 Win32 的已知偏差，
    // 记在交付文档里而不是在这里假装检查过。真正的门是 pid：跨进程必须有 root 代理且
    // 目标在白名单内（见 SuspendThreadHandle 的远端分支）。
    static_cast<void>(desired_access);
    return reinterpret_cast<ThreadHandle>(control);
}

std::uintptr_t GetModuleHandle(std::wstring_view name) {
    // 空白名单表示主模块，对应 GetModuleHandleW(nullptr)。
    const auto module = ue5mem::FindModule(name);
    return module ? module->base : 0;
}

std::uintptr_t LoadLibrary(std::wstring_view path) {
    if (path.empty()) {
        SetLastError("LoadLibrary: empty module path");
        return 0;
    }
    // 已经加载过的库：直接返回映像基址，既省一次 dlopen 引用计数，也保证与
    // GetModuleHandle 的返回值一致。
    if (const auto existing = ue5mem::FindModule(path)) {
        return existing->base;
    }
    const std::string narrow = ue5mem::ToNarrowPath(path);
    // RTLD_LAZY 与 Windows 的默认加载行为接近：符号在使用时才解析。
    void* const handle = dlopen(narrow.c_str(), RTLD_LAZY | RTLD_LOCAL);
    if (handle == nullptr) {
        const char* reason = dlerror();
        SetLastError("LoadLibrary('" + narrow + "'): " +
                     (reason != nullptr ? std::string(reason) : std::string("dlopen failed")));
        return 0;
    }
    // 语义差异（有意为之，调用方必须知道）：Windows 的 HMODULE 就是映像基址，
    // 而 macOS 的 dlopen handle 是一个不透明值，dladdr 对它恒失败（实测），
    // 无法可靠地反查基址。因此这里返回 handle 本身，并让 GetProcAddress /
    // FreeLibrary 都同时接受 handle 与映像基址两种形态；需要基址的调用方走
    // GetModuleHandle(路径) 而不是对 LoadLibrary 的返回值做地址运算。
    return reinterpret_cast<std::uintptr_t>(handle);
}

void* GetProcAddress(std::uintptr_t module, std::string_view name) {
    if (name.empty()) {
        SetLastError("GetProcAddress: empty symbol name");
        return nullptr;
    }
    const std::string symbol(name);
    if (module == 0) {
        // Windows 上对空模块调用是未定义行为；这里明确按 RTLD_DEFAULT 全局解析，
        // 让调用方的常见写法（先 GetModuleHandle，再 GetProcAddress）不会静默失败。
        void* const address = dlsym(RTLD_DEFAULT, symbol.c_str());
        if (address == nullptr) {
            const char* reason = dlerror();
            SetLastError("GetProcAddress('" + symbol + "'): " +
                         (reason != nullptr ? std::string(reason) : "symbol not found"));
        }
        return address;
    }
    // module 可能是映像基址（Windows 语义），也可能是 LoadLibrary 的兜底 handle。
    // 先按映像基址处理：dladdr 反查出所属镜像路径，再 NOLOAD 拿 handle。
    void* handle = nullptr;
    Dl_info info{};
    if (dladdr(reinterpret_cast<const void*>(module), &info) != 0 && info.dli_fname != nullptr) {
        handle = dlopen(info.dli_fname, RTLD_LAZY | RTLD_NOLOAD);
    }
    if (handle == nullptr) {
        // 不是可 dladdr 的地址：当作 dlopen handle 直接试。
        handle = reinterpret_cast<void*>(module);
        if (dlsym(handle, symbol.c_str()) == nullptr) {
            const char* reason = dlerror();
            SetLastError("GetProcAddress('" + symbol + "'): module at " +
                         std::to_string(module) + " is not resolvable (" +
                         (reason != nullptr ? reason : "not found") + ")");
            return nullptr;
        }
        return dlsym(handle, symbol.c_str());
    }
    void* const address = dlsym(handle, symbol.c_str());
    dlclose(handle);
    if (address == nullptr) {
        const char* reason = dlerror();
        SetLastError("GetProcAddress('" + symbol + "'): " +
                     (reason != nullptr ? std::string(reason) : "symbol not found"));
    }
    return address;
}

bool FreeLibrary(std::uintptr_t module) {
    if (module == 0) {
        SetLastError("FreeLibrary: null module");
        return false;
    }
    // 与 GetProcAddress 相同，接受映像基址或 dlopen handle 两种形态。
    void* handle = nullptr;
    Dl_info info{};
    if (dladdr(reinterpret_cast<const void*>(module), &info) != 0 && info.dli_fname != nullptr) {
        // 主可执行文件由 dyld 持有，dlclose 无意义，明确返回 false 而不是假装成功。
        if (std::strcmp(info.dli_fname, _dyld_get_image_name(0)) == 0) {
            SetLastError("FreeLibrary: the main executable cannot be unloaded");
            return false;
        }
        handle = dlopen(info.dli_fname, RTLD_LAZY | RTLD_NOLOAD);
    }
    if (handle == nullptr) {
        handle = reinterpret_cast<void*>(module);
    }
    if (dlclose(handle) != 0) {
        const char* reason = dlerror();
        SetLastError("FreeLibrary: dlclose failed (" +
                     std::string(reason != nullptr ? reason : "unknown reason") + ")");
        return false;
    }
    return true;
}

const char* LastProcessError() noexcept {
    return t_last_error.c_str();
}

}  // namespace win32
}  // namespace ue5mem