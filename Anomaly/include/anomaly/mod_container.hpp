#pragma once

#include <array>
#include <cstdint>
#include <filesystem>
#include <memory>
#include <span>
// Windows 用 MSVC 内建函数做字节序与循环移位；macOS 用编译器内建函数实现同一语义。
// 这两个函数只服务于 pak 容器头的混淆运算，结果必须逐位一致。
#if defined(_WIN32)
#include <intrin.h>
#else
#include <bit>
#endif

namespace anomaly {

enum class ModContainerPart { Pak, Utoc, Ucas };

// Reads .anomod sections into owned memory; never writes payload files.
// Each span is valid while this object is alive. Construct only on a worker/import path.
class ModContainerView final {
public:
    explicit ModContainerView(const std::filesystem::path& package);
    std::span<const std::uint8_t> Bytes(ModContainerPart part) const;
private:
    std::shared_ptr<const void> storage_;
    std::array<std::span<const std::uint8_t>, 3> parts_;
};

} // namespace anomaly

namespace anomaly::container_detail {
struct ReadContext final {
    std::array<std::uint64_t, 4> words{};
    std::array<std::uint64_t, 4> masks{};
    std::uint64_t seed{};
    std::uint32_t tail{};
    explicit ReadContext(const std::uint8_t* input) noexcept;
    ~ReadContext();
    ReadContext(const ReadContext&) = delete;
    ReadContext& operator=(const ReadContext&) = delete;
};
#if defined(_WIN32)
__forceinline std::uint64_t AdjustWord(std::uint64_t value, std::uint64_t bias, int shift) noexcept {
    const volatile auto input = value;
    return _byteswap_uint64(_rotl64(input, shift) - bias);
}
#else
inline std::uint64_t AdjustWord(std::uint64_t value, std::uint64_t bias, int shift) noexcept {
    const volatile auto input = value;
    return __builtin_bswap64(std::rotl(input, shift) - bias);
}
#endif
void ApplyCatalogContext(ReadContext& state) noexcept;
void ApplyGroupContext(ReadContext& state) noexcept;
void ResolveContext(ReadContext& state) noexcept;
} // namespace anomaly::container_detail
