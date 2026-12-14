#include "file.hpp"

#include <cerrno>
#include <cstdint>
#include <fcntl.h>
#include <stdexcept>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

namespace anomaly::platform::macos {
namespace {

[[noreturn]] void ThrowFileError(const char* operation, const std::filesystem::path& path,
    const int error) {
    throw std::system_error(error, std::generic_category(),
        std::string(operation) + " failed for '" + path.string() + "'");
}

int OpenFlags(const File::Mode mode) {
    switch (mode) {
    case File::Mode::ReadOnly:
        return O_RDONLY | O_CLOEXEC;
    case File::Mode::WriteAppend:
        // GENERIC_WRITE 在 Windows 上隐含"可写即可创建"，这里补 O_CREAT 以对齐，
        // 否则写日志时目标目录已存在但文件首次创建会失败。
        return O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC;
    case File::Mode::WriteTruncate:
        return O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC;
    case File::Mode::CreateNew:
        return O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC;
    }
    return O_RDONLY | O_CLOEXEC;
}

}  // namespace

File::File(const std::filesystem::path& path, const Mode mode) : path_(path) {
    if (path.empty()) {
        throw std::invalid_argument("cannot open a file with an empty path");
    }
    descriptor_ = ::open(path.c_str(), OpenFlags(mode), 0644);
    if (descriptor_ < 0) {
        ThrowFileError("open", path, errno);
    }
}

File::~File() {
    if (descriptor_ >= 0) {
        // close 失败无法向上传递（析构），也不该在析构里抛异常终止进程；
        // 描述符已归还内核，数据落盘由调用方的 Flush 语义保证。
        ::close(descriptor_);
        descriptor_ = -1;
    }
}

File::File(File&& other) noexcept
    : descriptor_(other.descriptor_), path_(std::move(other.path_)) {
    other.descriptor_ = -1;
}

File& File::operator=(File&& other) noexcept {
    if (this == &other) return *this;
    if (descriptor_ >= 0) ::close(descriptor_);
    descriptor_ = other.descriptor_;
    path_ = std::move(other.path_);
    other.descriptor_ = -1;
    return *this;
}

std::size_t File::Read(std::span<std::uint8_t> destination) {
    if (descriptor_ < 0) {
        throw std::logic_error("read on an invalid file handle for '" + path_.string() + "'");
    }
    if (destination.empty()) return 0;
    // 单次 read 可能短读：循环直到填满或遇到 EOF，与 Windows 调用点假设
    // "ReadFile 返回即已读满"的用法保持一致。
    std::size_t total = 0;
    while (total < destination.size()) {
        const ssize_t read_bytes = ::read(
            descriptor_, destination.data() + total, destination.size() - total);
        if (read_bytes < 0) {
            if (errno == EINTR) continue;
            ThrowFileError("read", path_, errno);
        }
        if (read_bytes == 0) break;  // EOF
        total += static_cast<std::size_t>(read_bytes);
    }
    return total;
}

std::size_t File::Write(std::span<const std::uint8_t> source) {
    if (descriptor_ < 0) {
        throw std::logic_error("write on an invalid file handle for '" + path_.string() + "'");
    }
    std::size_t total = 0;
    while (total < source.size()) {
        const ssize_t written = ::write(
            descriptor_, source.data() + total, source.size() - total);
        if (written < 0) {
            if (errno == EINTR) continue;
            ThrowFileError("write", path_, errno);
        }
        total += static_cast<std::size_t>(written);
    }
    return total;
}

std::uint64_t File::Size() const {
    if (descriptor_ < 0) {
        throw std::logic_error("size on an invalid file handle for '" + path_.string() + "'");
    }
    struct stat information {};
    if (::fstat(descriptor_, &information) != 0) {
        ThrowFileError("fstat", path_, errno);
    }
    return static_cast<std::uint64_t>(information.st_size);
}

std::vector<std::uint8_t> File::ReadAllBytes(const std::filesystem::path& path) {
    File file(path, Mode::ReadOnly);
    const std::uint64_t size = file.Size();
    // 目录或伪文件的大小不可靠，用 Size() 仅作预留；真正的长度以 Read 返回为准。
    std::vector<std::uint8_t> bytes;
    bytes.reserve(static_cast<std::size_t>(size));
    constexpr std::size_t kChunkSize = 64 * 1024;
    std::size_t total = 0;
    for (;;) {
        bytes.resize(total + kChunkSize);
        const std::size_t read_bytes = file.Read(
            std::span<std::uint8_t>(bytes.data() + total, kChunkSize));
        total += read_bytes;
        if (read_bytes < kChunkSize) break;
    }
    bytes.resize(total);
    return bytes;
}

}  // namespace anomaly::platform::macos