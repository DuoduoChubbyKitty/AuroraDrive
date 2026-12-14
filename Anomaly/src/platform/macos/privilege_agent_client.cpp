#include "privilege_agent_client.hpp"

#include <pthread.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#include <cerrno>
#include <cstring>
#include <new>

namespace anomaly::platform::macos {
namespace {

// 单次读取上限。与服务端一致：超过这个值会先被服务端拒绝，本地提前拒绝可以
// 省一次往返，也避免调用方一个笔误就申请几个 GB 的临时缓冲。
constexpr std::uint64_t kMaxReadSize = 4u * 1024u * 1024u;

// 连接与等待超时。代理是本地进程，正常往返是微秒级；设超时是为了让"代理卡死"
// 表现为一次可诊断的失败，而不是让被注入的宿主进程无限期挂在这里。
constexpr int kSocketTimeoutSeconds = 5;

// 最近一次失败原因。用 pthread key 承载而非 thread_local：本转发单元会被链接进
// Core，而 Core 是手工映射加载的，不能携带 loader-managed 静态 TLS
// （AGENTS.md）。pthread key 是可销毁的堆字符串，与 module.cpp 的
// LastErrorKey 同一模式。
void DestroyAgentError(void* value) {
    delete static_cast<char*>(value);
}

pthread_key_t AgentErrorKey() noexcept {
    static pthread_key_t key = [] {
        pthread_key_t created{};
        if (pthread_key_create(&created, &DestroyAgentError) != 0) {
            return static_cast<pthread_key_t>(-1);
        }
        return created;
    }();
    return key;
}

// 记录失败原因。诊断信息必须能区分"没装代理"和"被拒绝"，所以每条失败都带
// 具体阶段名，不写笼统的 "agent failed"。
void SetAgentError(const char* stage, const char* detail) noexcept {
    const pthread_key_t key = AgentErrorKey();
    if (key == static_cast<pthread_key_t>(-1)) return;

    const char* const safe_detail = detail != nullptr ? detail : "";
    const std::size_t stage_length = std::strlen(stage);
    const std::size_t detail_length = std::strlen(safe_detail);
    auto* message = new (std::nothrow) char[stage_length + detail_length + 3];
    if (message == nullptr) return;
    std::memcpy(message, stage, stage_length);
    message[stage_length] = ':';
    message[stage_length + 1] = ' ';
    std::memcpy(message + stage_length + 2, safe_detail, detail_length);
    message[stage_length + 2 + detail_length] = '\0';

    // 覆盖本线程上一条消息：先取旧指针再写入，最后释放，避免 key 已指向新值
    // 时再把新值删掉。
    void* const previous = ::pthread_getspecific(key);
    if (::pthread_setspecific(key, message) != 0) {
        delete[] message;
        return;
    }
    delete[] static_cast<char*>(previous);
}

// errno 到可读原因的映射。只覆盖本协议实际会遇到的码，其余回退 strerror。
const char* DescribeErrno(int code) noexcept {
    switch (code) {
        case 0: return "ok";
        case EPERM: return "permission denied by agent (auth, whitelist, or state-change gate)";
        case EACCES: return "agent refuses state-changing operations (suspend/resume not authorised)";
        case ENOENT: return "not found (socket missing or peer gone)";
        case ECONNREFUSED: return "connection refused (daemon not listening)";
        case ESRCH: return "no such process or thread";
        case EINVAL: return "invalid argument (size or address range)";
        case EFAULT: return "target memory range is not readable";
        case ENOMEM: return "agent out of memory";
        case EBADMSG: return "protocol magic mismatch";
        case EPROTONOSUPPORT: return "protocol version mismatch";
        case ENOSYS: return "operation not implemented by agent";
        case ETIMEDOUT: return "agent did not answer within timeout";
        default: return std::strerror(code);
    }
}

// stage 码到可读步骤名的映射（编号定义见 `macos-port/tasks/stage2-rundlopen.md` §4，
// 与代理侧 switch 的 case 值逐条对应）。返回 nullptr 表示未知 stage——调用方必须把
// 原始数字带上，否则"失败"又重新变成不可诊断的一句话。
const char* DescribeStage(std::uint32_t stage) noexcept {
    switch (stage) {
        case 0: return "success";
        case 1: return "argument rejected";
        case 2: return "target pid not whitelisted";
        case 3: return "task_for_pid failed";
        case 4: return "thread enumeration failed";
        case 5: return "no usable carrier found";
        case 6: return "carrier suspend failed";
        case 7: return "thread_get_state failed";
        case 8: return "target allocation failed";
        case 9: return "trampoline build / write / protect failed";
        case 10: return "thread_set_state failed";
        case 11: return "resume failed";
        case 12: return "stub result timeout (stub never completed)";
        case 13: return "dlopen returned NULL inside target";
        case 14: return "cleanup failed";
        // 15/16 超出 stage2-rundlopen.md §4 的 0-14 序列，是 agent 侧的扩展码：
        // 15 = 协议与鉴权都通过、但注入功能本身尚未实现（这是"功能待做"，不是故障）；
        // 16 = v1 老操作没有逐步分类，统一归为"操作失败"。
        // 两者都必须有可读文案，否则调用方只会看到 "unknown stage code"，把"功能待做"
        // 误当成"代码写错了"。
        case 15: return "valid request, injection not implemented";
        case 16: return "operation failed";
        default: return nullptr;
    }
}

// 把"代理说它停在了哪一步 + 那一步的 errno"拼成一条可诊断的句子。
// 两段都要带上：stage 说明停在哪，status 说明为什么停，少任何一个都得回去重放现场。
std::string DescribeDlopenFailure(const AagResponse& response) {
    const char* const stage_name = DescribeStage(response.stage);
    std::string message = "stage ";
    message += std::to_string(response.stage);
    message += " (";
    if (stage_name != nullptr) {
        message += stage_name;
    } else {
        message += "unknown stage code";
    }
    message += "); status ";
    message += std::to_string(response.status);
    message += " (";
    message += DescribeErrno(static_cast<int>(response.status));
    message += ")";
    return message;
}

// 完整写入：处理短写与 EINTR。返回 false 时 detail 已设置。
bool WriteAll(int fd, const void* data, std::size_t size, const char** detail) {
    const auto* cursor = static_cast<const std::uint8_t*>(data);
    std::size_t remaining = size;
    while (remaining > 0) {
        // MSG_NOSIGNAL：对端已关闭时返回 EPIPE 而不是用 SIGPIPE 杀掉宿主进程。
        const ssize_t written = ::send(fd, cursor, remaining, MSG_NOSIGNAL);
        if (written < 0) {
            if (errno == EINTR) continue;
            *detail = "send failed";
            return false;
        }
        if (written == 0) {
            *detail = "send returned 0";
            return false;
        }
        cursor += written;
        remaining -= static_cast<std::size_t>(written);
    }
    return true;
}

// 完整读取：处理短读与 EINTR。对端提前关闭视为失败（半包不能当成功）。
bool ReadAll(int fd, void* data, std::size_t size, const char** detail) {
    auto* cursor = static_cast<std::uint8_t*>(data);
    std::size_t remaining = size;
    while (remaining > 0) {
        const ssize_t got = ::read(fd, cursor, remaining);
        if (got < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                *detail = "agent response timed out";
                return false;
            }
            *detail = "recv failed";
            return false;
        }
        if (got == 0) {
            *detail = "agent closed the connection mid-response";
            return false;
        }
        cursor += got;
        remaining -= static_cast<std::size_t>(got);
    }
    return true;
}

// 一次完整的"连接 → 发请求 → 收响应（可选 payload）"。
// 每次调用新建连接：协议是无状态的，复用连接省下的 1 次本地 connect 抵不上
// 连接状态机在异常路径上的复杂度（超时半关闭、代理重启后陈旧 fd）。
bool Exchange(const AagRequest& request, AagResponse& response, std::uint8_t* payload,
              std::size_t payload_capacity, std::size_t& payload_size, const char** stage) {
    payload_size = 0;

    const int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        *stage = "socket";
        return false;
    }

    struct timeval timeout {};
    timeout.tv_sec = kSocketTimeoutSeconds;
    timeout.tv_usec = 0;
    ::setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    ::setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));

    sockaddr_un address {};
    address.sun_family = AF_UNIX;
    // 路径长度在编译期已知；这里显式检查，避免 strcpy 溢出到 sun_path 之外。
    const std::size_t path_length = std::strlen(kPrivilegeAgentSocketPath);
    if (path_length >= sizeof(address.sun_path)) {
        *stage = "socket path";
        ::close(fd);
        return false;
    }
    std::memcpy(address.sun_path, kPrivilegeAgentSocketPath, path_length + 1);

    bool ok = false;
    const char* detail = nullptr;
    do {
        if (::connect(fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) != 0) {
            *stage = errno == ENOENT ? "agent not installed" : "connect";
            detail = DescribeErrno(errno);
            break;
        }
        if (!WriteAll(fd, &request, sizeof(request), &detail)) {
            *stage = "request";
            break;
        }
        if (!ReadAll(fd, &response, sizeof(response), &detail)) {
            *stage = "response header";
            break;
        }
        if (response.magic != kPrivilegeAgentMagic) {
            *stage = "response header";
            detail = DescribeErrno(EBADMSG);
            break;
        }
        if (response.status != 0) {
            *stage = "agent refused";
            detail = DescribeErrno(static_cast<int>(response.status));
            break;
        }
        if (payload != nullptr && response.value > 0) {
            if (response.value > payload_capacity) {
                *stage = "response payload";
                detail = "agent returned more bytes than requested";
                break;
            }
            if (!ReadAll(fd, payload, static_cast<std::size_t>(response.value), &detail)) {
                *stage = "response payload";
                break;
            }
            payload_size = static_cast<std::size_t>(response.value);
        }
        ok = true;
    } while (false);

    ::close(fd);
    if (!ok) SetAgentError(*stage, detail);
    return ok;
}

}  // namespace

bool AgentAvailable() {
    const int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        SetAgentError("socket", DescribeErrno(errno));
        return false;
    }
    sockaddr_un address {};
    address.sun_family = AF_UNIX;
    const std::size_t path_length = std::strlen(kPrivilegeAgentSocketPath);
    if (path_length >= sizeof(address.sun_path)) {
        ::close(fd);
        SetAgentError("socket path", "agent socket path exceeds sockaddr_un capacity");
        return false;
    }
    std::memcpy(address.sun_path, kPrivilegeAgentSocketPath, path_length + 1);
    const int connected =
        ::connect(fd, reinterpret_cast<sockaddr*>(&address), sizeof(address));
    ::close(fd);
    if (connected != 0) {
        // 这里不算"失败"而算"不可用"：没装代理是正常部署状态，也要给具体原因。
        SetAgentError(errno == ENOENT ? "agent not installed" : "connect", DescribeErrno(errno));
        return false;
    }
    return true;
}

bool AgentTaskForPid(std::uint32_t pid, std::uint64_t& task_port_out) {
    task_port_out = 0;
    AagRequest request {};
    request.magic = kPrivilegeAgentMagic;
    request.version = kPrivilegeAgentProtocolVersion;
    request.op = static_cast<std::uint16_t>(AgentOperation::TaskForPid);
    request.pid = static_cast<std::int32_t>(pid);

    AagResponse response {};
    std::size_t payload_size = 0;
    const char* stage = nullptr;
    if (!Exchange(request, response, nullptr, 0, payload_size, &stage)) return false;
    // 代理不把 mach port 名字回传（端口名字符只在其所属进程内有效，跨进程传过来
    // 也没有意义）。这里返回 1 表示"代理已确认拿到 task port"，真正的读取走
    // AgentReadMemory。调用方不应把该值当句柄使用。
    task_port_out = 1;
    return true;
}

bool AgentReadMemory(std::uint32_t pid, std::uint64_t address, void* buffer, std::size_t size,
                     std::size_t& bytes_read) {
    bytes_read = 0;
    if (buffer == nullptr) {
        SetAgentError("read", "null destination buffer");
        return false;
    }
    if (size == 0) {
        SetAgentError("read", "zero size request");
        return false;
    }
    if (size > kMaxReadSize) {
        SetAgentError("read", "requested size exceeds the agent's 4 MiB limit");
        return false;
    }

    AagRequest request {};
    request.magic = kPrivilegeAgentMagic;
    request.version = kPrivilegeAgentProtocolVersion;
    request.op = static_cast<std::uint16_t>(AgentOperation::Read);
    request.pid = static_cast<std::int32_t>(pid);
    request.address = address;
    request.size = size;

    AagResponse response {};
    std::size_t payload_size = 0;
    const char* stage = nullptr;
    if (!Exchange(request, response, static_cast<std::uint8_t*>(buffer), size, payload_size,
                  &stage)) {
        return false;
    }
    bytes_read = payload_size;
    return true;
}

bool AgentSuspendThread(std::uint32_t pid, std::uint64_t thread_id) {
    AagRequest request {};
    request.magic = kPrivilegeAgentMagic;
    request.version = kPrivilegeAgentProtocolVersion;
    request.op = static_cast<std::uint16_t>(AgentOperation::Suspend);
    request.pid = static_cast<std::int32_t>(pid);
    request.thread_id = thread_id;

    AagResponse response {};
    std::size_t payload_size = 0;
    const char* stage = nullptr;
    return Exchange(request, response, nullptr, 0, payload_size, &stage);
}

bool AgentResumeThread(std::uint32_t pid, std::uint64_t thread_id) {
    AagRequest request {};
    request.magic = kPrivilegeAgentMagic;
    request.version = kPrivilegeAgentProtocolVersion;
    request.op = static_cast<std::uint16_t>(AgentOperation::Resume);
    request.pid = static_cast<std::int32_t>(pid);
    request.thread_id = thread_id;

    AagResponse response {};
    std::size_t payload_size = 0;
    const char* stage = nullptr;
    return Exchange(request, response, nullptr, 0, payload_size, &stage);
}

bool AgentThreads(std::uint32_t pid, std::uint64_t* thread_ids, std::size_t capacity,
                  std::size_t& count) {
    count = 0;
    if (thread_ids == nullptr || capacity == 0) {
        SetAgentError("threads", "null output buffer or zero capacity");
        return false;
    }

    AagRequest request {};
    request.magic = kPrivilegeAgentMagic;
    request.version = kPrivilegeAgentProtocolVersion;
    request.op = static_cast<std::uint16_t>(AgentOperation::Threads);
    request.pid = static_cast<std::int32_t>(pid);

    AagResponse response {};
    std::size_t payload_size = 0;
    const char* stage = nullptr;
    // 线程标识列表按 u64 数组随 payload 回传，容量由调用方给定。
    if (!Exchange(request, response, reinterpret_cast<std::uint8_t*>(thread_ids),
                  capacity * sizeof(std::uint64_t), payload_size, &stage)) {
        return false;
    }
    count = payload_size / sizeof(std::uint64_t);
    return true;
}

bool AgentRunDlopen(std::uint32_t pid, const std::string& path, std::uint64_t& handle_out,
                    std::string& error) {
    handle_out = 0;
    error.clear();

    // detail 不带 "run-dlopen: " 前缀：SetAgentError 自己会加阶段名，两边都加会得到
    // "run-dlopen: run-dlopen: ..."。前缀只在拼给调用方的 error 上加一次。
    std::string detail;

    // 本地能判的都先判：截断后的路径会让代理去 dlopen 另一个文件，那种失败要到
    // 目标进程里才暴露。容量是 sizeof(path) 而不是 -1——线上字段要求 NUL 结尾。
    if (path.empty()) {
        detail = "rejected before send: path is empty";
    } else if (path.size() >= sizeof(AagRequest::path)) {
        // 报"含 NUL 共需多少"而不是裸 size：512 字节的路径要 513 字节才放得下，
        // 只说"需要 512，字段是 512"读起来像应该放得下。
        detail = "rejected before send: path needs ";
        detail += std::to_string(path.size() + 1);
        detail += " bytes including the NUL terminator, but the wire field holds ";
        detail += std::to_string(sizeof(AagRequest::path));
    } else if (path.find('\0') != std::string::npos) {
        detail = "rejected before send: path contains an embedded NUL";
    }
    if (!detail.empty()) {
        error = "run-dlopen: ";
        error += detail;
        SetAgentError("run-dlopen", detail.c_str());
        return false;
    }

    AagRequest request {};
    request.magic = kPrivilegeAgentMagic;
    request.version = kPrivilegeAgentProtocolVersion;
    request.op = static_cast<std::uint16_t>(AgentOperation::RunDlopen);
    request.pid = static_cast<std::int32_t>(pid);
    std::memcpy(request.path, path.data(), path.size());
    request.path[path.size()] = '\0';  // 其余字节由 `{}` 归零，无需再清

    AagResponse response {};
    std::size_t payload_size = 0;
    const char* stage = nullptr;
    const bool exchanged = Exchange(request, response, nullptr, 0, payload_size, &stage);

    // 回显的 magic 才能证明"代理确实答了"。Exchange 在 status != 0 时统一报
    // "agent refused" 并丢掉 stage，而 stage 才是这个 op 最需要的诊断字段——
    // 所以只要对端真的回了帧，就用响应体自己拼消息，覆盖那条通用描述。
    if (exchanged && response.stage == 0) {
        handle_out = response.value;
        return true;
    }
    if (response.magic == kPrivilegeAgentMagic) {
        detail = DescribeDlopenFailure(response);
        SetAgentError("run-dlopen", detail.c_str());
    } else {
        // 连不上 / 半包 / 超时：Exchange 已把具体原因（"agent not installed" /
        // "connect" / "response header"）写进诊断通道，转述它，不要用笼统的
        // stage 描述覆盖掉更精确的传输层原因。
        detail = AgentLastError();
    }
    error = "run-dlopen: ";
    error += detail;
    return false;
}

const char* AgentLastError() noexcept {
    const pthread_key_t key = AgentErrorKey();
    if (key == static_cast<pthread_key_t>(-1)) return "agent diagnostic channel unavailable";
    void* const value = ::pthread_getspecific(key);
    return value != nullptr ? static_cast<const char*>(value)
                            : "no privilege agent error recorded on this thread";
}

}  // namespace anomaly::platform::macos
