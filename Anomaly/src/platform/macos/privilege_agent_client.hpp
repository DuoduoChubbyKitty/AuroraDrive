#pragma once

// 与 root 特权代理（aurora-anomaly-agent）通信的客户端。
//
// 为什么需要它：本平台单元只操作当前进程（见 module.hpp 顶部说明）。但
// `src/launcher/manual_map.cpp` 的载体线程选择必须枚举**目标进程**的线程、逐个
// 挂起、读 Rip、再恢复。跨进程的 task_for_pid 在 macOS 上需要 root，而被注入的
// dylib 以宿主进程（游戏）的权限运行，永远拿不到 root。因此这条能力必须由
// 一个以 root 身份运行、由 launchd 按需拉起的独立进程承担（并非常驻：客户端
// connect 时 launchd 才 spawn，空转 30 秒退出），本文件是它的客户端。
//
// 分工边界：本文件只负责"把请求序列化、发出去、把失败原因翻译成人能看懂的话"。
// 协议格式是两侧仓库共享的契约，见下面的 AagRequest/AagResponse —— 服务端的实现
// 在 AuroraDrive 的安装脚本里，两边必须逐字节一致（同为 arm64 小端，不做字节序转换）。
//
// 安全边界：代理是本机上的一个 root 能力通道。客户端不参与鉴权——鉴权完全在
// 服务端（对端 uid / 可执行路径 / 代码签名 / pid 白名单）。客户端能做的只有
// 如实报告"被拒绝了"，不要把它当成"代理不可用"含糊掉。

#include <cstddef>
#include <cstdint>
#include <string>

namespace anomaly::platform::macos {

// 代理的固定路径。两侧都用这个常量：安装脚本写在这里，客户端只读不写。
inline constexpr const char* kPrivilegeAgentSocketPath = "/private/var/run/aurora-anomaly-agent.sock";

// 协议版本。协议头里逐条携带，服务端版本不匹配时返回 EPROTONOSUPPORT 而不是
// 按错位的字段解析——两个仓库独立发版，版本不对齐是常态而非异常。
//
// v2（2026-11-28）新增 RunDlopen：请求体加 512 字节路径字段（40 → 552），响应体
// 加 stage 字段说明失败停在哪一步（16 → 24）。两侧必须同时升级，v1 请求会被
// 服务端按 EPROTONOSUPPORT 拒绝。
inline constexpr std::uint16_t kPrivilegeAgentProtocolVersion = 2;
inline constexpr std::uint32_t kPrivilegeAgentMagic = 0x31474141u;  // 'AAG1'

// 操作码。数值是线上契约，改动等于协议升级。
enum class AgentOperation : std::uint16_t {
    Ping = 1,
    TaskForPid = 2,
    Read = 3,
    Suspend = 4,
    Resume = 5,
    Threads = 6,
    RunDlopen = 7,
};

// 请求/响应头。定宽、小端、不含指针——两侧都是 arm64 小端，不做字节序转换。
struct AagRequest {
    std::uint32_t magic;
    std::uint16_t version;
    std::uint16_t op;
    std::int32_t pid;
    std::uint64_t address;
    std::uint64_t size;
    std::uint64_t thread_id;
    char path[512];  // v2：NUL 结尾的 UTF-8 路径，仅 RunDlopen 使用
};

struct AagResponse {
    std::uint32_t magic;
    std::uint32_t status;  // 0 = ok，其余为 errno 或自定义码
    std::uint64_t value;   // pid / 线程数 / 实际读取字节数；RunDlopen 时为 dlopen 句柄
    std::uint32_t stage;   // v2：0 = 成功；失败时说明停在哪一步（见 AgentStage）
    std::uint32_t reserved;
};

// 布局是跨仓库契约：两侧必须逐字节一致，且顺序固定（小端不转换，字段错位等于
// 静默解读错误数据）。sizeof 只能证明总长度，不能证明字段位置——所以尺寸与偏移
// 都钉死：v1 是 40/16，v2 因请求体加 512 字节 path、响应体加 stage/reserved 而
// 变成 552/24。
static_assert(sizeof(AagRequest) == 552, "wire layout is a cross-repo contract");
static_assert(sizeof(AagResponse) == 24, "wire layout is a cross-repo contract");
static_assert(offsetof(AagRequest, path) == 40, "path must sit after the fixed v1 header");
static_assert(offsetof(AagResponse, stage) == 16, "stage must sit after the fixed v1 body");

// 代理是否可用：只看 socket 是否存在且能连上，不代表当前调用方被授权。
// 用途是把"没装代理"与"装了但拒绝我"区分开——这两种故障的处理方式完全不同。
bool AgentAvailable();

// 取目标进程的 task port。成功返回 true 并把 pid 写入 task_port_out。
// 该端口不交给调用方做任意內存操作：真正跨进程读走 AgentReadMemory。
bool AgentTaskForPid(std::uint32_t pid, std::uint64_t& task_port_out);

// 从目标进程读 size 字节到 buffer。成功时 bytes_read 为实际读取字节数。
bool AgentReadMemory(std::uint32_t pid, std::uint64_t address, void* buffer, std::size_t size,
                     std::size_t& bytes_read);

// 挂起/恢复目标进程中的某个线程。thread_id 是线程标识（与 SnapshotThreads 得到的一致）。
//
// 这两个操作属于"改变目标进程状态"，服务端有独立于读取的授权开关
// （默认关闭）。客户端不隐藏这一点：被拒绝时诊断信息要说明是授权问题。
bool AgentSuspendThread(std::uint32_t pid, std::uint64_t thread_id);
bool AgentResumeThread(std::uint32_t pid, std::uint64_t thread_id);

// 枚举目标进程的线程，输出线程标识列表。
bool AgentThreads(std::uint32_t pid, std::uint64_t* thread_ids, std::size_t capacity,
                  std::size_t& count);

// 让白名单目标进程 dlopen 指定路径。成功时 handle_out 为目标进程内 dlopen 的句柄。
// 失败时返回 false，error 里写明停在哪一步（stage），而不是只给"失败"。
//
// 为什么 stage 是必需品：这个 op 内部要依次经过 pid 白名单、task_for_pid、线程枚举、
// 载体选择、挂起、读写线程状态、目标进程分配与改写、恢复、等待桩完成等 14 个步骤
// （编号见 `macos-port/tasks/stage2-rundlopen.md` §4）。只回一句"失败"，现场没法区分
// "pid 不在白名单"和"没找到可用载体"——两者的处置方式完全不同。error 里同时带
// response.status（errno 类数值），因为 stage 只说明停在哪一步，不说明那一步为什么失败。
//
// 该 op 改变目标进程状态，服务端用与 Suspend/Resume 相同的授权开关（默认关闭），
// 所以未授权时表现为 status = EACCES，且 stage 指向服务端实际停下的那一步。
// path 为空、超过线上字段容量（512 字节、必须 NUL 结尾）或含内嵌 NUL 时本地直接拒绝，
// 不发出请求——截断后的路径会让代理去 dlopen 另一个文件。
bool AgentRunDlopen(std::uint32_t pid, const std::string& path, std::uint64_t& handle_out,
                    std::string& error);

// 最近一次失败的**具体**原因（"socket 不存在" / "权限被拒绝" / "代理拒绝" /
// "响应格式错误"）。返回进程内静态字符串，调用方无需释放。
// 与 module.cpp 的 LastProcessError 分开：那条通道归平台内存单元，这里不抢占。
const char* AgentLastError() noexcept;

}  // namespace anomaly::platform::macos
