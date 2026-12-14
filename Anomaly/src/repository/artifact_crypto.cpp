#include "anomaly/artifact_crypto.hpp"

// 本文件需要两件事：SHA-256 摘要，以及 ECDSA P-256 公钥导入与验签。
//   Windows: bcrypt（BCrypt* 系列）。
//   macOS:   CommonCrypto 算摘要；Security.framework 做椭圆曲线验签。
// 两者都是系统自带框架，不引入第三方依赖，且验签结论必须一致——签名校验是
// 更新包完整性校验的最后一道门，两侧输出不同会让 Windows 上签发的更新在 macOS
// 上被误判为无效（或更糟，被误判为有效）。
#if defined(_WIN32)
#include <Windows.h>
#include <bcrypt.h>
#else
#include <CommonCrypto/CommonDigest.h>
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#endif

#include <array>
#include <cstring>
#include <fstream>
#include <limits>

namespace anomaly {
namespace {

#if defined(_WIN32)

class Algorithm final {
public:
    explicit Algorithm(const wchar_t* name) noexcept {
        if (!BCRYPT_SUCCESS(BCryptOpenAlgorithmProvider(&value_, name, nullptr, 0))) {
            value_ = nullptr;
        }
    }
    ~Algorithm() {
        if (value_ != nullptr) BCryptCloseAlgorithmProvider(value_, 0);
    }
    Algorithm(const Algorithm&) = delete;
    Algorithm& operator=(const Algorithm&) = delete;
    [[nodiscard]] BCRYPT_ALG_HANDLE get() const noexcept { return value_; }
private:
    BCRYPT_ALG_HANDLE value_{};
};

std::array<std::uint8_t, 32> Sha256Bytes(
    std::span<const std::byte> bytes, bool& success) noexcept {
    success = false;
    std::array<std::uint8_t, 32> digest{};
    Algorithm algorithm(BCRYPT_SHA256_ALGORITHM);
    if (algorithm.get() == nullptr) return digest;
    DWORD object_size{};
    DWORD copied{};
    if (!BCRYPT_SUCCESS(BCryptGetProperty(
            algorithm.get(), BCRYPT_OBJECT_LENGTH,
            reinterpret_cast<PUCHAR>(&object_size), sizeof(object_size), &copied, 0))) {
        return digest;
    }
    std::vector<std::uint8_t> object(object_size);
    BCRYPT_HASH_HANDLE hash{};
    if (!BCRYPT_SUCCESS(BCryptCreateHash(
            algorithm.get(), &hash, object.data(), object_size, nullptr, 0, 0))) {
        return digest;
    }
    const auto close_hash = [&] { BCryptDestroyHash(hash); };
    if (bytes.size() > (std::numeric_limits<ULONG>::max)() ||
        !BCRYPT_SUCCESS(BCryptHashData(
            hash, reinterpret_cast<PUCHAR>(const_cast<std::byte*>(bytes.data())),
            static_cast<ULONG>(bytes.size()), 0)) ||
        !BCRYPT_SUCCESS(BCryptFinishHash(
            hash, digest.data(), static_cast<ULONG>(digest.size()), 0))) {
        close_hash();
        return digest;
    }
    close_hash();
    success = true;
    return digest;
}

#else  // !_WIN32

std::array<std::uint8_t, 32> Sha256Bytes(
    std::span<const std::byte> bytes, bool& success) noexcept {
    success = false;
    std::array<std::uint8_t, 32> digest{};
    if (bytes.empty()) {
        // 空输入有明确定义的摘要，不能因为 data() 可能为空而跳过计算。
        CC_SHA256("", 0, digest.data());
        success = true;
        return digest;
    }
    CC_SHA256(bytes.data(), static_cast<CC_LONG>(bytes.size()), digest.data());
    success = true;
    return digest;
}

#endif  // _WIN32

std::string EncodeHex(std::span<const std::uint8_t> bytes) {
    constexpr char alphabet[] = "0123456789abcdef";
    std::string result(bytes.size() * 2, '\0');
    for (std::size_t index = 0; index < bytes.size(); ++index) {
        result[index * 2] = alphabet[bytes[index] >> 4];
        result[index * 2 + 1] = alphabet[bytes[index] & 0x0f];
    }
    return result;
}

int HexValue(char value) noexcept {
    if (value >= '0' && value <= '9') return value - '0';
    if (value >= 'a' && value <= 'f') return 10 + value - 'a';
    if (value >= 'A' && value <= 'F') return 10 + value - 'A';
    return -1;
}

#if defined(_WIN32)

bool ImportEcdsaP256PublicKey(
    BCRYPT_ALG_HANDLE algorithm, std::string_view public_key_hex,
    BCRYPT_KEY_HANDLE& imported) noexcept {
    std::vector<std::uint8_t> key;
    if (algorithm == nullptr || !DecodeHex(public_key_hex, key) || key.size() != 64) {
        return false;
    }
    BCRYPT_ECCKEY_BLOB header{};
    header.dwMagic = BCRYPT_ECDSA_PUBLIC_P256_MAGIC;
    header.cbKey = 32;
    std::vector<std::uint8_t> blob(sizeof(header) + key.size());
    std::memcpy(blob.data(), &header, sizeof(header));
    std::memcpy(blob.data() + sizeof(header), key.data(), key.size());
    return BCRYPT_SUCCESS(BCryptImportKeyPair(
        algorithm, nullptr, BCRYPT_ECCPUBLIC_BLOB, &imported,
        blob.data(), static_cast<ULONG>(blob.size()), 0));
}

#else  // !_WIN32

// macOS 的 SecKeyCreateWithData 对 EC 公钥接受 X9.62 未压缩点：0x04 || X(32) || Y(32)。
// 实测传 X.509 SubjectPublicKeyInfo 反而返回 OSStatus -50（paramErr），所以这里用
// 最直接的 65 字节点格式。调用方给的是 64 字节裸坐标，补一个前缀即可。
SecKeyRef ImportEcdsaP256PublicKey(std::string_view public_key_hex) noexcept {
    std::vector<std::uint8_t> key;
    if (!DecodeHex(public_key_hex, key) || key.size() != 64) return nullptr;
    std::vector<std::uint8_t> point;
    point.reserve(65);
    point.push_back(0x04);
    point.insert(point.end(), key.begin(), key.end());

    CFDataRef data = CFDataCreate(nullptr, point.data(), static_cast<CFIndex>(point.size()));
    if (data == nullptr) return nullptr;
    const void* attribute_keys[] = {kSecAttrKeyType, kSecAttrKeyClass};
    const void* attribute_values[] = {kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClassPublic};
    CFDictionaryRef attributes = CFDictionaryCreate(
        nullptr, attribute_keys, attribute_values, 2,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (attributes == nullptr) {
        CFRelease(data);
        return nullptr;
    }
    CFErrorRef error = nullptr;
    SecKeyRef imported = SecKeyCreateWithData(data, attributes, &error);
    if (error != nullptr) CFRelease(error);
    CFRelease(attributes);
    CFRelease(data);
    return imported;
}

// BCrypt 的 ECDSA 签名是裸 r||s（各 32 字节，大端）。Security.framework 的
// *X962* 算法要求 DER 编码的 ECDSA-Sig-Value：SEQUENCE { INTEGER r, INTEGER s }。
// 两者必须互相转换，否则签名永远验不过。DER INTEGER 是有符号大端，最高位为 1 时
// 必须补一个 0x00 前导字节，转换时要按这个规则裁剪与补齐。
std::vector<std::uint8_t> RawSignatureToDer(const std::uint8_t* raw) {
    const auto encode_integer = [raw](std::size_t offset) {
        const std::uint8_t* cursor = raw + offset;
        std::size_t length = 32;
        while (length > 1 && *cursor == 0) {
            ++cursor;
            --length;
        }
        const bool negative = (*cursor & 0x80) != 0;
        std::vector<std::uint8_t> encoded;
        encoded.push_back(0x02);
        encoded.push_back(static_cast<std::uint8_t>(length + (negative ? 1 : 0)));
        if (negative) encoded.push_back(0x00);
        encoded.insert(encoded.end(), cursor, cursor + length);
        return encoded;
    };
    const auto r = encode_integer(0);
    const auto s_part = encode_integer(32);
    std::vector<std::uint8_t> body;
    body.reserve(r.size() + s_part.size());
    body.insert(body.end(), r.begin(), r.end());
    body.insert(body.end(), s_part.begin(), s_part.end());
    std::vector<std::uint8_t> der;
    der.push_back(0x30);
    // 两个 P-256 整数最多各 33 字节，加上各自 2 字节标签，body 不会超过 70，
    // 因此长度始终落在 DER 的短格式（<128）内，不需要长格式编码。
    der.push_back(static_cast<std::uint8_t>(body.size()));
    der.insert(der.end(), body.begin(), body.end());
    return der;
}

#endif  // _WIN32

}  // namespace

std::string Sha256Hex(std::span<const std::byte> bytes) noexcept {
    try {
        bool success{};
        const auto digest = Sha256Bytes(bytes, success);
        return success ? EncodeHex(digest) : std::string{};
    } catch (...) {
        return {};
    }
}

#if defined(_WIN32)

std::string Sha256FileHex(
    const std::filesystem::path& path, std::uint64_t maximum_bytes) noexcept {
    try {
        std::ifstream input(path, std::ios::binary);
        if (!input) return {};
        Algorithm algorithm(BCRYPT_SHA256_ALGORITHM);
        if (algorithm.get() == nullptr) return {};
        DWORD object_size{};
        DWORD copied{};
        if (!BCRYPT_SUCCESS(BCryptGetProperty(
                algorithm.get(), BCRYPT_OBJECT_LENGTH,
                reinterpret_cast<PUCHAR>(&object_size), sizeof(object_size), &copied, 0))) {
            return {};
        }
        std::vector<std::uint8_t> object(object_size);
        BCRYPT_HASH_HANDLE hash{};
        if (!BCRYPT_SUCCESS(BCryptCreateHash(
                algorithm.get(), &hash, object.data(), object_size, nullptr, 0, 0))) {
            return {};
        }
        std::array<char, 64U * 1024U> buffer{};
        std::uint64_t total{};
        bool ok = true;
        while (input) {
            input.read(buffer.data(), static_cast<std::streamsize>(buffer.size()));
            const auto count = input.gcount();
            if (count <= 0) break;
            total += static_cast<std::uint64_t>(count);
            if (total > maximum_bytes || !BCRYPT_SUCCESS(BCryptHashData(
                    hash, reinterpret_cast<PUCHAR>(buffer.data()),
                    static_cast<ULONG>(count), 0))) {
                ok = false;
                break;
            }
        }
        std::array<std::uint8_t, 32> digest{};
        ok = ok && input.eof() && BCRYPT_SUCCESS(BCryptFinishHash(
            hash, digest.data(), static_cast<ULONG>(digest.size()), 0));
        BCryptDestroyHash(hash);
        return ok ? EncodeHex(digest) : std::string{};
    } catch (...) {
        return {};
    }
}

#else  // !_WIN32

std::string Sha256FileHex(
    const std::filesystem::path& path, std::uint64_t maximum_bytes) noexcept {
    try {
        std::ifstream input(path, std::ios::binary);
        if (!input) return {};
        // CC_SHA256_CTX 是 CommonCrypto 的增量摘要上下文：分块喂入 64 KiB，
        // 与 Windows 侧的流式 BCrypt 行为一致，避免把整个文件读进内存。
        CC_SHA256_CTX context{};
        if (CC_SHA256_Init(&context) != 1) return {};
        std::array<char, 64U * 1024U> buffer{};
        std::uint64_t total{};
        bool ok = true;
        while (input) {
            input.read(buffer.data(), static_cast<std::streamsize>(buffer.size()));
            const auto count = input.gcount();
            if (count <= 0) break;
            total += static_cast<std::uint64_t>(count);
            if (total > maximum_bytes ||
                CC_SHA256_Update(&context, buffer.data(), static_cast<CC_LONG>(count)) != 1) {
                ok = false;
                break;
            }
        }
        std::array<std::uint8_t, 32> digest{};
        ok = ok && input.eof() && CC_SHA256_Final(digest.data(), &context) == 1;
        return ok ? EncodeHex(digest) : std::string{};
    } catch (...) {
        return {};
    }
}

#endif  // _WIN32

bool DecodeHex(std::string_view encoded, std::vector<std::uint8_t>& decoded) noexcept {
    try {
        if ((encoded.size() & 1U) != 0) return false;
        std::vector<std::uint8_t> result(encoded.size() / 2);
        for (std::size_t index = 0; index < result.size(); ++index) {
            const int high = HexValue(encoded[index * 2]);
            const int low = HexValue(encoded[index * 2 + 1]);
            if (high < 0 || low < 0) return false;
            result[index] = static_cast<std::uint8_t>((high << 4) | low);
        }
        decoded = std::move(result);
        return true;
    } catch (...) {
        return false;
    }
}

bool ConstantTimeHexEqual(
    std::string_view expected, std::string_view actual) noexcept {
    if (expected.size() != actual.size()) return false;
    unsigned difference{};
    for (std::size_t index = 0; index < expected.size(); ++index) {
        char left = expected[index];
        char right = actual[index];
        if (left >= 'A' && left <= 'F') left = static_cast<char>(left + ('a' - 'A'));
        if (right >= 'A' && right <= 'F') right = static_cast<char>(right + ('a' - 'A'));
        difference |= static_cast<unsigned>(static_cast<unsigned char>(left) ^
                                            static_cast<unsigned char>(right));
    }
    return difference == 0;
}

#if defined(_WIN32)

bool ValidateEcdsaP256PublicKey(std::string_view public_key_hex) noexcept {
    try {
        Algorithm algorithm(BCRYPT_ECDSA_P256_ALGORITHM);
        if (algorithm.get() == nullptr) return false;
        BCRYPT_KEY_HANDLE imported{};
        if (!ImportEcdsaP256PublicKey(algorithm.get(), public_key_hex, imported)) {
            return false;
        }
        BCryptDestroyKey(imported);
        return true;
    } catch (...) {
        return false;
    }
}

bool VerifyEcdsaP256Sha256(
    std::span<const std::byte> payload,
    std::string_view public_key_hex,
    std::string_view signature_hex) noexcept {
    try {
        std::vector<std::uint8_t> signature;
        if (!DecodeHex(signature_hex, signature) || signature.size() != 64) {
            return false;
        }
        bool digest_ok{};
        const auto digest = Sha256Bytes(payload, digest_ok);
        if (!digest_ok) return false;
        Algorithm algorithm(BCRYPT_ECDSA_P256_ALGORITHM);
        if (algorithm.get() == nullptr) return false;
        BCRYPT_KEY_HANDLE imported{};
        if (!ImportEcdsaP256PublicKey(algorithm.get(), public_key_hex, imported)) {
            return false;
        }
        const bool valid = BCRYPT_SUCCESS(BCryptVerifySignature(
            imported, nullptr, const_cast<PUCHAR>(digest.data()),
            static_cast<ULONG>(digest.size()), signature.data(),
            static_cast<ULONG>(signature.size()), 0));
        BCryptDestroyKey(imported);
        return valid;
    } catch (...) {
        return false;
    }
}

#else  // !_WIN32

bool ValidateEcdsaP256PublicKey(std::string_view public_key_hex) noexcept {
    try {
        SecKeyRef imported = ImportEcdsaP256PublicKey(public_key_hex);
        if (imported == nullptr) return false;
        CFRelease(imported);
        return true;
    } catch (...) {
        return false;
    }
}

bool VerifyEcdsaP256Sha256(
    std::span<const std::byte> payload,
    std::string_view public_key_hex,
    std::string_view signature_hex) noexcept {
    try {
        std::vector<std::uint8_t> signature;
        if (!DecodeHex(signature_hex, signature) || signature.size() != 64) {
            return false;
        }
        SecKeyRef imported = ImportEcdsaP256PublicKey(public_key_hex);
        if (imported == nullptr) return false;

        std::array<std::uint8_t, 32> digest{};
        bool digest_ok{};
        digest = Sha256Bytes(payload, digest_ok);
        if (!digest_ok) {
            CFRelease(imported);
            return false;
        }
        const auto der = RawSignatureToDer(signature.data());
        CFDataRef digest_data = CFDataCreate(nullptr, digest.data(), 32);
        CFDataRef signature_data =
            CFDataCreate(nullptr, der.data(), static_cast<CFIndex>(der.size()));
        bool valid = false;
        if (digest_data != nullptr && signature_data != nullptr) {
            CFErrorRef error = nullptr;
            // DigestX962SHA256 表示"输入已经是 SHA-256 摘要"，正好对应 Windows 侧
            // 先 BCryptHashData 再 BCryptVerifySignature 的两段式流程。
            valid = SecKeyVerifySignature(
                        imported, kSecKeyAlgorithmECDSASignatureDigestX962SHA256,
                        digest_data, signature_data, &error) == true;
            if (error != nullptr) CFRelease(error);
        }
        if (digest_data != nullptr) CFRelease(digest_data);
        if (signature_data != nullptr) CFRelease(signature_data);
        CFRelease(imported);
        return valid;
    } catch (...) {
        return false;
    }
}

#endif  // _WIN32

}  // namespace anomaly
