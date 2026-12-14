// macOS 的可靠存储实现，对应 Windows 版 src/services/reliable_storage.cpp。
//
// 为什么需要一份平台实现而不是给原文件加 #if：Windows 版是围绕 NT 原生文件语义写的
// ——NtCreateFile 的 FileRenameInformationEx（原子替换 + 禁止覆盖语义）、
// FILE_FLAG_OPEN_REPARSE_POINT（不跟随重解析点）、FILE_ATTRIBUTE_TAG_INFO 取
// ReparseTag。这些在 macOS 上都没有对应物，硬塞进原文件只会让那份代码变成两套
// 互不相干的实现挤在一个函数体里。
//
// 语义上必须守住的四条（与 Windows 版逐条对应）：
//   1) 相对路径；拒绝绝对路径、父目录穿越、盘符/设备前缀；
//   2) 每一段都不能是符号链接（对应 Windows 的重解析点）——用 O_NOFOLLOW 逐段打开，
//      而不是先 stat 再 open（那之间有 TOCTOU 窗口）；
//   3) 读取有明确的大小上限，超限报 SizeLimitExceeded 而不是截断；
//   4) 写入走"临时文件 + rename"：rename(2) 在同目录内是原子的，读侧要么看到旧内容
//      要么看到完整新内容，不会看到半截文件。

#include "anomaly/reliable_storage.hpp"

#include <atomic>
#include <cerrno>
#include <cstring>
#include <string>
#include <utility>
#include <vector>

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace anomaly {
namespace {

StorageResult Failure(StorageError error, int native_error = 0) noexcept {
    StorageResult result;
    result.error = error;
    // 保留底层 errno，便于诊断；调用方按 error 分类，不依赖这个数值跨平台一致。
    result.win32_error = native_error < 0 ? 0 : static_cast<std::uint32_t>(native_error);
    return result;
}

class FileDescriptor final {
public:
    explicit FileDescriptor(int value = -1) noexcept : value_(value) {}
    ~FileDescriptor() { Reset(); }
    FileDescriptor(const FileDescriptor&) = delete;
    FileDescriptor& operator=(const FileDescriptor&) = delete;
    int Get() const noexcept { return value_; }
    int Release() noexcept { return std::exchange(value_, -1); }
    void Reset(int value = -1) noexcept {
        if (value_ >= 0) ::close(value_);
        value_ = value;
    }
private:
    int value_;
};

struct TemporaryFile {
    int directory;
    std::string name{};
    FileDescriptor descriptor{};
    bool exists{};
    ~TemporaryFile() { if (exists) ::unlinkat(directory, name.c_str(), 0); }
};

std::atomic<std::uint64_t> g_temporary_sequence{};

// 把 UTF-32 的宽路径转成 POSIX 字节路径，拒绝 NUL 和非法 Unicode 码点。
std::string Narrow(wchar_t character) {
    const auto code_point = static_cast<std::uint32_t>(character);
    if (code_point == 0 || code_point > 0x10FFFF ||
        (code_point >= 0xD800 && code_point <= 0xDFFF)) return {};
    std::string out;
    if (code_point < 0x80) {
        out.push_back(static_cast<char>(code_point));
    } else if (code_point < 0x800) {
        out.push_back(static_cast<char>(0xC0 | (code_point >> 6)));
        out.push_back(static_cast<char>(0x80 | (code_point & 0x3F)));
    } else if (code_point < 0x10000) {
        out.push_back(static_cast<char>(0xE0 | (code_point >> 12)));
        out.push_back(static_cast<char>(0x80 | ((code_point >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (code_point & 0x3F)));
    } else {
        out.push_back(static_cast<char>(0xF0 | (code_point >> 18)));
        out.push_back(static_cast<char>(0x80 | ((code_point >> 12) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | ((code_point >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (code_point & 0x3F)));
    }
    return out;
}

std::string Narrow(std::wstring_view wide, bool relative = false) {
    std::string out;
    out.reserve(wide.size());
    for (const wchar_t character : wide) {
        const auto encoded = Narrow(relative && character == L'\\' ? L'/' : character);
        if (encoded.empty()) return {};
        out += encoded;
    }
    return out;
}

// 路径校验：只接受普通相对路径。设备路径、绝对路径和空段都拒绝。
bool IsSafeRelative(std::wstring_view path) {
    if (path.empty() || path.back() == L'/' || path.back() == L'\\') return false;
    if (path.front() == L'/' || path.front() == L'\\') return false;
    // Windows 侧的盘符/设备前缀（"C:"、"\\\\?\\"）在 macOS 上不会出现，
    // 但配置文件是跨平台共享的，出现时必须拒绝而不是当成合法文件名。
    if (path.find(L':') != std::wstring_view::npos) return false;
    for (const wchar_t character : path) {
        const auto code_point = static_cast<std::uint32_t>(character);
        if (code_point == 0 || code_point > 0x10FFFF ||
            (code_point >= 0xD800 && code_point <= 0xDFFF)) return false;
    }
    std::size_t offset = 0;
    while (offset < path.size()) {
        const auto end = path.find_first_of(L"/\\", offset);
        const auto part = path.substr(offset, end == std::wstring_view::npos
                                                  ? path.size() - offset
                                                  : end - offset);
        if (part.empty() || part == L"." || part == L"..") return false;
        if (end == std::wstring_view::npos) break;
        offset = end + 1;
    }
    return true;
}

// 逐段打开并拒绝符号链接：对应 Windows 的 FILE_FLAG_OPEN_REPARSE_POINT 检查。
// 返回目标文件的 fd（调用方负责 close），失败时把 errno 带回去。
int OpenNoFollow(int root, const std::string& relative, int flags, int& native_error) {
    FileDescriptor descriptor(::fcntl(root, F_DUPFD_CLOEXEC, 0));
    if (descriptor.Get() < 0) { native_error = errno; return -1; }
    std::size_t offset = 0;
    while (offset <= relative.size()) {
        const auto slash = relative.find('/', offset);
        const auto part = relative.substr(
            offset, slash == std::string::npos ? std::string::npos : slash - offset);
        if (!part.empty()) {
            // O_NOFOLLOW 保证最后一段不是符号链接；中间段用 O_DIRECTORY 固定为目录，
            // 防止"先验证是目录、再被换成链接"的竞态。
            const int part_flags = slash == std::string::npos ? flags : O_RDONLY | O_DIRECTORY;
            const int next = ::openat(descriptor.Get(), part.c_str(), part_flags | O_NOFOLLOW | O_CLOEXEC);
            if (next < 0) {
                native_error = errno;
                struct stat status{};
                if (native_error == ENOTDIR &&
                    ::fstatat(descriptor.Get(), part.c_str(), &status, AT_SYMLINK_NOFOLLOW) == 0 &&
                    S_ISLNK(status.st_mode)) native_error = ELOOP;
                return -1;
            }
            descriptor.Reset(next);
        }
        if (slash == std::string::npos) break;
        offset = slash + 1;
    }
    return descriptor.Release();
}

}  // namespace

class ReliableStorage::Impl final {
public:
    explicit Impl(const std::string& root) noexcept {
        if (root.empty()) { initialization = Failure(StorageError::InvalidRoot); return; }
        directory.Reset(::open(root.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
        if (directory.Get() < 0) {
            const int native_error = errno;
            struct stat status{};
            const bool symlink = ::lstat(root.c_str(), &status) == 0 && S_ISLNK(status.st_mode);
            initialization = Failure(symlink ? StorageError::ReparsePoint : StorageError::InvalidRoot, native_error);
        }
    }

    FileDescriptor directory;
    StorageResult initialization;
};

ReliableStorage::ReliableStorage(std::wstring_view root_directory) noexcept {
    try { impl_ = std::make_unique<Impl>(Narrow(root_directory)); }
    catch (...) { impl_.reset(); }
}

ReliableStorage::~ReliableStorage() = default;

StorageResult ReliableStorage::InitializationResult() const noexcept {
    return impl_ != nullptr ? impl_->initialization : Failure(StorageError::InternalFailure);
}

StorageReadResult ReliableStorage::Read(
    std::wstring_view relative_path, std::size_t max_bytes) noexcept {
    StorageReadResult result;
    try {
        if (impl_ == nullptr) {
            result.result = Failure(StorageError::InternalFailure);
            return result;
        }
        if (!impl_->initialization) { result.result = impl_->initialization; return result; }
        if (!IsSafeRelative(relative_path)) {
            result.result = Failure(StorageError::InvalidPath);
            return result;
        }
        int native_error = 0;
        FileDescriptor descriptor(OpenNoFollow(
            impl_->directory.Get(), Narrow(relative_path, true), O_RDONLY | O_NONBLOCK, native_error));
        if (descriptor.Get() < 0) {
            // ELOOP 表示链路上有符号链接，对应 Windows 的 ReparsePoint 错误。
            result.result = native_error == ELOOP ? Failure(StorageError::ReparsePoint, native_error)
                                                  : Failure(StorageError::IoFailure, native_error);
            return result;
        }
        struct stat status {};
        if (::fstat(descriptor.Get(), &status) != 0 || !S_ISREG(status.st_mode)) {
            result.result = Failure(StorageError::IoFailure);
            return result;
        }
        if (static_cast<std::uint64_t>(status.st_size) > max_bytes) {
            result.result = Failure(StorageError::SizeLimitExceeded);
            return result;
        }
        std::vector<std::byte> bytes(static_cast<std::size_t>(status.st_size));
        std::size_t filled = 0;
        while (filled < bytes.size()) {
            const auto count = ::read(
                descriptor.Get(), bytes.data() + filled, bytes.size() - filled);
            if (count < 0) {
                if (errno == EINTR) continue;
                result.result = Failure(StorageError::IoFailure, errno);
                return result;
            }
            if (count == 0) break;
            filled += static_cast<std::size_t>(count);
        }
        // 文件在读取期间被截短：按失败处理，不返回半份数据。
        if (filled != bytes.size()) {
            result.result = Failure(StorageError::IoFailure);
            return result;
        }
        result.bytes = std::move(bytes);
        result.result.bytes_processed = result.bytes.size();
        return result;
    } catch (...) {
        result.result = Failure(StorageError::OutOfMemory);
        return result;
    }
}

StorageResult ReliableStorage::WriteAtomic(
    std::wstring_view relative_path, std::span<const std::byte> bytes,
    StorageWriteMode mode) noexcept {
    try {
        if (impl_ == nullptr) return Failure(StorageError::InternalFailure);
        if (!impl_->initialization) return impl_->initialization;
        if (!IsSafeRelative(relative_path)) return Failure(StorageError::InvalidPath);
        const std::string relative = Narrow(relative_path, true);

        // 先确认父目录存在且不是符号链接：写入不允许创建中间目录，这与 Windows 版
        // 一致（它同样只写已存在的目录树，避免插件包在运行时改变目录结构）。
        int native_error = 0;
        // 没有父目录（"file.json" 这种直接位于根下的路径）时，父目录就是根本身。
        // find_last_of 返回 npos 时 substr(0, npos) 会取到整个字符串，那会把文件名
        // 当目录去打开——这是首版实现的 bug，用显式判断避免。
        const auto separator = relative.find_last_of('/');
        const std::string parent = separator == std::string::npos
            ? std::string{}
            : relative.substr(0, separator);
        FileDescriptor directory(OpenNoFollow(impl_->directory.Get(), parent, O_RDONLY | O_DIRECTORY, native_error));
        if (directory.Get() < 0) {
            return Failure(native_error == ELOOP ? StorageError::ReparsePoint : StorageError::IoFailure,
                           native_error);
        }
        const std::string leaf = relative.substr(separator == std::string::npos ? 0 : separator + 1);
        struct stat status{};
        if (::fstatat(directory.Get(), leaf.c_str(), &status, AT_SYMLINK_NOFOLLOW) == 0) {
            if (S_ISLNK(status.st_mode)) return Failure(StorageError::ReparsePoint);
            if (!S_ISREG(status.st_mode)) return Failure(StorageError::IoFailure, EINVAL);
            if (mode == StorageWriteMode::Default && (status.st_mode & 0222) == 0)
                return Failure(StorageError::IoFailure, EACCES);
        } else if (errno != ENOENT) return Failure(StorageError::IoFailure, errno);

        TemporaryFile temporary{directory.Get()};
        for (unsigned attempt = 0; attempt < 128; ++attempt) {
            temporary.name = ".anomaly-tmp-" + std::to_string(::getpid()) + "-" +
                std::to_string(g_temporary_sequence.fetch_add(1, std::memory_order_relaxed));
            temporary.descriptor.Reset(::openat(directory.Get(), temporary.name.c_str(),
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600));
            if (temporary.descriptor.Get() >= 0) { temporary.exists = true; break; }
            if (errno != EEXIST) return Failure(StorageError::IoFailure, errno);
        }
        if (!temporary.exists) return Failure(StorageError::IoFailure, EEXIST);
        std::size_t written = 0;
        while (written < bytes.size()) {
            const auto count = ::write(
                temporary.descriptor.Get(), bytes.data() + written, bytes.size() - written);
            if (count < 0) {
                if (errno == EINTR) continue;
                return Failure(StorageError::IoFailure, errno);
            }
            if (count == 0) return Failure(StorageError::IoFailure, EIO);
            written += static_cast<std::size_t>(count);
        }
        // 落盘再 rename：否则断电后可能 rename 成功但内容仍在内核缓冲里。
        // Windows 版用 FILE_RENAME_INFO 的 ReplaceIfExists + 写穿透语义，对应这里的
        // fsync + rename。
        if (::fsync(temporary.descriptor.Get()) != 0) return Failure(StorageError::IoFailure, errno);
        if (::close(temporary.descriptor.Release()) != 0) return Failure(StorageError::IoFailure, errno);
        if (::renameat(directory.Get(), temporary.name.c_str(), directory.Get(), leaf.c_str()) != 0) {
            return Failure(StorageError::IoFailure, errno);
        }
        temporary.exists = false;
        if (::fsync(directory.Get()) != 0) return Failure(StorageError::IoFailure, errno);
        StorageResult result;
        result.bytes_processed = bytes.size();
        return result;
    } catch (...) {
        return Failure(StorageError::OutOfMemory);
    }
}

StorageResult ReliableStorage::Delete(std::wstring_view relative_path) noexcept {
    try {
        if (impl_ == nullptr) return Failure(StorageError::InternalFailure);
        if (!impl_->initialization) return impl_->initialization;
        if (!IsSafeRelative(relative_path)) return Failure(StorageError::InvalidPath);
        const std::string relative = Narrow(relative_path, true);
        const auto separator = relative.find_last_of('/');
        const std::string parent = separator == std::string::npos ? std::string{} : relative.substr(0, separator);
        const std::string leaf = relative.substr(separator == std::string::npos ? 0 : separator + 1);
        int native_error = 0;
        FileDescriptor directory(OpenNoFollow(impl_->directory.Get(), parent, O_RDONLY | O_DIRECTORY, native_error));
        if (directory.Get() < 0) {
            if (native_error == ENOENT) return {};
            return Failure(native_error == ELOOP ? StorageError::ReparsePoint : StorageError::IoFailure, native_error);
        }
        struct stat status {};
        if (::fstatat(directory.Get(), leaf.c_str(), &status, AT_SYMLINK_NOFOLLOW) != 0) {
            // 目标不存在按成功处理；其他文件系统错误必须保留。
            return errno == ENOENT ? StorageResult{} : Failure(StorageError::IoFailure, errno);
        }
        if (S_ISLNK(status.st_mode)) return Failure(StorageError::ReparsePoint);
        if (::unlinkat(directory.Get(), leaf.c_str(), 0) != 0) return Failure(StorageError::IoFailure, errno);
        return {StorageError::None, 0, 0};
    } catch (...) {
        return Failure(StorageError::OutOfMemory);
    }
}

}  // namespace anomaly
