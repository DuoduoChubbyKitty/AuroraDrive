#include "anomaly/plugin_native_dependency.hpp"

// 需要进程标识、模块枚举与 UTF-8 转换。模块枚举的 macOS 等价物在
// src/platform/macos/module.hpp（只操作当前进程，禁止 task_for_pid）。
#include "anomaly/win32_compat.hpp"

#if defined(_WIN32)
#include <Psapi.h>
#endif

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <cwctype>
#include <fstream>
#include <limits>
#include <optional>
#include <string>
#include <unordered_set>
#include <utility>
#include <vector>

namespace anomaly {

#if defined(_WIN32)

namespace {


constexpr std::size_t kMaximumImageBytes = 256U * 1024U * 1024U;
constexpr std::size_t kMaximumImportDescriptors = 4096U;
constexpr std::size_t kMaximumImportNameBytes = 512U;
constexpr std::size_t kMaximumSections = 96U;

struct PeImage {
    std::vector<std::uint8_t> bytes;
    DWORD size_of_headers{};
    std::array<IMAGE_DATA_DIRECTORY, IMAGE_NUMBEROF_DIRECTORY_ENTRIES> directories{};
    std::vector<IMAGE_SECTION_HEADER> sections;

    template <typename T>
    [[nodiscard]] bool Read(std::size_t offset, T& value) const noexcept {
        if (offset > bytes.size() || sizeof(T) > bytes.size() - offset) return false;
        std::memcpy(&value, bytes.data() + offset, sizeof(T));
        return true;
    }

    [[nodiscard]] std::optional<std::size_t> OffsetFromRva(DWORD rva) const noexcept {
        if (rva < size_of_headers && rva < bytes.size()) {
            return static_cast<std::size_t>(rva);
        }
        for (const IMAGE_SECTION_HEADER& section : sections) {
            const std::uint64_t start = section.VirtualAddress;
            const std::uint64_t size = (std::max)(
                static_cast<std::uint64_t>(section.Misc.VirtualSize),
                static_cast<std::uint64_t>(section.SizeOfRawData));
            const std::uint64_t value = rva;
            if (size == 0 || value < start || value - start >= size) continue;
            const std::uint64_t offset =
                static_cast<std::uint64_t>(section.PointerToRawData) + value - start;
            if (offset >= bytes.size()) return std::nullopt;
            return static_cast<std::size_t>(offset);
        }
        return std::nullopt;
    }

    [[nodiscard]] std::optional<std::string> AsciiAtRva(DWORD rva) const {
        const auto offset = OffsetFromRva(rva);
        if (!offset) return std::nullopt;
        const std::size_t available = bytes.size() - *offset;
        const std::size_t length = (std::min)(available, kMaximumImportNameBytes);
        const auto* first = reinterpret_cast<const char*>(bytes.data() + *offset);
        const auto* terminator = static_cast<const char*>(
            std::memchr(first, '\0', length));
        if (terminator == nullptr || terminator == first) return std::nullopt;
        return std::string(first, terminator);
    }
};

struct LoadedModule {
    std::wstring name;
    std::filesystem::path path;
};

[[nodiscard]] bool EqualInsensitive(
    std::wstring_view left, std::wstring_view right) noexcept {
    return left.size() == right.size() &&
        std::equal(left.begin(), left.end(), right.begin(), [](wchar_t a, wchar_t b) {
            return std::towlower(a) == std::towlower(b);
        });
}

[[nodiscard]] std::wstring Lowercase(std::wstring value) {
    std::ranges::transform(value, value.begin(), [](wchar_t character) {
        return static_cast<wchar_t>(std::towlower(character));
    });
    return value;
}

[[nodiscard]] bool HasPrefix(std::wstring_view value, std::wstring_view prefix) noexcept {
    return value.size() >= prefix.size() &&
        EqualInsensitive(value.substr(0, prefix.size()), prefix);
}

[[nodiscard]] std::filesystem::path NormalizedPath(const std::filesystem::path& path) {
    std::error_code error;
    std::filesystem::path normalized = std::filesystem::absolute(path, error);
    if (error) return path.lexically_normal();
    const std::filesystem::path canonical =
        std::filesystem::weakly_canonical(normalized, error);
    return error ? normalized.lexically_normal() : canonical;
}

[[nodiscard]] bool SamePath(
    const std::filesystem::path& left,
    const std::filesystem::path& right) {
    return EqualInsensitive(NormalizedPath(left).wstring(), NormalizedPath(right).wstring());
}

[[nodiscard]] bool IsRegularFile(const std::filesystem::path& path) noexcept {
    std::error_code error;
    return std::filesystem::is_regular_file(path, error) && !error;
}

[[nodiscard]] std::optional<PeImage> ReadPeImage(
    const std::filesystem::path& path,
    std::string& failure) {
    std::ifstream input(path, std::ios::binary | std::ios::ate);
    if (!input) {
        failure = "image could not be opened";
        return std::nullopt;
    }
    const std::streamoff length = input.tellg();
    if (length <= 0 || static_cast<std::uint64_t>(length) > kMaximumImageBytes) {
        failure = "image size is invalid or exceeds the preflight limit";
        return std::nullopt;
    }

    PeImage image;
    image.bytes.resize(static_cast<std::size_t>(length));
    input.seekg(0, std::ios::beg);
    if (!input.read(
            reinterpret_cast<char*>(image.bytes.data()),
            static_cast<std::streamsize>(image.bytes.size()))) {
        failure = "image could not be read";
        return std::nullopt;
    }

    IMAGE_DOS_HEADER dos{};
    if (!image.Read(0, dos) || dos.e_magic != IMAGE_DOS_SIGNATURE || dos.e_lfanew <= 0) {
        failure = "image is missing a valid DOS header";
        return std::nullopt;
    }
    const std::size_t nt_offset = static_cast<std::size_t>(dos.e_lfanew);
    DWORD signature{};
    IMAGE_FILE_HEADER file_header{};
    if (!image.Read(nt_offset, signature) || signature != IMAGE_NT_SIGNATURE ||
        !image.Read(nt_offset + sizeof(signature), file_header)) {
        failure = "image is missing a valid NT header";
        return std::nullopt;
    }
    if (file_header.Machine != IMAGE_FILE_MACHINE_AMD64 ||
        file_header.NumberOfSections == 0 || file_header.NumberOfSections > kMaximumSections ||
        file_header.SizeOfOptionalHeader < sizeof(IMAGE_OPTIONAL_HEADER64)) {
        failure = "image is not a supported x64 PE image";
        return std::nullopt;
    }
    const std::size_t optional_offset = nt_offset + sizeof(signature) + sizeof(file_header);
    IMAGE_OPTIONAL_HEADER64 optional_header{};
    if (!image.Read(optional_offset, optional_header) ||
        optional_header.Magic != IMAGE_NT_OPTIONAL_HDR64_MAGIC) {
        failure = "image is not a PE32+ image";
        return std::nullopt;
    }
    image.size_of_headers = optional_header.SizeOfHeaders;
    const DWORD directory_count = (std::min)(
        optional_header.NumberOfRvaAndSizes,
        static_cast<DWORD>(image.directories.size()));
    for (DWORD index = 0; index < directory_count; ++index) {
        image.directories[index] = optional_header.DataDirectory[index];
    }

    const std::size_t sections_offset = optional_offset + file_header.SizeOfOptionalHeader;
    image.sections.resize(file_header.NumberOfSections);
    for (std::size_t index = 0; index < image.sections.size(); ++index) {
        if (!image.Read(
                sections_offset + index * sizeof(IMAGE_SECTION_HEADER), image.sections[index])) {
            failure = "image section table is truncated";
            return std::nullopt;
        }
    }
    return image;
}

[[nodiscard]] bool IsEmpty(const IMAGE_IMPORT_DESCRIPTOR& descriptor) noexcept {
    return descriptor.OriginalFirstThunk == 0 && descriptor.TimeDateStamp == 0 &&
        descriptor.ForwarderChain == 0 && descriptor.Name == 0 && descriptor.FirstThunk == 0;
}

template <typename Descriptor, typename IsTerminator, typename NameRva>
[[nodiscard]] bool CollectImports(
    const PeImage& image,
    DWORD directory_index,
    IsTerminator&& is_terminator,
    NameRva&& name_rva,
    std::vector<std::string>& imports,
    std::string& failure) {
    if (directory_index >= image.directories.size()) return true;
    const IMAGE_DATA_DIRECTORY& directory = image.directories[directory_index];
    if (directory.VirtualAddress == 0 && directory.Size == 0) return true;
    if (directory.VirtualAddress == 0 || directory.Size < sizeof(Descriptor)) {
        failure = "PE import directory is malformed";
        return false;
    }
    const std::size_t descriptor_count = (std::min)(
        static_cast<std::size_t>(directory.Size / sizeof(Descriptor)),
        kMaximumImportDescriptors);
    if (descriptor_count == 0) {
        failure = "PE import directory is empty";
        return false;
    }
    for (std::size_t index = 0; index < descriptor_count; ++index) {
        const std::uint64_t rva = static_cast<std::uint64_t>(directory.VirtualAddress) +
            index * sizeof(Descriptor);
        if (rva > (std::numeric_limits<DWORD>::max)()) {
            failure = "PE import descriptor address overflows";
            return false;
        }
        const auto offset = image.OffsetFromRva(static_cast<DWORD>(rva));
        Descriptor descriptor{};
        if (!offset || !image.Read(*offset, descriptor)) {
            failure = "PE import descriptor is truncated";
            return false;
        }
        if (is_terminator(descriptor)) return true;
        const auto name_rva_value = name_rva(descriptor);
        if (!name_rva_value) return false;
        const auto import_name = image.AsciiAtRva(*name_rva_value);
        if (!import_name) {
            failure = "PE import module name is invalid";
            return false;
        }
        imports.push_back(*import_name);
    }
    failure = "PE import directory has no terminator";
    return false;
}

[[nodiscard]] bool ReadImports(
    const PeImage& image,
    std::vector<std::string>& imports,
    PluginNativeDependencyDiagnosticCode& code,
    std::string& failure) {
    if (!CollectImports<IMAGE_IMPORT_DESCRIPTOR>(
            image,
            IMAGE_DIRECTORY_ENTRY_IMPORT,
            [](const IMAGE_IMPORT_DESCRIPTOR& descriptor) { return IsEmpty(descriptor); },
            [](const IMAGE_IMPORT_DESCRIPTOR& descriptor) {
                return std::optional<DWORD>(descriptor.Name);
            },
            imports,
            failure)) {
        code = PluginNativeDependencyDiagnosticCode::InvalidPe;
        return false;
    }
    if (!CollectImports<IMAGE_DELAYLOAD_DESCRIPTOR>(
            image,
            IMAGE_DIRECTORY_ENTRY_DELAY_IMPORT,
            [&](const IMAGE_DELAYLOAD_DESCRIPTOR& descriptor) {
                return descriptor.DllNameRVA == 0;
            },
            [&](const IMAGE_DELAYLOAD_DESCRIPTOR& descriptor) {
                if ((descriptor.Attributes.AllAttributes & 1U) == 0U) {
                    failure = "delay-load import does not use RVAs";
                    return std::optional<DWORD>{};
                }
                return std::optional<DWORD>(descriptor.DllNameRVA);
            },
            imports,
            failure)) {
        code = failure == "delay-load import does not use RVAs"
            ? PluginNativeDependencyDiagnosticCode::UnsupportedDelayImport
            : PluginNativeDependencyDiagnosticCode::InvalidPe;
        return false;
    }
    return true;
}

[[nodiscard]] std::optional<std::wstring> NormalizeImportName(std::string_view value) {
    if (value.empty() || value.size() > MAX_PATH) return std::nullopt;
    for (const unsigned char character : value) {
        if (character < 0x21U || character > 0x7eU || character == '/' ||
            character == '\\' || character == ':') {
            return std::nullopt;
        }
    }
    const int length = MultiByteToWideChar(
        CP_UTF8, MB_ERR_INVALID_CHARS, value.data(), static_cast<int>(value.size()),
        nullptr, 0);
    if (length <= 0) return std::nullopt;
    std::wstring result(static_cast<std::size_t>(length), L'\0');
    if (MultiByteToWideChar(
            CP_UTF8, MB_ERR_INVALID_CHARS, value.data(), static_cast<int>(value.size()),
            result.data(), length) != length ||
        result == L"." || result == L"..") {
        return std::nullopt;
    }
    return Lowercase(std::move(result));
}

[[nodiscard]] bool IsApiSetModule(std::wstring_view module_name) noexcept {
    return HasPrefix(module_name, L"api-ms-win-") ||
        HasPrefix(module_name, L"ext-ms-win-");
}

[[nodiscard]] bool IsCrtModule(std::wstring_view module_name) noexcept {
    return HasPrefix(module_name, L"vcruntime") || HasPrefix(module_name, L"msvcp") ||
        HasPrefix(module_name, L"ucrtbase") || HasPrefix(module_name, L"concrt") ||
        HasPrefix(module_name, L"vcomp") || HasPrefix(module_name, L"mfc") ||
        HasPrefix(module_name, L"mfcm");
}

[[nodiscard]] std::filesystem::path SystemDirectory() {
    std::array<wchar_t, 32768> buffer{};
    const UINT length = GetSystemDirectoryW(
        buffer.data(), static_cast<UINT>(buffer.size()));
    if (length == 0 || length >= buffer.size()) return {};
    return std::filesystem::path(std::wstring(buffer.data(), length));
}

[[nodiscard]] bool IsSystemModule(
    const std::filesystem::path& system_directory,
    std::wstring_view module_name) {
    if (system_directory.empty()) return false;
    const std::filesystem::path candidate =
        system_directory / std::wstring(module_name);
    const DWORD attributes = GetFileAttributesW(candidate.c_str());
    return attributes != INVALID_FILE_ATTRIBUTES &&
        (attributes & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

[[nodiscard]] std::optional<std::vector<LoadedModule>> LoadedModules() {
    std::vector<HMODULE> handles(256);
    DWORD required{};
    for (;;) {
        if (K32EnumProcessModules(
                GetCurrentProcess(), handles.data(),
                static_cast<DWORD>(handles.size() * sizeof(HMODULE)), &required) == FALSE) {
            return std::nullopt;
        }
        if (required <= handles.size() * sizeof(HMODULE)) {
            handles.resize(required / sizeof(HMODULE));
            break;
        }
        handles.resize(required / sizeof(HMODULE) + 16U);
    }

    std::vector<LoadedModule> result;
    result.reserve(handles.size());
    for (const HMODULE handle : handles) {
        std::array<wchar_t, 32768> path{};
        const DWORD length = K32GetModuleFileNameExW(
            GetCurrentProcess(), handle, path.data(), static_cast<DWORD>(path.size()));
        if (length == 0 || length >= path.size()) continue;
        const std::filesystem::path module_path(std::wstring(path.data(), length));
        const std::wstring name = module_path.filename().wstring();
        if (!name.empty()) result.push_back({Lowercase(name), module_path});
    }
    return result;
}

class DependencyPreflight final {
public:
    explicit DependencyPreflight(const std::filesystem::path& entry)
        : system_directory_(SystemDirectory()) {
        if (system_directory_.empty()) {
            Add(
                PluginNativeDependencyDiagnosticCode::InternalFailure,
                entry,
                entry.filename().wstring(),
                {},
                {},
                "Windows system directory is unavailable for dependency preflight");
            return;
        }
        const auto modules = LoadedModules();
        if (!modules) {
            Add(
                PluginNativeDependencyDiagnosticCode::InternalFailure,
                entry,
                entry.filename().wstring(),
                {},
                {},
                "loaded module inventory is unavailable for dependency preflight");
            return;
        }
        loaded_modules_ = *modules;
        Visit(entry);
    }

    [[nodiscard]] PluginNativeDependencyPreflightResult TakeResult() && {
        return std::move(result_);
    }

private:
    [[nodiscard]] const LoadedModule* FindLoaded(std::wstring_view module_name) const noexcept {
        const auto found = std::ranges::find_if(loaded_modules_, [&](const LoadedModule& module) {
            return EqualInsensitive(module.name, module_name);
        });
        return found == loaded_modules_.end() ? nullptr : &*found;
    }

    void Add(
        PluginNativeDependencyDiagnosticCode code,
        const std::filesystem::path& requester,
        std::wstring module_name,
        std::filesystem::path expected_path,
        std::filesystem::path loaded_path,
        std::string message) {
        if (!result_.diagnostics.empty()) return;
        result_.diagnostics.push_back({
            code,
            requester,
            std::move(module_name),
            std::move(expected_path),
            std::move(loaded_path),
            std::move(message)});
    }

    void Visit(const std::filesystem::path& image_path) {
        if (!result_.Ok()) return;
        const std::wstring image_name = Lowercase(image_path.filename().wstring());
        if (image_name.empty() || !visited_modules_.insert(image_name).second) return;

        std::string failure;
        const auto image = ReadPeImage(image_path, failure);
        if (!image) {
            Add(
                PluginNativeDependencyDiagnosticCode::InvalidPe,
                image_path,
                image_name,
                {},
                {},
                std::move(failure));
            return;
        }

        std::vector<std::string> imports;
        PluginNativeDependencyDiagnosticCode import_code{};
        if (!ReadImports(*image, imports, import_code, failure)) {
            Add(import_code, image_path, image_name, {}, {}, std::move(failure));
            return;
        }

        for (const std::string& import : imports) {
            const auto module_name = NormalizeImportName(import);
            if (!module_name) {
                Add(
                    PluginNativeDependencyDiagnosticCode::InvalidImportName,
                    image_path,
                    {},
                    {},
                    {},
                    "PE import module name is not a plain DLL file name");
                return;
            }
            if (IsApiSetModule(*module_name)) continue;

            const std::filesystem::path private_candidate =
                image_path.parent_path() / *module_name;
            const bool has_private_candidate = IsRegularFile(private_candidate);
            const bool is_system_module = IsSystemModule(system_directory_, *module_name);
            if (has_private_candidate && is_system_module) {
                Add(
                    PluginNativeDependencyDiagnosticCode::PrivateSystemModule,
                    image_path,
                    *module_name,
                    private_candidate,
                    {},
                    "plugin packages must not override a Windows system DLL");
                return;
            }
            if (IsCrtModule(*module_name)) {
                if (has_private_candidate) {
                    Add(
                        PluginNativeDependencyDiagnosticCode::PrivateCrtModule,
                        image_path,
                        *module_name,
                        private_candidate,
                        {},
                        "plugin packages must not provide a private CRT DLL");
                    return;
                }
                if (!is_system_module) {
                    Add(
                        PluginNativeDependencyDiagnosticCode::CrtRuntimeUnavailable,
                        image_path,
                        *module_name,
                        {},
                        {},
                        "the required CRT DLL is not available from the Windows system directory");
                    return;
                }
                continue;
            }

            if (has_private_candidate) {
                if (const LoadedModule* loaded = FindLoaded(*module_name);
                    loaded != nullptr && !SamePath(loaded->path, private_candidate)) {
                    Add(
                        PluginNativeDependencyDiagnosticCode::ModuleNameConflict,
                        image_path,
                        *module_name,
                        private_candidate,
                        loaded->path,
                        "a different module with this private DLL name is already loaded");
                    return;
                }
                Visit(private_candidate);
                if (!result_.Ok()) return;
                continue;
            }

            if (is_system_module) continue;
            if (const LoadedModule* loaded = FindLoaded(*module_name); loaded != nullptr) {
                Add(
                    PluginNativeDependencyDiagnosticCode::ModuleNameConflict,
                    image_path,
                    *module_name,
                    {},
                    loaded->path,
                    "the import has no package-private copy and would bind an existing module");
                return;
            }
            Add(
                PluginNativeDependencyDiagnosticCode::MissingPrivateImport,
                image_path,
                *module_name,
                private_candidate,
                {},
                "the import is neither a Windows system module nor a sibling private DLL");
            return;
        }
    }

    std::filesystem::path system_directory_;
    std::vector<LoadedModule> loaded_modules_;
    std::unordered_set<std::wstring> visited_modules_;
    PluginNativeDependencyPreflightResult result_;
};

}  // namespace

#else  // !_WIN32

// macOS 没有 PE 导入表：插件是 .dylib，依赖记录在 Mach-O 的 LC_LOAD_DYLIB /
// LC_LOAD_WEAK_DYLIB / LC_REEXPORT_DYLIB 命令里。因此这里按同一份公开合同
// 实现 Mach-O 版本：读 load commands，收集非系统路径的依赖，并检查它们是否与
// 请求方一同放在包目录里。
//
// 为什么不做"仿真 PE"：Anomaly 的插件在 macOS 上重新编译为 dylib，PE 解析器对
// 新构建的产物没有任何意义；强行保留只会给出一条永远通过或永远失败的假检查。
namespace {

constexpr std::size_t kMaximumLoadCommands = 4096U;
constexpr std::size_t kMaximumDependencyNameBytes = 1024U;

// Mach-O 在 Apple Silicon 与 Intel 的 macOS 上都是小端（MH_MAGIC_64 的字节序列为
// CF FA ED FE）。load command 里的标量字段同样是小端，必须按小端解码，否则
// ncmds 会被读成 0x11000000 之类的巨值，解析直接失败。
[[nodiscard]] std::uint32_t ReadLittleEndian32(const unsigned char* bytes) noexcept {
    return static_cast<std::uint32_t>(bytes[0]) |
        (static_cast<std::uint32_t>(bytes[1]) << 8) |
        (static_cast<std::uint32_t>(bytes[2]) << 16) |
        (static_cast<std::uint32_t>(bytes[3]) << 24);
}

[[nodiscard]] bool IsSystemDylib(const std::string& path) noexcept {
    // /usr/lib 与 /System/Library 是系统自带库；其余路径视为插件私有依赖。
    return path.starts_with("/usr/lib/") || path.starts_with("/System/Library/");
}

[[nodiscard]] std::optional<std::vector<std::string>> ReadDylibDependencies(
    const std::filesystem::path& image_path) {
    std::ifstream stream(image_path, std::ios::binary);
    if (!stream) return std::nullopt;
    std::array<unsigned char, 32> header{};
    stream.read(reinterpret_cast<char*>(header.data()), static_cast<std::streamsize>(header.size()));
    if (stream.gcount() != static_cast<std::streamsize>(header.size())) return std::nullopt;
    // MH_MAGIC_64 = 0xFEEDFACF，在文件里按小端排列为 CF FA ED FE。
    // 只支持 64 位小端镜像：macOS 早就不再产出 32 位插件，也不存在大端插件。
    constexpr std::uint32_t kMachMagic64 = 0xFEEDFACFu;
    const std::uint32_t magic = ReadLittleEndian32(header.data());
    if (magic != kMachMagic64) return std::nullopt;
    const std::uint32_t ncmds = ReadLittleEndian32(header.data() + 16);
    const std::uint32_t sizeofcmds = ReadLittleEndian32(header.data() + 20);
    if (ncmds == 0 || ncmds > kMaximumLoadCommands || sizeofcmds > 64U * 1024U * 1024U) {
        return std::nullopt;
    }
    std::vector<unsigned char> commands(sizeofcmds);
    stream.read(reinterpret_cast<char*>(commands.data()), static_cast<std::streamsize>(sizeofcmds));
    if (stream.gcount() != static_cast<std::streamsize>(sizeofcmds)) return std::nullopt;

    constexpr std::uint32_t kLoadDylib = 0xCu;
    constexpr std::uint32_t kLoadWeakDylib = 0x80000018u;
    constexpr std::uint32_t kReexportDylib = 0x8000001Fu;
    std::vector<std::string> dependencies;
    std::size_t offset = 0;
    for (std::uint32_t index = 0; index < ncmds && offset + 8 <= commands.size(); ++index) {
        const std::uint32_t command = ReadLittleEndian32(commands.data() + offset);
        const std::uint32_t size = ReadLittleEndian32(commands.data() + offset + 4);
        if (size < 8 || offset + size > commands.size()) return std::nullopt;
        if (command == kLoadDylib || command == kLoadWeakDylib || command == kReexportDylib) {
            // dylib_command：cmd(4) + cmdsize(4) + name_offset(4) + timestamp(4) + ...
            if (size < 24) return std::nullopt;
            const std::uint32_t name_offset = ReadLittleEndian32(commands.data() + offset + 8);
            if (name_offset >= size) return std::nullopt;
            const char* name = reinterpret_cast<const char*>(commands.data() + offset + name_offset);
            const std::size_t available = size - name_offset;
            const std::size_t length = strnlen(name, available);
            if (length == 0 || length >= available || length > kMaximumDependencyNameBytes) {
                return std::nullopt;
            }
            dependencies.emplace_back(name, length);
        }
        offset += size;
    }
    return dependencies;
}

}  // namespace

#endif  // _WIN32

std::string_view PluginNativeDependencyDiagnosticCodeName(
    PluginNativeDependencyDiagnosticCode code) noexcept {
    switch (code) {
        case PluginNativeDependencyDiagnosticCode::InvalidPe: return "invalid-pe";
        case PluginNativeDependencyDiagnosticCode::InvalidImportName:
            return "invalid-import-name";
        case PluginNativeDependencyDiagnosticCode::UnsupportedDelayImport:
            return "unsupported-delay-import";
        case PluginNativeDependencyDiagnosticCode::PrivateCrtModule:
            return "private-crt-module";
        case PluginNativeDependencyDiagnosticCode::PrivateSystemModule:
            return "private-system-module";
        case PluginNativeDependencyDiagnosticCode::CrtRuntimeUnavailable:
            return "crt-runtime-unavailable";
        case PluginNativeDependencyDiagnosticCode::MissingPrivateImport:
            return "missing-private-import";
        case PluginNativeDependencyDiagnosticCode::ModuleNameConflict:
            return "module-name-conflict";
        case PluginNativeDependencyDiagnosticCode::InternalFailure: return "internal-failure";
    }
    return "unknown";
}

#if defined(_WIN32)
PluginNativeDependencyPreflightResult PreflightPluginNativeDependencies(
    const std::filesystem::path& entry_file) noexcept {
    try {
        return DependencyPreflight(entry_file).TakeResult();
    } catch (...) {
        PluginNativeDependencyPreflightResult result;
        result.diagnostics.push_back({
            PluginNativeDependencyDiagnosticCode::InternalFailure,
            entry_file,
            entry_file.filename().wstring(),
            {},
            {},
            "native dependency preflight failed unexpectedly"});
        return result;
    }
}

#else  // !_WIN32

PluginNativeDependencyPreflightResult PreflightPluginNativeDependencies(
    const std::filesystem::path& entry_file) noexcept {
    try {
        const auto dependencies = ReadDylibDependencies(entry_file);
        if (!dependencies) {
            PluginNativeDependencyPreflightResult result;
            result.diagnostics.push_back({
                PluginNativeDependencyDiagnosticCode::InvalidPe,
                entry_file,
                entry_file.filename().wstring(),
                {},
                {},
                "plugin image could not be parsed as a Mach-O dylib"});
            return result;
        }
        // 与 Windows 版同一条合同：包内私有依赖必须与该 dylib 同目录。
        // 系统库（/usr/lib、/System/Library）由系统保证存在，不参与检查。
        PluginNativeDependencyPreflightResult result;
        const std::filesystem::path package_root = entry_file.parent_path();
        for (const auto& dependency : *dependencies) {
            if (IsSystemDylib(dependency)) continue;
            const std::filesystem::path expected = package_root / std::filesystem::path(dependency).filename();
            std::error_code error;
            if (std::filesystem::exists(expected, error)) continue;
            result.diagnostics.push_back({
                PluginNativeDependencyDiagnosticCode::MissingPrivateImport,
                entry_file,
                std::wstring(dependency.begin(), dependency.end()),
                expected,
                {},
                "private dylib dependency is missing from the package"});
        }
        return result;
    } catch (...) {
        PluginNativeDependencyPreflightResult result;
        result.diagnostics.push_back({
            PluginNativeDependencyDiagnosticCode::InternalFailure,
            entry_file,
            entry_file.filename().wstring(),
            {},
            {},
            "native dependency preflight failed unexpectedly"});
        return result;
    }
}

#endif  // _WIN32

}  // namespace anomaly
