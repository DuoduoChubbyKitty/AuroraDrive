#include "anomaly/repository_network.hpp"
#include "anomaly/sdk/version.h"

// 本文件负责把仓库里的制品下载到本地。Windows 侧用 WinHTTP + Shlwapi 的 URL 解析；
// macOS 侧不做"自拼 socket + TLS"——那条路要么引入第三方的 OpenSSL，要么自己实现
// TLS 校验，两者都是在把安全边界往自己手里揽。改用系统自带的 libcurl：它链接的是
// SecureTransport（系统信任链），HTTP/2、重定向、证书校验都由系统负责。
//
// 之所以不用 popen 调 curl 命令行：URL 来自配置/索引文件，拼进 shell 命令行会构成
// 命令注入面（`;`、`$()`、反引号都会被解释）。C API 直接把 URL 当数据传入，没有这个风险。
#if defined(_WIN32)
#include <Windows.h>
#include <Shlwapi.h>
#include <winhttp.h>
#else
#include <CoreFoundation/CoreFoundation.h>
#include <curl/curl.h>

#include <cstdio>
// GetCurrentThreadId 与 MultiByteToWideChar 等从兼容层取，避免每个调用点写平台分支。
#include "anomaly/win32_compat.hpp"
#endif

#include <array>
#include <condition_variable>
#include <deque>
#include <fstream>
#include <mutex>
#include <stop_token>
#include <thread>

namespace anomaly {
namespace {

#define ANOMALY_WIDEN_VERSION_IMPL(value) L##value
#define ANOMALY_WIDEN_VERSION(value) ANOMALY_WIDEN_VERSION_IMPL(value)

constexpr wchar_t kRepositoryUserAgent[] =
    L"Anomaly/" ANOMALY_WIDEN_VERSION(ANOMALY_SDK_VERSION_STRING) L" repository";

#undef ANOMALY_WIDEN_VERSION
#undef ANOMALY_WIDEN_VERSION_IMPL

RepositoryNetworkResult Failure(
    RepositoryNetworkError error, std::string message, std::uint32_t thread_id) {
    return {error, std::move(message), 0, thread_id};
}

#if defined(_WIN32)

class WinHttpHandle final {
public:
    WinHttpHandle() = default;
    explicit WinHttpHandle(HINTERNET value) : value_(value) {}
    ~WinHttpHandle() { if (value_ != nullptr) WinHttpCloseHandle(value_); }
    WinHttpHandle(const WinHttpHandle&) = delete;
    WinHttpHandle& operator=(const WinHttpHandle&) = delete;
    [[nodiscard]] HINTERNET get() const noexcept { return value_; }
private:
    HINTERNET value_{};
};

#endif  // _WIN32

bool PublishTemporary(
    const std::filesystem::path& temporary, const std::filesystem::path& destination) {
    std::error_code error;
    std::filesystem::create_directories(destination.parent_path(), error);
    if (error) return false;
#if defined(_WIN32)
    return MoveFileExW(temporary.c_str(), destination.c_str(),
        MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != FALSE;
#else
    std::filesystem::rename(temporary, destination, error);
    return !error;
#endif
}

#if defined(_WIN32)

RepositoryNetworkResult CopyLocal(
    const RepositoryNetworkRequest& request, std::stop_token stop_token,
    std::uint32_t thread_id) {
    std::wstring uri;
    const int required = MultiByteToWideChar(
        CP_UTF8, MB_ERR_INVALID_CHARS, request.uri.data(),
        static_cast<int>(request.uri.size()), nullptr, 0);
    if (required <= 0) return Failure(RepositoryNetworkError::InvalidUri, "file URI is invalid", thread_id);
    uri.resize(required);
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, request.uri.data(),
        static_cast<int>(request.uri.size()), uri.data(), required);
    std::wstring path(32768, L'\0');
    DWORD path_size = static_cast<DWORD>(path.size());
    if (FAILED(PathCreateFromUrlW(uri.c_str(), path.data(), &path_size, 0))) {
        return Failure(RepositoryNetworkError::InvalidUri, "file URI path is invalid", thread_id);
    }
    path.resize(path_size);
    std::ifstream input(path, std::ios::binary);
    if (!input) return Failure(RepositoryNetworkError::IoFailure, "local artifact open failed", thread_id);
    std::error_code error;
    std::filesystem::create_directories(request.destination.parent_path(), error);
    const auto temporary = request.destination.wstring() + L".download";
    std::ofstream output(temporary, std::ios::binary | std::ios::trunc);
    std::array<char, 64U * 1024U> buffer{};
    std::uint64_t total{};
    while (input && !stop_token.stop_requested()) {
        input.read(buffer.data(), static_cast<std::streamsize>(buffer.size()));
        const auto count = input.gcount();
        if (count <= 0) break;
        total += static_cast<std::uint64_t>(count);
        if (total > request.maximum_bytes) {
            output.close(); std::filesystem::remove(temporary, error);
            return Failure(RepositoryNetworkError::SizeLimitExceeded, "local artifact exceeds limit", thread_id);
        }
        output.write(buffer.data(), count);
        if (!output) break;
    }
    output.close();
    if (stop_token.stop_requested()) {
        std::filesystem::remove(temporary, error);
        return Failure(RepositoryNetworkError::Stopped, "transfer stopped", thread_id);
    }
    if (!input.eof() || !output || !PublishTemporary(temporary, request.destination)) {
        std::filesystem::remove(temporary, error);
        return Failure(RepositoryNetworkError::IoFailure, "local artifact copy failed", thread_id);
    }
    return {RepositoryNetworkError::None, {}, total, thread_id};
}

#else  // !_WIN32

RepositoryNetworkResult CopyLocal(
    const RepositoryNetworkRequest& request, std::stop_token stop_token,
    std::uint32_t thread_id) {
    // file:// URI 的解析交给 CFURL：它会处理百分号转义、localhost 主机名和
    // 路径规范化，等价于 Windows 侧的 PathCreateFromUrlW。
    CFURLRef url = CFURLCreateWithBytes(
        nullptr, reinterpret_cast<const UInt8*>(request.uri.data()),
        static_cast<CFIndex>(request.uri.size()), kCFStringEncodingUTF8, nullptr);
    if (url == nullptr) {
        return Failure(RepositoryNetworkError::InvalidUri, "file URI is invalid", thread_id);
    }
    // 只接受 file 协议：CFURL 也会解析 http(s)，不放行会让本地复制分支被滥用。
    CFStringRef scheme = CFURLCopyScheme(url);
    const bool is_file =
        scheme != nullptr && CFStringCompare(scheme, CFSTR("file"), kCFCompareCaseInsensitive) ==
                                 kCFCompareEqualTo;
    if (scheme != nullptr) CFRelease(scheme);
    if (!is_file) {
        CFRelease(url);
        return Failure(RepositoryNetworkError::InvalidUri, "file URI path is invalid", thread_id);
    }
    CFURLRef absolute = CFURLCopyAbsoluteURL(url);
    CFRelease(url);
    if (absolute == nullptr) {
        return Failure(RepositoryNetworkError::InvalidUri, "file URI path is invalid", thread_id);
    }
    CFStringRef cf_path = CFURLCopyFileSystemPath(absolute, kCFURLPOSIXPathStyle);
    CFRelease(absolute);
    if (cf_path == nullptr) {
        return Failure(RepositoryNetworkError::InvalidUri, "file URI path is invalid", thread_id);
    }
    const CFIndex path_length = CFStringGetLength(cf_path);
    std::vector<char> path_buffer(static_cast<std::size_t>(path_length) * 4 + 1);
    const bool converted = CFStringGetCString(
        cf_path, path_buffer.data(), static_cast<CFIndex>(path_buffer.size()),
        kCFStringEncodingUTF8) == true;
    CFRelease(cf_path);
    if (!converted) {
        return Failure(RepositoryNetworkError::InvalidUri, "file URI path is invalid", thread_id);
    }

    std::ifstream input(std::filesystem::path(path_buffer.data()), std::ios::binary);
    if (!input) return Failure(RepositoryNetworkError::IoFailure, "local artifact open failed", thread_id);
    std::error_code error;
    std::filesystem::create_directories(request.destination.parent_path(), error);
    // 用 path 拼接而不是 wstring：libc++ 的 ofstream 不接受宽字符路径。
    std::filesystem::path temporary = request.destination;
    temporary += std::filesystem::path::string_type(".download");
    std::ofstream output(temporary, std::ios::binary | std::ios::trunc);
    std::array<char, 64U * 1024U> buffer{};
    std::uint64_t total{};
    while (input && !stop_token.stop_requested()) {
        input.read(buffer.data(), static_cast<std::streamsize>(buffer.size()));
        const auto count = input.gcount();
        if (count <= 0) break;
        total += static_cast<std::uint64_t>(count);
        if (total > request.maximum_bytes) {
            output.close();
            std::filesystem::remove(temporary, error);
            return Failure(RepositoryNetworkError::SizeLimitExceeded, "local artifact exceeds limit", thread_id);
        }
        output.write(buffer.data(), count);
        if (!output) break;
    }
    output.close();
    if (stop_token.stop_requested()) {
        std::filesystem::remove(temporary, error);
        return Failure(RepositoryNetworkError::Stopped, "transfer stopped", thread_id);
    }
    if (!input.eof() || !output || !PublishTemporary(temporary, request.destination)) {
        std::filesystem::remove(temporary, error);
        return Failure(RepositoryNetworkError::IoFailure, "local artifact copy failed", thread_id);
    }
    return {RepositoryNetworkError::None, {}, total, thread_id};
}

#endif  // _WIN32

#if defined(_WIN32)

RepositoryNetworkResult DownloadHttps(
    const RepositoryNetworkRequest& request, std::stop_token stop_token,
    std::uint32_t thread_id) {
    std::wstring uri;
    const int required = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
        request.uri.data(), static_cast<int>(request.uri.size()), nullptr, 0);
    if (required <= 0) return Failure(RepositoryNetworkError::InvalidUri, "HTTPS URI is invalid", thread_id);
    uri.resize(required);
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, request.uri.data(),
        static_cast<int>(request.uri.size()), uri.data(), required);
    URL_COMPONENTS components{};
    components.dwStructSize = sizeof(components);
    components.dwSchemeLength = DWORD(-1);
    components.dwHostNameLength = DWORD(-1);
    components.dwUrlPathLength = DWORD(-1);
    components.dwExtraInfoLength = DWORD(-1);
    if (!WinHttpCrackUrl(uri.c_str(), 0, 0, &components) ||
        components.nScheme != INTERNET_SCHEME_HTTPS) {
        return Failure(RepositoryNetworkError::InsecureTransport, "only HTTPS repositories are accepted", thread_id);
    }
    const std::wstring host(components.lpszHostName, components.dwHostNameLength);
    std::wstring path(components.lpszUrlPath, components.dwUrlPathLength);
    path.append(components.lpszExtraInfo, components.dwExtraInfoLength);
    WinHttpHandle session(WinHttpOpen(kRepositoryUserAgent, WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
        WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0));
    if (session.get() == nullptr) return Failure(RepositoryNetworkError::ConnectionFailure, "WinHTTP session failed", thread_id);
    WinHttpSetTimeouts(session.get(), 10000, 10000, 30000, 30000);
    WinHttpHandle connection(WinHttpConnect(session.get(), host.c_str(), components.nPort, 0));
    WinHttpHandle response(connection.get() == nullptr ? nullptr : WinHttpOpenRequest(
        connection.get(), L"GET", path.c_str(), nullptr, WINHTTP_NO_REFERER,
        WINHTTP_DEFAULT_ACCEPT_TYPES, WINHTTP_FLAG_SECURE));
    if (response.get() == nullptr || !WinHttpSendRequest(response.get(),
            WINHTTP_NO_ADDITIONAL_HEADERS, 0, WINHTTP_NO_REQUEST_DATA, 0, 0, 0) ||
        !WinHttpReceiveResponse(response.get(), nullptr)) {
        return Failure(RepositoryNetworkError::ConnectionFailure, "HTTPS request failed", thread_id);
    }
    DWORD status{};
    DWORD status_size = sizeof(status);
    if (!WinHttpQueryHeaders(response.get(), WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
            WINHTTP_HEADER_NAME_BY_INDEX, &status, &status_size, WINHTTP_NO_HEADER_INDEX) ||
        status < 200 || status >= 300) {
        return Failure(RepositoryNetworkError::HttpFailure, "repository returned a non-success status", thread_id);
    }
    std::error_code error;
    std::filesystem::create_directories(request.destination.parent_path(), error);
    const auto temporary = request.destination.wstring() + L".download";
    std::ofstream output(temporary, std::ios::binary | std::ios::trunc);
    std::uint64_t total{};
    while (!stop_token.stop_requested()) {
        DWORD available{};
        if (!WinHttpQueryDataAvailable(response.get(), &available)) break;
        if (available == 0) {
            output.close();
            if (!PublishTemporary(temporary, request.destination)) {
                return Failure(RepositoryNetworkError::IoFailure, "download publish failed", thread_id);
            }
            return {RepositoryNetworkError::None, {}, total, thread_id};
        }
        if (total > request.maximum_bytes ||
            static_cast<std::uint64_t>(available) > request.maximum_bytes - total) {
            output.close(); std::filesystem::remove(temporary, error);
            return Failure(RepositoryNetworkError::SizeLimitExceeded, "download exceeds limit", thread_id);
        }
        std::vector<std::uint8_t> buffer(available);
        DWORD received{};
        if (!WinHttpReadData(response.get(), buffer.data(), available, &received) || received == 0) break;
        total += received;
        if (total > request.maximum_bytes) {
            output.close(); std::filesystem::remove(temporary, error);
            return Failure(RepositoryNetworkError::SizeLimitExceeded, "download exceeds limit", thread_id);
        }
        output.write(reinterpret_cast<const char*>(buffer.data()), received);
        if (!output) break;
    }
    output.close();
    std::filesystem::remove(temporary, error);
    return Failure(stop_token.stop_requested() ? RepositoryNetworkError::Stopped
        : RepositoryNetworkError::ConnectionFailure,
        stop_token.stop_requested() ? "transfer stopped" : "HTTPS response read failed", thread_id);
}

#else  // !_WIN32

namespace {

// libcurl 的写回调。数据边到边落盘，不在内存里攒整个响应——仓库制品可以有
// 上 GB，全量缓冲既浪费内存又让大小上限检查失去及时性。
struct DownloadSink {
    std::ofstream output;
    std::uint64_t total{};
    std::uint64_t maximum_bytes{};
    std::stop_token stop_token;
    bool size_exceeded{};
    bool stopped{};
    bool write_failed{};
};

std::size_t CurlWrite(char* data, std::size_t size, std::size_t count, void* user) {
    auto* sink = static_cast<DownloadSink*>(user);
    const std::size_t bytes = size * count;
    if (sink->stop_token.stop_requested()) {
        sink->stopped = true;
        return 0;  // 返回 0 让 curl 立刻终止传输
    }
    if (sink->total + bytes > sink->maximum_bytes) {
        sink->size_exceeded = true;
        return 0;
    }
    sink->output.write(data, static_cast<std::streamsize>(bytes));
    if (!sink->output) {
        sink->write_failed = true;
        return 0;
    }
    sink->total += bytes;
    return bytes;
}

// libcurl 的进度回调：在每个传输块之间被调用，用它响应取消请求。
int CurlProgress(void* user, curl_off_t, curl_off_t, curl_off_t, curl_off_t) {
    auto* sink = static_cast<DownloadSink*>(user);
    return sink->stop_token.stop_requested() ? 1 : 0;
}

}  // namespace

RepositoryNetworkResult DownloadHttps(
    const RepositoryNetworkRequest& request, std::stop_token stop_token,
    std::uint32_t thread_id) {
    // 先自己校验协议，而不是只依赖 CURLOPT_PROTOCOLS_STR：错误信息更准确，
    // 也能明确区分"协议不安全"与"连接失败"两种情况。
    if (request.uri.rfind("https://", 0) != 0) {
        return Failure(RepositoryNetworkError::InsecureTransport,
            "only HTTPS repositories are accepted", thread_id);
    }
    // 每个传输独立初始化/清理 libcurl。curl_global_init 是进程级且线程安全的
    // 一次性初始化，这里用 std::once_flag 保证只执行一次。
    static std::once_flag global_once;
    std::call_once(global_once, [] { curl_global_init(CURL_GLOBAL_DEFAULT); });

    CURL* handle = curl_easy_init();
    if (handle == nullptr) {
        return Failure(RepositoryNetworkError::ConnectionFailure, "curl session failed", thread_id);
    }
    std::error_code error;
    std::filesystem::create_directories(request.destination.parent_path(), error);
    std::filesystem::path temporary = request.destination;
    temporary += std::filesystem::path::string_type(".download");

    DownloadSink sink;
    sink.output.open(temporary, std::ios::binary | std::ios::trunc);
    sink.maximum_bytes = request.maximum_bytes;
    sink.stop_token = stop_token;
    if (!sink.output) {
        curl_easy_cleanup(handle);
        return Failure(RepositoryNetworkError::IoFailure, "download open failed", thread_id);
    }

    std::array<char, CURL_ERROR_SIZE> error_buffer{};
    curl_easy_setopt(handle, CURLOPT_URL, request.uri.c_str());
    curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, &CurlWrite);
    curl_easy_setopt(handle, CURLOPT_WRITEDATA, &sink);
    curl_easy_setopt(handle, CURLOPT_XFERINFOFUNCTION, &CurlProgress);
    curl_easy_setopt(handle, CURLOPT_XFERINFODATA, &sink);
    curl_easy_setopt(handle, CURLOPT_NOPROGRESS, 0L);
    curl_easy_setopt(handle, CURLOPT_FOLLOWLOCATION, 1L);
    // 只允许 HTTPS：跟随重定向后仍然要求 TLS，防止被 302 到明文 HTTP。
    curl_easy_setopt(handle, CURLOPT_PROTOCOLS_STR, "https");
    curl_easy_setopt(handle, CURLOPT_REDIR_PROTOCOLS_STR, "https");
    curl_easy_setopt(handle, CURLOPT_USERAGENT,
        std::string("Anomaly/" ANOMALY_SDK_VERSION_STRING " repository").c_str());
    curl_easy_setopt(handle, CURLOPT_CONNECTTIMEOUT, 10L);
    curl_easy_setopt(handle, CURLOPT_TIMEOUT, 300L);
    curl_easy_setopt(handle, CURLOPT_ERRORBUFFER, error_buffer.data());
    // 证书校验必须是默认开启的：这里是"不配置"而不是"关闭"，行文上刻意不留
    // 关闭校验的开关，避免后续被误改。
    curl_easy_setopt(handle, CURLOPT_SSL_VERIFYPEER, 1L);
    curl_easy_setopt(handle, CURLOPT_SSL_VERIFYHOST, 2L);

    const CURLcode status = curl_easy_perform(handle);
    long response_code = 0;
    static_cast<void>(curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, &response_code));
    curl_easy_cleanup(handle);
    sink.output.close();

    const auto discard = [&] { std::filesystem::remove(temporary, error); };

    if (sink.size_exceeded) {
        discard();
        return Failure(RepositoryNetworkError::SizeLimitExceeded, "download exceeds limit", thread_id);
    }
    if (sink.stopped || stop_token.stop_requested()) {
        discard();
        return Failure(RepositoryNetworkError::Stopped, "transfer stopped", thread_id);
    }
    if (sink.write_failed) {
        discard();
        return Failure(RepositoryNetworkError::IoFailure, "download write failed", thread_id);
    }
    if (status != CURLE_OK) {
        discard();
        // 把 libcurl 的具体原因带出去：配置里的仓库地址出错时，调用方需要
        // 区分 DNS 失败、证书失败和超时，而不是笼统的"连接失败"。
        std::string message = error_buffer[0] != '\0' ? std::string(error_buffer.data())
                                                       : std::string(curl_easy_strerror(status));
        return Failure(RepositoryNetworkError::ConnectionFailure,
            "HTTPS request failed: " + message, thread_id);
    }
    if (response_code < 200 || response_code >= 300) {
        discard();
        return Failure(RepositoryNetworkError::HttpFailure,
            "repository returned a non-success status (" + std::to_string(response_code) + ")",
            thread_id);
    }
    if (!PublishTemporary(temporary, request.destination)) {
        discard();
        return Failure(RepositoryNetworkError::IoFailure, "download publish failed", thread_id);
    }
    return {RepositoryNetworkError::None, {}, sink.total, thread_id};
}

#endif  // _WIN32

}  // namespace

class RepositoryNetworkService::Impl final {
public:
    Impl() : worker_([this](std::stop_token token) { Run(token); }) {}
    ~Impl() { Stop(); }

    std::future<RepositoryNetworkResult> Submit(RepositoryNetworkRequest request) {
        auto task = std::make_shared<Task>();
        task->request = std::move(request);
        auto future = task->promise.get_future();
        {
            std::scoped_lock lock(mutex_);
            if (stopping_) {
                task->promise.set_value(Failure(
                    RepositoryNetworkError::Stopped, "network service is stopped", 0));
                return future;
            }
            queue_.push_back(std::move(task));
        }
        ready_.notify_one();
        return future;
    }

    void Stop() noexcept {
        {
            std::scoped_lock lock(mutex_);
            if (stopping_) return;
            stopping_ = true;
        }
        worker_.request_stop();
        ready_.notify_all();
        if (worker_.joinable()) worker_.join();
    }

    RepositoryNetworkSnapshot Snapshot() const noexcept {
        std::scoped_lock lock(mutex_);
        return {!stopping_, worker_thread_id_, completed_, failed_, queue_.size()};
    }

private:
    struct Task {
        RepositoryNetworkRequest request;
        std::promise<RepositoryNetworkResult> promise;
    };

    void Run(std::stop_token token) noexcept {
        {
            std::scoped_lock lock(mutex_);
            worker_thread_id_ = GetCurrentThreadId();
        }
        while (!token.stop_requested()) {
            std::shared_ptr<Task> task;
            {
                std::unique_lock lock(mutex_);
                ready_.wait(lock, token, [&] { return !queue_.empty() || stopping_; });
                if (queue_.empty()) break;
                task = std::move(queue_.front());
                queue_.pop_front();
            }
            RepositoryNetworkResult result;
            if (task->request.uri.starts_with("file://")) {
                result = CopyLocal(task->request, token, GetCurrentThreadId());
            } else if (task->request.uri.starts_with("https://")) {
                result = DownloadHttps(task->request, token, GetCurrentThreadId());
            } else {
                result = Failure(RepositoryNetworkError::InsecureTransport,
                    "repository URI must use HTTPS", GetCurrentThreadId());
            }
            task->promise.set_value(result);
            std::scoped_lock lock(mutex_);
            result.Ok() ? ++completed_ : ++failed_;
        }
        std::deque<std::shared_ptr<Task>> cancelled;
        {
            std::scoped_lock lock(mutex_);
            cancelled.swap(queue_);
        }
        for (auto& task : cancelled) task->promise.set_value(Failure(
            RepositoryNetworkError::Stopped, "network service stopped", GetCurrentThreadId()));
    }

    mutable std::mutex mutex_;
    std::condition_variable_any ready_;
    std::deque<std::shared_ptr<Task>> queue_;
    std::jthread worker_;
    bool stopping_{};
    std::uint32_t worker_thread_id_{};
    std::uint64_t completed_{};
    std::uint64_t failed_{};
};

RepositoryNetworkService::RepositoryNetworkService() : impl_(std::make_unique<Impl>()) {}
RepositoryNetworkService::~RepositoryNetworkService() { Stop(); }
std::future<RepositoryNetworkResult> RepositoryNetworkService::FetchToFile(
    RepositoryNetworkRequest request) { return impl_->Submit(std::move(request)); }
void RepositoryNetworkService::Stop() noexcept { impl_->Stop(); }
RepositoryNetworkSnapshot RepositoryNetworkService::Snapshot() const noexcept {
    return impl_->Snapshot();
}

}  // namespace anomaly
