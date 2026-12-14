#include "anomaly/build_profile.hpp"

#include "build_profile_schema.hpp"
#include "pattern.hpp"


// 本文件对 Windows 的依赖只有三组，且都只与被分析文件的 PE 格式有关，与宿主系统
// 无关：
//   1) bcrypt    —— 计算 PE .text 段的 SHA-256；
//   2) winver    —— 读 PE 内嵌的 VS_VERSION_INFO 版本资源；
//   3) Windows.h —— DWORD/IMAGE_* PE 结构体 + MultiByteToWideChar。
// 因此 macOS 侧不做功能降级：SHA-256 换系统自带的 CommonCrypto；版本资源按 PE
// 规范自行解析（Windows 的 GetFileVersionInfoW 同样只是读文件字节，没有内核依赖）；
// PE 结构体与 UTF-8→宽字符转换在本文件内自给自足。
//
// 唯一的要求是两侧结果必须逐字节一致：哈希、版本号与 profile id 都是跨平台共享的
// 数据，Windows 上生成的 profile 在 macOS 上必须能匹配。
#if defined(_WIN32)
#include <Windows.h>
#include <bcrypt.h>
#include <winver.h>
#else
#include <CommonCrypto/CommonDigest.h>

#include <cstdint>
#endif

#include <nlohmann/json-schema.hpp>
#include <nlohmann/json.hpp>

#include <algorithm>
#include <array>
#include <cstring>
#include <fstream>
#include <functional>
#include <iomanip>
#include <initializer_list>
#include <limits>
#include <set>
#include <sstream>
#include <system_error>
#include <utility>

namespace anomaly {
namespace {

// PE 结构体在非 Windows 平台上没有系统头可引。这里只定义本文件真正用到的字段，
// 布局必须与 winnt.h 完全一致——它们靠 memcpy 直接从文件字节读入，任何字段偏移
// 或宽度错位都会让 fingerprint 算出错误结果。因此下面每个结构都用 static_assert
// 锁死 sizeof，并用 offsetof 校验关键字段。
#if !defined(_WIN32)

struct ImageDosHeader {
    std::uint16_t e_magic;
    std::uint16_t e_cblp;
    std::uint16_t e_cp;
    std::uint16_t e_crlc;
    std::uint16_t e_cparhdr;
    std::uint16_t e_minalloc;
    std::uint16_t e_maxalloc;
    std::uint16_t e_ss;
    std::uint16_t e_sp;
    std::uint16_t e_csum;
    std::uint16_t e_ip;
    std::uint16_t e_cs;
    std::uint16_t e_lfarlc;
    std::uint16_t e_ovno;
    std::uint16_t e_res[4];
    std::uint16_t e_oemid;
    std::uint16_t e_oeminfo;
    std::uint16_t e_res2[10];
    std::int32_t e_lfanew;
};

struct ImageFileHeader {
    std::uint16_t Machine;
    std::uint16_t NumberOfSections;
    std::uint32_t TimeDateStamp;
    std::uint32_t PointerToSymbolTable;
    std::uint32_t NumberOfSymbols;
    std::uint16_t SizeOfOptionalHeader;
    std::uint16_t Characteristics;
};

// 只需要 OptionalHeader 里的 Magic 与 SizeOfImage；其余字段用占位补齐，
// 因为 IMAGE_NT_HEADERS64 的读法依赖整个结构的前缀布局。
struct ImageOptionalHeader64Prefix {
    std::uint16_t Magic;
    std::uint8_t MajorLinkerVersion;
    std::uint8_t MinorLinkerVersion;
    std::uint32_t SizeOfCode;
    std::uint32_t SizeOfInitializedData;
    std::uint32_t SizeOfUninitializedData;
    std::uint32_t AddressOfEntryPoint;
    std::uint32_t BaseOfCode;
    std::uint64_t ImageBase;
    std::uint32_t SectionAlignment;
    std::uint32_t FileAlignment;
    std::uint16_t MajorOperatingSystemVersion;
    std::uint16_t MinorOperatingSystemVersion;
    std::uint16_t MajorImageVersion;
    std::uint16_t MinorImageVersion;
    std::uint16_t MajorSubsystemVersion;
    std::uint16_t MinorSubsystemVersion;
    std::uint32_t Win32VersionValue;
    std::uint32_t SizeOfImage;
    std::uint32_t SizeOfHeaders;
    std::uint32_t CheckSum;
    std::uint16_t Subsystem;
    std::uint16_t DllCharacteristics;
    std::uint64_t SizeOfStackReserve;
    std::uint64_t SizeOfStackCommit;
    std::uint64_t SizeOfHeapReserve;
    std::uint64_t SizeOfHeapCommit;
    std::uint32_t LoaderFlags;
    std::uint32_t NumberOfRvaAndSizes;
    struct {
        std::uint32_t VirtualAddress;
        std::uint32_t Size;
    } DataDirectory[16];
};

struct ImageNtHeaders64Prefix {
    std::uint32_t Signature;
    ImageFileHeader FileHeader;
    ImageOptionalHeader64Prefix OptionalHeader;
};

struct ImageSectionHeader {
    std::uint8_t Name[8];
    union {
        std::uint32_t VirtualSize;
        std::uint32_t PhysicalAddress;
    } Misc;
    std::uint32_t VirtualAddress;
    std::uint32_t SizeOfRawData;
    std::uint32_t PointerToRawData;
    std::uint32_t PointerToRelocations;
    std::uint32_t PointerToLinenumbers;
    std::uint16_t NumberOfRelocations;
    std::uint16_t NumberOfLinenumbers;
    std::uint32_t Characteristics;
};

static_assert(sizeof(ImageDosHeader) == 64, "IMAGE_DOS_HEADER must stay 64 bytes");
static_assert(offsetof(ImageDosHeader, e_lfanew) == 60, "e_lfanew offset");
static_assert(sizeof(ImageFileHeader) == 20, "IMAGE_FILE_HEADER must stay 20 bytes");
static_assert(sizeof(ImageOptionalHeader64Prefix) == 240, "PE32+ optional header must stay 240 bytes");
static_assert(sizeof(ImageNtHeaders64Prefix) == 264, "IMAGE_NT_HEADERS64 must stay 264 bytes");
static_assert(sizeof(ImageSectionHeader) == 40, "IMAGE_SECTION_HEADER must stay 40 bytes");

using IMAGE_DOS_HEADER = ImageDosHeader;
using IMAGE_FILE_HEADER = ImageFileHeader;
using IMAGE_NT_HEADERS64 = ImageNtHeaders64Prefix;
using IMAGE_SECTION_HEADER = ImageSectionHeader;

inline constexpr std::uint16_t IMAGE_DOS_SIGNATURE = 0x5A4D;      // "MZ"
inline constexpr std::uint32_t IMAGE_NT_SIGNATURE = 0x00004550;   // "PE\0\0"
inline constexpr std::uint16_t IMAGE_NT_OPTIONAL_HDR64_MAGIC = 0x20B;
inline constexpr std::uint32_t IMAGE_SCN_CNT_CODE = 0x00000020;
inline constexpr std::uint32_t IMAGE_SCN_MEM_EXECUTE = 0x20000000;

using DWORD = std::uint32_t;
using UINT = unsigned int;

#endif  // !_WIN32

using Json = nlohmann::json;

#if defined(_WIN32)

std::string Sha256(const void* data, std::size_t size) {
    BCRYPT_ALG_HANDLE algorithm{};
    BCRYPT_HASH_HANDLE hash{};
    std::array<std::uint8_t, 32> digest{};
    if (!BCRYPT_SUCCESS(BCryptOpenAlgorithmProvider(
            &algorithm, BCRYPT_SHA256_ALGORITHM, nullptr, 0))) {
        return {};
    }
    const auto close_algorithm = [&] { BCryptCloseAlgorithmProvider(algorithm, 0); };
    DWORD object_size{};
    DWORD copied{};
    if (!BCRYPT_SUCCESS(BCryptGetProperty(
            algorithm, BCRYPT_OBJECT_LENGTH,
            reinterpret_cast<PUCHAR>(&object_size), sizeof(object_size), &copied, 0))) {
        close_algorithm();
        return {};
    }
    std::vector<std::uint8_t> object(object_size);
    if (!BCRYPT_SUCCESS(BCryptCreateHash(
            algorithm, &hash, object.data(), object_size, nullptr, 0, 0)) ||
        !BCRYPT_SUCCESS(BCryptHashData(
            hash, reinterpret_cast<PUCHAR>(const_cast<void*>(data)),
            static_cast<ULONG>(size), 0)) ||
        !BCRYPT_SUCCESS(BCryptFinishHash(
            hash, digest.data(), static_cast<ULONG>(digest.size()), 0))) {
        if (hash != nullptr) BCryptDestroyHash(hash);
        close_algorithm();
        return {};
    }
    BCryptDestroyHash(hash);
    close_algorithm();
    std::ostringstream encoded;
    encoded << std::hex << std::setfill('0');
    for (const auto value : digest) encoded << std::setw(2) << static_cast<unsigned>(value);
    return encoded.str();
}

std::string ReadFileVersion(const std::filesystem::path& path) {
    DWORD ignored{};
    const DWORD size = GetFileVersionInfoSizeW(path.c_str(), &ignored);
    if (size == 0) return {};
    std::vector<std::byte> data(size);
    if (GetFileVersionInfoW(path.c_str(), 0, size, data.data()) == FALSE) return {};
    VS_FIXEDFILEINFO* info{};
    UINT info_size{};
    if (VerQueryValueW(data.data(), L"\\", reinterpret_cast<void**>(&info), &info_size) == FALSE ||
        info == nullptr || info_size < sizeof(*info) || info->dwSignature != 0xFEEF04BD) {
        return {};
    }
    return std::to_string(HIWORD(info->dwFileVersionMS)) + "." +
        std::to_string(LOWORD(info->dwFileVersionMS)) + "." +
        std::to_string(HIWORD(info->dwFileVersionLS)) + "." +
        std::to_string(LOWORD(info->dwFileVersionLS));
}

#else  // !_WIN32

std::string Sha256(const void* data, std::size_t size) {
    // CommonCrypto 是系统自带库（libSystem），与 bcrypt 一样不引入第三方依赖。
    // 输出格式必须与 Windows 侧逐字一致：32 字节小写十六进制、无分隔符，
    // 因为该字符串会写进 cross-platform 共享的 profile id。
    std::array<std::uint8_t, CC_SHA256_DIGEST_LENGTH> digest{};
    // CC_SHA256 对空指针 + 0 长度的行为与 Windows 侧不同（会解引用），这里显式处理：
    // SHA-256 的空输入有明确定义（e3b0c442...），不能因为入参为空就返回空串。
    if (data == nullptr && size != 0) return {};
    CC_SHA256(size == 0 ? "" : data, static_cast<CC_LONG>(size), digest.data());
    std::ostringstream encoded;
    encoded << std::hex << std::setfill('0');
    for (const auto value : digest) encoded << std::setw(2) << static_cast<unsigned>(value);
    return encoded.str();
}

namespace {

// 读取 PE 内嵌的 VS_VERSION_INFO。Windows 的 GetFileVersionInfoW 本质就是按 PE
// 资源目录规范去 .rsrc 段里找版本资源，没有任何内核态依赖，所以 macOS 上可以
// 完整复刻：先定位 .rsrc 段，再按 IMAGE_RESOURCE_DIRECTORY 三层（类型/名称/语言）
// 下钻到 RT_VERSION，最后简化格式的 VS_VERSIONINFO 里取 VS_FIXEDFILEINFO。
//
// 版本资源里的固定字段按 PE 规范是 big-endian（只有 VS_FIXEDFILEINFO 的数值字段
// 如此，其它字段仍按资源本身的字节序），必须显式按大端解析，否则版本号会错位。
std::uint32_t ReadBigEndian32(const std::uint8_t* bytes) {
    return (static_cast<std::uint32_t>(bytes[0]) << 24) |
           (static_cast<std::uint32_t>(bytes[1]) << 16) |
           (static_cast<std::uint32_t>(bytes[2]) << 8) |
           static_cast<std::uint32_t>(bytes[3]);
}

std::uint16_t ReadLittleEndian16(const std::uint8_t* bytes) {
    return static_cast<std::uint16_t>(bytes[0] | (bytes[1] << 8));
}

std::uint32_t ReadLittleEndian32(const std::uint8_t* bytes) {
    return static_cast<std::uint32_t>(bytes[0]) |
           (static_cast<std::uint32_t>(bytes[1]) << 8) |
           (static_cast<std::uint32_t>(bytes[2]) << 16) |
           (static_cast<std::uint32_t>(bytes[3]) << 24);
}

// 资源版本号到 "a.b.c.d" 的拆分规则与 Windows 的 HIWORD/LOWORD 一致：
// dwFileVersionMS 的高 16 位是 a、低 16 位是 b；LS 同理给出 c 和 d。
std::string FormatVersion(std::uint32_t most_significant, std::uint32_t least_significant) {
    return std::to_string(most_significant >> 16) + "." +
        std::to_string(most_significant & 0xFFFFu) + "." +
        std::to_string(least_significant >> 16) + "." +
        std::to_string(least_significant & 0xFFFFu);
}

}  // namespace

std::string ReadFileVersion(const std::filesystem::path& path) {
    std::error_code error;
    const auto file_size = std::filesystem::file_size(path, error);
    if (error || file_size == 0) return {};
    std::ifstream input(path, std::ios::binary);
    if (!input) return {};
    std::vector<std::uint8_t> image(static_cast<std::size_t>(file_size));
    input.read(reinterpret_cast<char*>(image.data()), static_cast<std::streamsize>(image.size()));
    if (!input && !image.empty()) return {};

    if (image.size() < sizeof(IMAGE_DOS_HEADER)) return {};
    IMAGE_DOS_HEADER dos{};
    std::memcpy(&dos, image.data(), sizeof(dos));
    if (dos.e_magic != IMAGE_DOS_SIGNATURE || dos.e_lfanew < 0) return {};
    const auto nt_offset = static_cast<std::size_t>(dos.e_lfanew);
    if (nt_offset > image.size() || image.size() - nt_offset < sizeof(IMAGE_NT_HEADERS64)) {
        return {};
    }
    IMAGE_NT_HEADERS64 nt{};
    std::memcpy(&nt, image.data() + nt_offset, sizeof(nt));
    if (nt.Signature != IMAGE_NT_SIGNATURE ||
        nt.OptionalHeader.Magic != IMAGE_NT_OPTIONAL_HDR64_MAGIC) {
        return {};
    }
    const auto section_offset = nt_offset + sizeof(DWORD) + sizeof(IMAGE_FILE_HEADER) +
        nt.FileHeader.SizeOfOptionalHeader;
    const auto section_bytes =
        static_cast<std::size_t>(nt.FileHeader.NumberOfSections) * sizeof(IMAGE_SECTION_HEADER);
    if (section_offset > image.size() || section_bytes > image.size() - section_offset) return {};

    // 版本资源一定在 .rsrc 段。找不到就直接返回空串：没有版本资源的 PE 本来就没有
    // 版本号可读，这与 Windows 上 GetFileVersionInfoSizeW 返回 0 的结果一致。
    const IMAGE_SECTION_HEADER* resources = nullptr;
    for (std::size_t index = 0; index < nt.FileHeader.NumberOfSections; ++index) {
        IMAGE_SECTION_HEADER section{};
        std::memcpy(&section, image.data() + section_offset + index * sizeof(section),
                    sizeof(section));
        if (std::memcmp(section.Name, ".rsrc", 5) == 0) {
            resources = nullptr;
            // 段表在循环外不做缓存，这里记录偏移即可，故用局部变量暂存。
            const auto raw_offset = static_cast<std::size_t>(section.PointerToRawData);
            const auto raw_size = static_cast<std::size_t>(section.SizeOfRawData);
            if (raw_offset > image.size() || raw_size > image.size() - raw_offset) return {};
            const auto* base = image.data() + raw_offset;
            // 资源目录根：NumberOfNamedEntries + NumberOfIdEntries 个目录项。
            if (raw_size < 16) return {};
            const std::uint16_t named = ReadLittleEndian16(base + 12);
            const std::uint16_t ids = ReadLittleEndian16(base + 14);
            const std::size_t entry_count = static_cast<std::size_t>(named) + ids;
            if (16 + entry_count * 8 > raw_size) return {};
            // 第一层按类型找 RT_VERSION（值为 16）。
            std::optional<std::size_t> version_dir;
            for (std::size_t entry = 0; entry < entry_count; ++entry) {
                const auto* item = base + 16 + entry * 8;
                if (ReadBigEndian32(item) == 16 && (item[4] & 0x80) != 0) {
                    version_dir = static_cast<std::size_t>(
                        ReadLittleEndian32(item + 4) & 0x7FFFFFFFu);
                    break;
                }
            }
            if (!version_dir) return {};
            // 第二层是名称、第三层是语言，两层都只需取第一个子目录项。
            std::optional<std::size_t> name_dir;
            if (*version_dir + 16 <= raw_size) {
                const auto* dir = base + *version_dir;
                if (ReadLittleEndian16(dir + 12) + ReadLittleEndian16(dir + 14) > 0 &&
                    *version_dir + 24 <= raw_size && (dir[20] & 0x80) != 0) {
                    name_dir = static_cast<std::size_t>(ReadLittleEndian32(dir + 20) & 0x7FFFFFFFu);
                }
            }
            if (!name_dir) return {};
            std::optional<std::size_t> language_dir;
            if (*name_dir + 16 <= raw_size) {
                const auto* dir = base + *name_dir;
                if (ReadLittleEndian16(dir + 12) + ReadLittleEndian16(dir + 14) > 0 &&
                    *name_dir + 24 <= raw_size && (dir[20] & 0x80) != 0) {
                    language_dir =
                        static_cast<std::size_t>(ReadLittleEndian32(dir + 20) & 0x7FFFFFFFu);
                }
            }
            if (!language_dir) return {};
            // 第四层才是数据项：前 4 字节是数据的 RVA，后 4 字节是大小。
            if (*language_dir + 16 > raw_size) return {};
            const auto* data_entry = base + *language_dir;
            if (ReadLittleEndian16(data_entry + 12) + ReadLittleEndian16(data_entry + 14) == 0) {
                return {};
            }
            if (*language_dir + 24 > raw_size) return {};
            const std::uint32_t data_rva = ReadLittleEndian32(data_entry + 20);
            // 数据 RVA 要换算成文件偏移：减去 .rsrc 的 VirtualAddress 再加上其 raw 偏移。
            if (data_rva < section.VirtualAddress) return {};
            const std::size_t data_offset =
                raw_offset + (data_rva - section.VirtualAddress);
            if (data_offset > raw_size || data_offset + 40 > image.size() - raw_offset) return {};
            const auto* blob = base + (data_rva - section.VirtualAddress);
            // VS_FIXEDFILEINFO 前 6 字节：wLength、wValueLength、wType，
            // 之后是 4 字节的 "VS_VERSION_INFO\0"（12 字符 = 24 字节）签名。
            // 固定信息结构从签名之后开始，其首个字段必须是 0xFEEF04BD。
            const std::size_t fixed_offset = 6 + 24;
            if (data_offset + fixed_offset + 52 > raw_size) return {};
            const auto* fixed_info = blob + fixed_offset;
            if (ReadBigEndian32(fixed_info) != 0xFEEF04BDu) return {};
            const std::uint32_t file_version_ms = ReadBigEndian32(fixed_info + 8);
            const std::uint32_t file_version_ls = ReadBigEndian32(fixed_info + 12);
            return FormatVersion(file_version_ms, file_version_ls);
        }
    }
    static_cast<void>(resources);
    return {};
}

#endif  // _WIN32

std::string ToLowerAscii(std::string value) {
    std::ranges::transform(value, value.begin(), [](unsigned char character) {
        return static_cast<char>(std::tolower(character));
    });
    return value;
}

#if defined(_WIN32)

std::wstring WideUtf8(const std::string& value) {
    if (value.empty()) return {};
    const int size = MultiByteToWideChar(
        CP_UTF8, MB_ERR_INVALID_CHARS, value.data(), static_cast<int>(value.size()), nullptr, 0);
    if (size <= 0) throw std::runtime_error("profile contains invalid UTF-8");
    std::wstring result(static_cast<std::size_t>(size), L'\0');
    MultiByteToWideChar(
        CP_UTF8, MB_ERR_INVALID_CHARS, value.data(), static_cast<int>(value.size()),
        result.data(), size);
    return result;
}

#else  // !_WIN32

std::wstring WideUtf8(const std::string& value) {
    // 语义必须与 Windows 侧严格对齐：MB_ERR_INVALID_CHARS 让非法 UTF-8 直接失败，
    // 调用方依赖这个异常来拒绝损坏的 profile。因此这里不能用"非法字节替换成 U+FFFD"
    // 的宽松策略（src/platform/macos/memory.cpp 里的 ToWidePath 是宽松版，不能复用）。
    // macOS 的 wchar_t 是 4 字节，解码后一个码点对应一个宽字符。
    if (value.empty()) return {};
    std::wstring result;
    result.reserve(value.size());
    std::size_t index = 0;
    while (index < value.size()) {
        const auto lead = static_cast<unsigned char>(value[index]);
        std::uint32_t codepoint = 0;
        std::size_t length = 0;
        if (lead < 0x80) {
            codepoint = lead;
            length = 1;
        } else if ((lead & 0xE0) == 0xC0) {
            codepoint = lead & 0x1F;
            length = 2;
        } else if ((lead & 0xF0) == 0xE0) {
            codepoint = lead & 0x0F;
            length = 3;
        } else if ((lead & 0xF8) == 0xF0) {
            codepoint = lead & 0x07;
            length = 4;
        } else {
            throw std::runtime_error("profile contains invalid UTF-8");
        }
        if (index + length > value.size()) throw std::runtime_error("profile contains invalid UTF-8");
        for (std::size_t offset = 1; offset < length; ++offset) {
            const auto continuation = static_cast<unsigned char>(value[index + offset]);
            if ((continuation & 0xC0) != 0x80) {
                throw std::runtime_error("profile contains invalid UTF-8");
            }
            codepoint = (codepoint << 6) | (continuation & 0x3F);
        }
        // 拒绝过长编码、代理区码点与超范围码点：这些在 Windows 上同样会因
        // MB_ERR_INVALID_CHARS 失败，放行会让两侧对同一份 profile 结论不一致。
        const bool overlong = (length == 2 && codepoint < 0x80) ||
            (length == 3 && codepoint < 0x800) || (length == 4 && codepoint < 0x10000);
        const bool surrogate = codepoint >= 0xD800 && codepoint <= 0xDFFF;
        if (overlong || surrogate || codepoint > 0x10FFFF) {
            throw std::runtime_error("profile contains invalid UTF-8");
        }
        result.push_back(static_cast<wchar_t>(codepoint));
        index += length;
    }
    return result;
}

#endif  // _WIN32

std::optional<std::string> ReadText(const std::filesystem::path& path, std::size_t maximum) {
    std::error_code error;
    const auto size = std::filesystem::file_size(path, error);
    if (error || size > maximum) return std::nullopt;
    std::ifstream input(path, std::ios::binary);
    if (!input) return std::nullopt;
    std::string text(static_cast<std::size_t>(size), '\0');
    if (!text.empty()) input.read(text.data(), static_cast<std::streamsize>(text.size()));
    if (!input && !text.empty()) return std::nullopt;
    return text;
}

void AddDiagnostic(
    BuildProfileParseResult& result,
    const std::filesystem::path& source,
    std::string path,
    std::string message) {
    result.diagnostics.push_back({source, std::move(path), std::move(message)});
}

bool ParseFeatureStringLists(
    const Json& document,
    std::string_view field,
    const std::map<std::string, std::vector<std::string>, std::less<>>& features,
    bool values_must_be_features,
    std::map<std::string, std::vector<std::string>, std::less<>>& output,
    BuildProfileParseResult& result,
    const std::filesystem::path& source) {
    const auto extension = document.find(std::string(field));
    if (extension == document.end()) return true;
    const std::string root = "/" + std::string(field);
    if (!extension->is_object()) {
        AddDiagnostic(result, source, root, "must be an object keyed by feature id");
        return false;
    }
    if (extension->size() > 128) {
        AddDiagnostic(result, source, root, "contains too many feature entries");
        return false;
    }
    for (auto iterator = extension->begin(); iterator != extension->end(); ++iterator) {
        const std::string path = root + "/" + iterator.key();
        if (!features.contains(iterator.key())) {
            AddDiagnostic(result, source, path, "references an unknown feature");
            continue;
        }
        if (!iterator.value().is_array()) {
            AddDiagnostic(result, source, path, "must be an array of strings");
            continue;
        }
        if (iterator.value().size() > 64) {
            AddDiagnostic(result, source, path, "contains too many entries");
            continue;
        }
        std::set<std::string, std::less<>> values;
        for (std::size_t index{}; index < iterator.value().size(); ++index) {
            const Json& value = iterator.value().at(index);
            const std::string item_path = path + "/" + std::to_string(index);
            if (!value.is_string()) {
                AddDiagnostic(result, source, item_path, "must be a string");
                continue;
            }
            const std::string item = value.get<std::string>();
            if (item.empty() || item.size() > 128) {
                AddDiagnostic(result, source, item_path, "must contain 1 to 128 characters");
                continue;
            }
            if (values_must_be_features && !features.contains(item)) {
                AddDiagnostic(result, source, item_path, "references an unknown feature " + item);
                continue;
            }
            if (!values.insert(item).second) {
                AddDiagnostic(result, source, item_path, "must not repeat an entry");
            }
        }
        output.emplace(iterator.key(), std::vector<std::string>(values.begin(), values.end()));
    }
    return result.diagnostics.empty();
}

[[nodiscard]] Ue5AckMode ParseAckMode(const std::string_view value) {
    if (value == "none") return Ue5AckMode::None;
    if (value == "always") return Ue5AckMode::Always;
    if (value == "presence-bit") return Ue5AckMode::PresenceBit;
    throw std::invalid_argument("unknown packet ACK mode");
}

[[nodiscard]] Ue5PacketCaptureStage ParseCaptureStage(const std::string_view value) {
    if (value == "post-packet-handler") return Ue5PacketCaptureStage::PostPacketHandler;
    throw std::invalid_argument("unknown packet capture stage");
}

[[nodiscard]] Ue5PacketProtection ParsePacketProtection(const std::string_view value) {
    if (value == "clear") return Ue5PacketProtection::Clear;
    throw std::invalid_argument("unknown packet protection state");
}

[[nodiscard]] Ue5PartialIdMode ParsePartialIdMode(const std::string_view value) {
    if (value == "none") return Ue5PartialIdMode::None;
    if (value == "explicit") return Ue5PartialIdMode::Explicit;
    throw std::invalid_argument("unknown packet partial identifier mode");
}

[[nodiscard]] Ue5SchemaFamily ParseSchemaFamily(const std::string_view value) {
    if (value == "legacy-rep-layout") return Ue5SchemaFamily::LegacyRepLayout;
    if (value == "iris") return Ue5SchemaFamily::Iris;
    throw std::invalid_argument("unknown UE packet schema family");
}

[[nodiscard]] Ue5FieldStreamEncoding ParseFieldStreamEncoding(const std::string_view value) {
    if (value == "verified-tagged-fields-v1") {
        return Ue5FieldStreamEncoding::VerifiedTaggedFieldsV1;
    }
    throw std::invalid_argument("unknown UE packet field stream encoding");
}

[[nodiscard]] Ue5FieldEncoding ParseFieldEncoding(const std::string_view value) {
    if (value == "boolean") return Ue5FieldEncoding::Boolean;
    if (value == "unsigned") return Ue5FieldEncoding::Unsigned;
    if (value == "signed") return Ue5FieldEncoding::Signed;
    if (value == "float32") return Ue5FieldEncoding::Float32;
    if (value == "utf8") return Ue5FieldEncoding::Utf8;
    if (value == "bytes") return Ue5FieldEncoding::Bytes;
    if (value == "vector3-float32") return Ue5FieldEncoding::Vector3Float32;
    throw std::invalid_argument("unknown UE packet field encoding");
}

[[nodiscard]] bool FeatureRequiresSymbol(
    const BuildProfile& profile,
    const std::string_view feature,
    const std::string_view symbol) {
    const auto found = profile.features.find(std::string(feature));
    if (found == profile.features.end()) return false;
    return std::find(found->second.begin(), found->second.end(), symbol) != found->second.end();
}

[[nodiscard]] bool FeatureRequiresDependency(
    const BuildProfile& profile,
    const std::string_view feature,
    const std::string_view dependency) {
    const auto found = profile.feature_dependencies.find(std::string(feature));
    return found != profile.feature_dependencies.end() &&
        std::find(found->second.begin(), found->second.end(), dependency) != found->second.end();
}

[[nodiscard]] bool FeatureDeclaresLayoutValidator(
    const BuildProfile& profile,
    const std::string_view feature,
    const std::string_view validator) {
    const auto found = profile.feature_layout_validators.find(std::string(feature));
    return found != profile.feature_layout_validators.end() &&
        std::find(found->second.begin(), found->second.end(), validator) != found->second.end();
}

void ValidateReflectionFeatureContract(
    const BuildProfile& profile,
    const std::string_view feature,
    const std::initializer_list<std::string_view> required_symbols,
    const std::initializer_list<std::string_view> required_dependencies,
    const std::string_view required_validator,
    const std::initializer_list<std::string_view> required_layout,
    BuildProfileParseResult& result,
    const std::filesystem::path& source) {
    if (!profile.features.contains(std::string(feature))) return;

    for (const std::string_view symbol : required_symbols) {
        if (FeatureRequiresSymbol(profile, feature, symbol)) continue;
        AddDiagnostic(
            result, source, "/features/" + std::string(feature),
            "must require " + std::string(symbol));
    }
    for (const std::string_view dependency : required_dependencies) {
        if (FeatureRequiresDependency(profile, feature, dependency)) continue;
        AddDiagnostic(
            result, source, "/featureDependencies/" + std::string(feature),
            "must require feature dependency " + std::string(dependency));
    }
    if (!FeatureDeclaresLayoutValidator(profile, feature, required_validator)) {
        AddDiagnostic(
            result, source, "/featureLayoutValidators/" + std::string(feature),
            "must require " + std::string(required_validator));
    }
    for (const std::string_view key : required_layout) {
        if (profile.layout.contains(std::string(key)) ||
            (!profile.layout_candidates.empty() && std::ranges::all_of(profile.layout_candidates,
                [key](const auto& candidate) { return candidate.values.contains(key); }))) continue;
        AddDiagnostic(
            result, source, "/layout/" + std::string(key),
            std::string(feature) + " requires this layout field");
    }
}

void ValidateReflectionFeatureContracts(
    const BuildProfile& profile,
    BuildProfileParseResult& result,
    const std::filesystem::path& source) {
    ValidateReflectionFeatureContract(
        profile, "ue5.ftext",
        {"ue5.FTextData.GetDisplayString", "ue5.FTextDataStringTableEntry.GetSharedDisplayString",
         "ue5.StringTableRegistry"}, {"ue5.names"}, "ue5-ftext-layout-v1",
        {"ftext.textData", "ftextData.textSource", "ftextData.displayStringGetter",
         "ftextData.sharedDisplayStringGetter", "ftextData.sharedDisplayString",
         "ftextData.stringTableReference", "ftextStringTableReference.tableId",
         "ftextStringTableReference.keyId", "ftextStringTableReference.cachedDisplayString",
         "sharedString.value", "stringTable.entries", "stringTableEntry.sourceString",
         "stringTable.mapElementStride", "stringTable.mapValue", "fstring.data",
         "fstring.count", "fstring.capacity", "dataTable.rowMapData", "dataTable.rowMapNum",
         "dataTable.rowMapMax", "dataTable.rowMapNumFree", "dataTable.rowMapInlineFlags",
         "dataTable.rowMapFlagsData", "dataTable.rowMapFlagsNum", "dataTable.rowMapFlagsMax"},
        result, source);
    ValidateReflectionFeatureContract(
        profile, "ue5.process-event", {"ue5.ProcessEvent"}, {},
        "ue5-process-event-abi-v1", {}, result, source);
    ValidateReflectionFeatureContract(
        profile, "ue5.object-find", {"ue5.StaticFindObject"}, {"ue5.objects"},
        "ue5-static-find-object-abi-v1",
        {"object.internalIndex", "objects.itemsOffset", "objects.maxCountOffset",
         "objects.countOffset", "objects.maxChunksOffset", "objects.numChunksOffset",
         "objects.chunkCountSize", "objects.chunkSize", "objects.itemStride",
         "objects.objectOffset", "objects.serialOffset"},
        result, source);
    ValidateReflectionFeatureContract(
        profile, "ue5.actor-process-event", {"ue5.AActorProcessEvent"},
        {"ue5.process-event"}, "ue5-actor-process-event-abi-v1", {}, result, source);
    ValidateReflectionFeatureContract(
        profile, "ue5.ahud", {}, {"ue5.functions", "ue5.process-event"},
        "ue5-ahud-reflection-v1",
        {"object.class", "object.nameOffset", "object.outer",
         "ustruct.propertyLink", "ufunction.numParms", "ufunction.parmsSize",
         "ufunction.returnValueOffset", "ffield.class", "ffield.name",
         "ffieldClass.name", "fproperty.arrayDim", "fproperty.elementSize",
         "fproperty.offsetInternal", "fproperty.propertyLinkNext",
         "fstructProperty.struct", "fboolProperty.fieldSize",
         "fboolProperty.byteOffset", "fboolProperty.byteMask",
         "fboolProperty.fieldMask"},
        result, source);
    ValidateReflectionFeatureContract(
        profile, "ue5.actors",
        {"ue5.GWorld", "ue5.GameTick", "ue5.FNamePool"},
        {"ue5.world", "ue5.names"},
        "ue5-actors-reflection-v1",
        {"world.persistentLevel", "level.actors", "object.class", "object.nameOffset",
         "object.outer", "names.blocksOffset", "names.blockBits", "names.entryStride",
         "names.headerLengthShift"},
        result, source);
    ValidateReflectionFeatureContract(
        profile, "ue5.functions",
        {"ue5.GObjects", "ue5.GameTick", "ue5.FNamePool"},
        {"ue5.objects", "ue5.names"},
        "ue5-functions-reflection-v1",
        {"object.class", "object.nameOffset", "object.outer", "ufunction.numParms",
         "ufunction.parmsSize", "ufunction.returnValueOffset", "names.blocksOffset",
         "names.blockBits", "names.entryStride", "names.headerLengthShift", "objects.itemsOffset",
         "objects.maxCountOffset", "objects.countOffset", "objects.maxChunksOffset",
         "objects.numChunksOffset", "objects.chunkCountSize", "objects.chunkSize",
         "objects.itemStride", "objects.objectOffset", "objects.serialOffset"},
        result, source);
}

void ParseNetworkProtocol(
    const Json& document,
    BuildProfile& profile,
    BuildProfileParseResult& result,
    const std::filesystem::path& source) {
    const auto network = document.find("network");
    if (network == document.end()) return;

    try {
        ProfileNetworkProtocol parsed;
        const Json& capture = network->at("capture");
        const auto parse_capture_boundary = [](const Json& value) {
            ProfileNetworkCaptureBoundary boundary;
            boundary.feature = value.at("feature").get<std::string>();
            boundary.boundary_symbol = value.at("boundarySymbol").get<std::string>();
            boundary.abi_validator = value.at("abiValidator").get<std::string>();
            boundary.capture_stage = ParseCaptureStage(value.at("stage").get<std::string>());
            boundary.capture_protection =
                ParsePacketProtection(value.at("protection").get<std::string>());
            return boundary;
        };
        parsed.inbound = parse_capture_boundary(capture.at("inbound"));
        parsed.outbound = parse_capture_boundary(capture.at("outbound"));

        Ue5PacketProtocolProfile& protocol = parsed.protocol;
        const Json& header = network->at("header");
        protocol.header.sequence_bits =
            static_cast<std::uint8_t>(header.at("sequenceBits").get<std::uint32_t>());
        protocol.header.ack_mode = ParseAckMode(header.at("ackMode").get<std::string>());
        protocol.header.ack_sequence_bits =
            static_cast<std::uint8_t>(header.at("ackSequenceBits").get<std::uint32_t>());
        protocol.header.ack_history_bits =
            static_cast<std::uint8_t>(header.at("ackHistoryBits").get<std::uint32_t>());
        protocol.header.bunch_count_bits =
            static_cast<std::uint8_t>(header.at("bunchCountBits").get<std::uint32_t>());

        const Json& bunch = network->at("bunch");
        protocol.bunch.maximum_channels = bunch.at("maximumChannels").get<std::uint32_t>();
        protocol.bunch.maximum_channel_types = bunch.at("maximumChannelTypes").get<std::uint32_t>();
        protocol.bunch.maximum_reliable_sequence =
            bunch.at("maximumReliableSequence").get<std::uint32_t>();
        protocol.bunch.maximum_partial_id = bunch.at("maximumPartialId").get<std::uint32_t>();
        protocol.bunch.maximum_payload_bits = bunch.at("maximumPayloadBits").get<std::uint32_t>();
        protocol.bunch.close_has_dormancy_bit = bunch.at("closeHasDormancyBit").get<bool>();
        protocol.bunch.has_package_map_export_flags =
            bunch.at("hasPackageMapExportFlags").get<bool>();
        protocol.bunch.partial_id_mode =
            ParsePartialIdMode(bunch.at("partialIdMode").get<std::string>());

        const Json& limits = network->at("limits");
        protocol.limits.maximum_packet_bits = limits.at("maximumPacketBits").get<std::size_t>();
        protocol.limits.maximum_connections = limits.at("maximumConnections").get<std::size_t>();
        protocol.limits.maximum_packet_history = limits.at("maximumPacketHistory").get<std::size_t>();
        protocol.limits.maximum_bunches_per_packet =
            limits.at("maximumBunchesPerPacket").get<std::size_t>();
        protocol.limits.maximum_open_partial_bunches =
            limits.at("maximumOpenPartialBunches").get<std::size_t>();
        protocol.limits.maximum_partial_fragments =
            limits.at("maximumPartialFragments").get<std::size_t>();
        protocol.limits.maximum_partial_packet_age =
            limits.at("maximumPartialPacketAge").get<std::size_t>();
        protocol.limits.maximum_partial_bunch_bits =
            limits.at("maximumPartialBunchBits").get<std::size_t>();
        protocol.limits.maximum_partial_state_bits =
            limits.at("maximumPartialStateBits").get<std::size_t>();
        protocol.limits.maximum_fields_per_bunch =
            limits.at("maximumFieldsPerBunch").get<std::size_t>();
        protocol.limits.maximum_field_bytes = limits.at("maximumFieldBytes").get<std::size_t>();

        for (const Json& schema : network->at("schemas")) {
            Ue5ChannelSchema parsed_schema;
            parsed_schema.channel_type = schema.at("channelType").get<std::uint32_t>();
            parsed_schema.id = schema.at("id").get<std::string>();
            parsed_schema.family = ParseSchemaFamily(schema.at("family").get<std::string>());
            parsed_schema.encoding =
                ParseFieldStreamEncoding(schema.at("encoding").get<std::string>());
            for (const Json& field : schema.at("fields")) {
                Ue5FieldDefinition parsed_field;
                parsed_field.handle = field.at("handle").get<std::uint32_t>();
                parsed_field.name = field.at("name").get<std::string>();
                parsed_field.encoding =
                    ParseFieldEncoding(field.at("encoding").get<std::string>());
                parsed_field.bit_width =
                    static_cast<std::uint8_t>(field.at("bitWidth").get<std::uint32_t>());
                parsed_field.maximum_length = field.at("maximumLength").get<std::uint32_t>();
                parsed_schema.fields.push_back(std::move(parsed_field));
            }
            protocol.schemas.push_back(std::move(parsed_schema));
        }

        const auto validate_capture = [&](const ProfileNetworkCaptureBoundary& boundary,
                                          const std::string_view direction) {
            const std::string path = "/network/capture/" + std::string(direction);
            if (!profile.features.contains(boundary.feature)) {
                AddDiagnostic(
                    result, source, path + "/feature",
                    "references an unknown profile feature");
                return false;
            }
            if (!profile.symbols.contains(boundary.boundary_symbol)) {
                AddDiagnostic(
                    result, source, path + "/boundarySymbol",
                    "references an unknown profile symbol");
                return false;
            }
            if (!FeatureRequiresSymbol(profile, boundary.feature, boundary.boundary_symbol)) {
                AddDiagnostic(
                    result, source, path + "/boundarySymbol",
                    "the capture feature does not require the capture boundary symbol");
                return false;
            }
            const auto validators = profile.feature_layout_validators.find(boundary.feature);
            if (validators == profile.feature_layout_validators.end() ||
                std::find(
                    validators->second.begin(), validators->second.end(),
                    boundary.abi_validator) == validators->second.end()) {
                AddDiagnostic(
                    result, source, path + "/abiValidator",
                    "the capture feature does not require the declared ABI validator");
                return false;
            }
            return true;
        };
        if (!validate_capture(parsed.inbound, "inbound") ||
            !validate_capture(parsed.outbound, "outbound")) {
            return;
        }

        if (protocol.header.ack_mode == Ue5AckMode::None &&
            (protocol.header.ack_sequence_bits != 0U || protocol.header.ack_history_bits != 0U)) {
            AddDiagnostic(
                result, source, "/network/header",
                "ACK-disabled packet profiles must not declare ACK widths");
            return;
        }
        if (protocol.bunch.partial_id_mode == Ue5PartialIdMode::None &&
            protocol.bunch.maximum_partial_id != 0U) {
            AddDiagnostic(
                result, source, "/network/bunch/maximumPartialId",
                "a non-explicit partial identifier mode requires a zero maximum");
            return;
        }
        if (protocol.bunch.partial_id_mode == Ue5PartialIdMode::Explicit &&
            protocol.bunch.maximum_partial_id == 0U) {
            AddDiagnostic(
                result, source, "/network/bunch/maximumPartialId",
                "an explicit partial identifier mode requires a nonzero maximum");
            return;
        }
        if (protocol.bunch.maximum_payload_bits > protocol.limits.maximum_packet_bits ||
            protocol.limits.maximum_partial_bunch_bits < protocol.bunch.maximum_payload_bits ||
            protocol.limits.maximum_partial_state_bits < protocol.limits.maximum_partial_bunch_bits) {
            AddDiagnostic(
                result, source, "/network/limits",
                "packet, payload, and partial-state limits are inconsistent");
            return;
        }

        profile.network_protocol = std::move(parsed);
    } catch (const std::exception& exception) {
        AddDiagnostic(result, source, "/network", exception.what());
    }
}

void ValidateFeatureDependencyCycles(
    const std::map<std::string, std::vector<std::string>, std::less<>>& features,
    const std::map<std::string, std::vector<std::string>, std::less<>>& dependencies,
    BuildProfileParseResult& result,
    const std::filesystem::path& source) {
    enum class VisitState : std::uint8_t { Unvisited, Visiting, Completed };

    std::map<std::string, VisitState, std::less<>> visits;
    std::function<void(const std::string&)> visit;
    visit = [&](const std::string& feature) {
        auto& state = visits[feature];
        if (state != VisitState::Unvisited) return;

        state = VisitState::Visiting;
        if (const auto found = dependencies.find(feature); found != dependencies.end()) {
            for (const auto& dependency : found->second) {
                const VisitState dependency_state = visits[dependency];
                if (dependency_state == VisitState::Visiting) {
                    AddDiagnostic(
                        result, source, "/featureDependencies/" + feature,
                        "feature dependency cycle through " + dependency);
                    continue;
                }
                if (dependency_state == VisitState::Unvisited) visit(dependency);
            }
        }
        state = VisitState::Completed;
    };

    for (const auto& [feature, unused] : features) {
        static_cast<void>(unused);
        visit(feature);
    }
}

class SchemaErrorHandler final : public nlohmann::json_schema::basic_error_handler {
public:
    void error(
        const nlohmann::json::json_pointer& pointer,
        const nlohmann::json& instance,
        const std::string& message) override {
        static_cast<void>(instance);
        basic_error_handler::error(pointer, instance, message);
        errors.push_back({pointer.to_string(), message});
    }

    std::vector<std::pair<std::string, std::string>> errors;
};

}  // namespace

std::optional<BuildFingerprint> FingerprintPeFile(
    const std::filesystem::path& path,
    std::string game,
    std::string* error) {
    const auto fail = [&](std::string message) -> std::optional<BuildFingerprint> {
        if (error != nullptr) *error = std::move(message);
        return std::nullopt;
    };
    const auto bytes = ReadText(path, (std::numeric_limits<std::size_t>::max)());
    if (!bytes) return fail("failed to read PE file");
    if (bytes->size() < sizeof(IMAGE_DOS_HEADER)) return fail("truncated DOS header");
    IMAGE_DOS_HEADER dos{};
    std::memcpy(&dos, bytes->data(), sizeof(dos));
    if (dos.e_magic != IMAGE_DOS_SIGNATURE || dos.e_lfanew < 0) {
        return fail("invalid DOS header");
    }
    const std::size_t nt_offset = static_cast<std::size_t>(dos.e_lfanew);
    if (nt_offset > bytes->size() || bytes->size() - nt_offset < sizeof(IMAGE_NT_HEADERS64)) {
        return fail("truncated NT headers");
    }
    IMAGE_NT_HEADERS64 nt{};
    std::memcpy(&nt, bytes->data() + nt_offset, sizeof(nt));
    if (nt.Signature != IMAGE_NT_SIGNATURE ||
        nt.OptionalHeader.Magic != IMAGE_NT_OPTIONAL_HDR64_MAGIC) {
        return fail("PE is not a 64-bit image");
    }
    const std::size_t section_offset = nt_offset + sizeof(DWORD) + sizeof(IMAGE_FILE_HEADER) +
        nt.FileHeader.SizeOfOptionalHeader;
    const std::size_t section_bytes =
        static_cast<std::size_t>(nt.FileHeader.NumberOfSections) * sizeof(IMAGE_SECTION_HEADER);
    if (section_offset > bytes->size() || section_bytes > bytes->size() - section_offset) {
        return fail("truncated section table");
    }
    std::optional<IMAGE_SECTION_HEADER> text;
    std::optional<IMAGE_SECTION_HEADER> executable_code;
    for (std::size_t index = 0; index < nt.FileHeader.NumberOfSections; ++index) {
        IMAGE_SECTION_HEADER section{};
        std::memcpy(
            &section,
            bytes->data() + section_offset + index * sizeof(section),
            sizeof(section));
        if (std::memcmp(section.Name, ".text", 5) == 0) {
            text = section;
            break;
        }
        if (!executable_code &&
            (section.Characteristics & IMAGE_SCN_CNT_CODE) != 0 &&
            (section.Characteristics & IMAGE_SCN_MEM_EXECUTE) != 0) {
            executable_code = section;
        }
    }
    if (!text) text = executable_code;
    if (!text) return fail("PE has no executable code section");
    const std::size_t raw_offset = text->PointerToRawData;
    const std::size_t raw_size = text->SizeOfRawData;
    if (raw_offset > bytes->size() || raw_size > bytes->size() - raw_offset) {
        return fail("truncated .text section");
    }
    const std::string text_hash = Sha256(bytes->data() + raw_offset, raw_size);
    if (text_hash.empty()) return fail("SHA-256 provider failed");

    BuildFingerprint result;
    result.game = ToLowerAscii(std::move(game));
    result.module = path.filename().wstring();
    result.canonical_path_tail = result.module;
    result.machine = nt.FileHeader.Machine;
    result.timestamp = nt.FileHeader.TimeDateStamp;
    result.image_size = nt.OptionalHeader.SizeOfImage;
    result.text_virtual_size = text->Misc.VirtualSize;
    result.text_sha256 = text_hash;
    result.file_version = ReadFileVersion(path);
    std::ostringstream id;
    id << result.game << "-win64-" << std::uppercase << std::hex << std::setfill('0')
       << std::setw(8) << result.timestamp << '-' << std::setw(8) << result.image_size << '-'
       << text_hash.substr(0, 16);
    result.id = ToLowerAscii(id.str());
    return result;
}

BuildProfileParseResult ParseBuildProfile(
    std::string_view json,
    std::filesystem::path source) {
    BuildProfileParseResult result;
    if (json.size() > kMaximumBuildProfileBytes) {
        AddDiagnostic(result, source, {}, "profile exceeds maximum size");
        return result;
    }
    try {
        const Json document = Json::parse(json);
        nlohmann::json_schema::json_validator validator;
        validator.set_root_schema(Json::parse(generated::kBuildProfileSchema));
        SchemaErrorHandler handler;
        validator.validate(document, handler);
        for (const auto& [path, message] : handler.errors) {
            AddDiagnostic(result, source, path, message);
        }
        if (!handler.errors.empty()) return result;

        BuildProfile profile;
        profile.schema_version = document.at("schemaVersion").get<std::uint32_t>();
        profile.game = document.at("game").get<std::string>();

        for (auto iterator = document.at("symbols").begin();
             iterator != document.at("symbols").end(); ++iterator) {
            ProfileSymbol symbol;
            symbol.id = iterator.key();
            symbol.module = WideUtf8(iterator.value().at("module").get<std::string>());
            symbol.section = iterator.value().at("section").get<std::string>();
            symbol.pattern = iterator.value().at("pattern").get<std::string>();
            const auto& resolve = iterator.value().at("resolve");
            symbol.resolve.kind = resolve.at("kind") == "direct"
                ? ProfileResolveKind::Direct
                : ProfileResolveKind::RipRelative32;
            symbol.resolve.offset = resolve.value("offset", std::size_t{});
            symbol.resolve.instruction_size = resolve.value("instructionSize", std::size_t{});
            symbol.resolve.addend = resolve.value("addend", std::ptrdiff_t{});
            symbol.validators = iterator.value().at("validators").get<std::vector<std::string>>();
            symbol.required_by = iterator.value().at("requiredBy").get<std::vector<std::string>>();
            try {
                static_cast<void>(ue5mem::Pattern::Parse(symbol.pattern));
            } catch (const std::invalid_argument& exception) {
                AddDiagnostic(result, source, "/symbols/" + symbol.id + "/pattern",
                              exception.what());
            }
            if (symbol.resolve.kind == ProfileResolveKind::RipRelative32 &&
                symbol.resolve.instruction_size == 0) {
                AddDiagnostic(result, source, "/symbols/" + symbol.id + "/resolve",
                              "rip-rel32 requires instructionSize");
            }
            if (symbol.resolve.kind == ProfileResolveKind::RipRelative32 &&
                (symbol.resolve.offset > symbol.resolve.instruction_size ||
                 symbol.resolve.instruction_size - symbol.resolve.offset < sizeof(std::int32_t))) {
                AddDiagnostic(result, source, "/symbols/" + symbol.id + "/resolve",
                              "RIP displacement must fit inside the instruction");
            }
            profile.symbols.emplace(symbol.id, std::move(symbol));
        }
        for (auto iterator = document.at("features").begin();
             iterator != document.at("features").end(); ++iterator) {
            auto requirements = iterator.value().get<std::vector<std::string>>();
            for (const auto& symbol : requirements) {
                if (!profile.symbols.contains(symbol)) {
                    AddDiagnostic(result, source, "/features/" + iterator.key(),
                                  "feature references unknown symbol " + symbol);
                }
            }
            profile.features.emplace(iterator.key(), std::move(requirements));
        }
        if (document.contains("optionalFeatures")) {
            for (std::size_t index{}; index < document.at("optionalFeatures").size(); ++index) {
                const std::string feature =
                    document.at("optionalFeatures").at(index).get<std::string>();
                if (!profile.features.contains(feature)) {
                    AddDiagnostic(
                        result, source, "/optionalFeatures/" + std::to_string(index),
                        "references an unknown feature " + feature);
                    continue;
                }
                profile.optional_features.insert(feature);
            }
        }
        if (document.contains("layout")) {
            for (auto iterator = document.at("layout").begin();
                 iterator != document.at("layout").end(); ++iterator) {
                profile.layout.emplace(iterator.key(), iterator.value().get<std::int64_t>());
            }
        }
        if (document.contains("layoutCandidates")) {
            std::set<std::string> required_keys;
            for (const auto& input : document.at("layoutCandidates")) {
                ProfileLayoutCandidate candidate;
                candidate.module = WideUtf8(input.at("module").get<std::string>());
                candidate.section = input.at("section").get<std::string>();
                candidate.pattern = input.at("pattern").get<std::string>();
                static_cast<void>(ue5mem::Pattern::Parse(candidate.pattern));
                std::istringstream bytes(input.at("entry").get<std::string>());
                unsigned byte{};
                while (bytes >> std::hex >> byte) candidate.entry.push_back(static_cast<std::uint8_t>(byte));
                candidate.values = input.at("values").get<decltype(candidate.values)>();
                candidate.symbol_patterns = input.at("symbolPatterns").get<decltype(candidate.symbol_patterns)>();
                std::set<std::string> keys;
                for (const auto& [key, value] : candidate.values) keys.insert(key);
                if (profile.layout_candidates.empty()) required_keys = keys;
                else if (keys != required_keys)
                    AddDiagnostic(result, source, "/layoutCandidates", "all candidates must declare the same layout keys");
                for (const auto& [name, pattern] : candidate.symbol_patterns) {
                    static_cast<void>(ue5mem::Pattern::Parse(pattern));
                    if (!profile.symbols.contains(name))
                        AddDiagnostic(result, source, "/layoutCandidates", "unknown symbol " + name);
                }
                profile.layout_candidates.push_back(std::move(candidate));
            }
        }
        static_cast<void>(ParseFeatureStringLists(
            document, "featureLayoutValidators", profile.features, false,
            profile.feature_layout_validators, result, source));
        static_cast<void>(ParseFeatureStringLists(
            document, "featureDependencies", profile.features, true,
            profile.feature_dependencies, result, source));
        ValidateReflectionFeatureContracts(profile, result, source);
        ParseNetworkProtocol(document, profile, result, source);
        if (result.diagnostics.empty()) {
            ValidateFeatureDependencyCycles(
                profile.features, profile.feature_dependencies, result, source);
        }
        if (!result.diagnostics.empty()) return result;
        profile.source = std::move(source);
        profile.source_hash = Sha256(json.data(), json.size());
        if (profile.source_hash.empty()) {
            AddDiagnostic(result, profile.source, {}, "profile SHA-256 provider failed");
            return result;
        }
        result.profile = std::move(profile);
    } catch (const std::exception& exception) {
        AddDiagnostic(result, source, {}, exception.what());
    }
    return result;
}

BuildProfileParseResult LoadBuildProfile(const std::filesystem::path& path) {
    const auto text = ReadText(path, kMaximumBuildProfileBytes);
    if (!text) {
        BuildProfileParseResult result;
        AddDiagnostic(result, path, {}, "failed to read profile");
        return result;
    }
    return ParseBuildProfile(*text, path);
}

std::string_view BuildProfileSchemaJson() noexcept {
    return generated::kBuildProfileSchema;
}

BuildProfileCatalogSnapshot BuildProfileCatalog::Scan(
    const std::filesystem::path& directory) const {
    return ScanLayered({{directory, "bundled", 0, false}});
}

BuildProfileCatalogSnapshot BuildProfileCatalog::ScanLayered(
    std::vector<BuildProfileCatalogLayer> layers) const {
    BuildProfileCatalogSnapshot snapshot;
    std::ranges::sort(layers, [](const auto& left, const auto& right) {
        if (left.priority != right.priority) return left.priority > right.priority;
        return left.channel < right.channel;
    });
    std::set<std::string, std::less<>> games;
    for (const auto& layer : layers) {
        std::error_code error;
        if (!std::filesystem::is_directory(layer.directory, error)) {
            if (!layer.optional) {
                snapshot.diagnostics.push_back({
                    layer.directory, {}, "profile directory is unavailable"});
            }
            continue;
        }
        std::vector<std::filesystem::path> files;
        for (std::filesystem::recursive_directory_iterator iterator(
                 layer.directory, std::filesystem::directory_options::skip_permission_denied,
                 error), end;
             iterator != end; iterator.increment(error)) {
            if (error) {
                error.clear();
                continue;
            }
            if (iterator->is_regular_file(error) && iterator->path().extension() == L".json") {
                files.push_back(iterator->path());
            }
        }
        std::ranges::sort(files);
        for (const auto& file : files) {
            auto parsed = LoadBuildProfile(file);
            snapshot.diagnostics.insert(
                snapshot.diagnostics.end(),
                std::make_move_iterator(parsed.diagnostics.begin()),
                std::make_move_iterator(parsed.diagnostics.end()));
            if (!parsed.profile) continue;
            parsed.profile->source_channel = layer.channel;
            parsed.profile->source_priority = layer.priority;
            if (!games.insert(parsed.profile->game).second) {
                snapshot.diagnostics.push_back({
                    file, "/game", "profile shadowed by a higher-priority source"});
                continue;
            }
            snapshot.profiles.push_back(std::move(*parsed.profile));
        }
    }
    return snapshot;
}

}  // namespace anomaly
