#pragma once

#include <cstdint>
#include <filesystem>
#include <memory>
#include <optional>
#include <span>
#include <string>
#include <vector>

namespace anomaly::platform::macos {

// 对齐调用方对 CreateFileW 的用法：句柄只用于顺序读、覆盖/追加写和取大小，
// 不需要重叠 I/O 与共享语义。macOS 路径是 UTF-8，std::filesystem::path 直接
// 传给 open()，不需要 Windows 侧的 WideCharToMultiByte 往返。
class File final {
public:
    enum class Mode {
        ReadOnly,          // OPEN_EXISTING + GENERIC_READ
        WriteAppend,       // FILE_APPEND_DATA，保留已有内容
        WriteTruncate,    // CREATE_ALWAYS + GENERIC_WRITE，覆盖
        CreateNew,         // CREATE_NEW，文件已存在则失败
    };

    File() = default;
    // 失败时抛 std::system_error，错误消息带路径与 errno 上下文，替代 Windows 侧
    // "CreateFileW 返回 INVALID_HANDLE_VALUE + GetLastError" 的散落判断。
    explicit File(const std::filesystem::path& path, Mode mode);
    ~File();

    File(const File&) = delete;
    File& operator=(const File&) = delete;
    File(File&& other) noexcept;
    File& operator=(File&& other) noexcept;

    [[nodiscard]] bool IsValid() const noexcept { return descriptor_ >= 0; }
    [[nodiscard]] const std::filesystem::path& Path() const noexcept { return path_; }

    // 等价 ReadFile/WriteFile：返回实际读写字节数，失败抛异常。
    // 读到文件尾时返回 0，调用方用它区分 EOF 与错误。
    [[nodiscard]] std::size_t Read(std::span<std::uint8_t> destination);
    [[nodiscard]] std::size_t Write(std::span<const std::uint8_t> source);

    // 等价 GetFileSize。文件大小可能超过 32 位，固定返回 uint64_t，
    // 不复制 Windows GetFileSize 的双 32 位拼装接口。
    [[nodiscard]] std::uint64_t Size() const;

    // 一次性把整个文件读进内存，供 ui_resource_decoder 这类"整文件加载"的调用点使用。
    // 空文件返回空 vector 而不是错误。
    [[nodiscard]] static std::vector<std::uint8_t> ReadAllBytes(const std::filesystem::path& path);

private:
    int descriptor_ = -1;  // -1 表示无效，对齐空 HANDLE
    std::filesystem::path path_;
};

}  // namespace anomaly::platform::macos