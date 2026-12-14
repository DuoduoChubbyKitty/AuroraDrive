// Startup instrumentation without editing or signing the target executable.
// Default/--check only inspects files; --launch explicitly replaces this process.
#include <Security/Security.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <pwd.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <string>
#include <string_view>
#include <vector>

extern char** environ;

namespace {

struct Options final {
    std::filesystem::path executable;
    std::filesystem::path dylib;
    std::filesystem::path runtime_root;
    std::vector<std::string> arguments;
    bool launch{};
};

struct Signature final {
    std::uint64_t flags{};
    bool allow_dyld_environment{};
    bool disable_library_validation{};
    std::string cd_hash;
};

void Usage() {
    std::printf("usage: anomaly-launch --executable <Mach-O> [--dylib <path>]\n"
                "       [--runtime-root <dir>] [--check | --launch] [-- <target args...>]\n"
                "Default: file-only check. --launch uses execve; no helper or signing.\n");
}

bool Parse(int argc, char** argv, Options& options) {
    bool check = false;
    for (int index = 1; index < argc; ++index) {
        const std::string_view argument = argv[index];
        if (argument == "--") {
            while (++index < argc) options.arguments.emplace_back(argv[index]);
            break;
        }
        if (argument == "--launch") { options.launch = true; continue; }
        if (argument == "--check") { check = true; continue; }
        if (index + 1 >= argc) return false;
        if (argument == "--executable") options.executable = argv[++index];
        else if (argument == "--dylib") options.dylib = argv[++index];
        else if (argument == "--runtime-root") options.runtime_root = argv[++index];
        else return false;
    }
    return !options.executable.empty() && !(check && options.launch);
}

std::filesystem::path DefaultCorePath() {
    std::uint32_t size = 4096;
    std::string buffer(size, '\0');
    if (_NSGetExecutablePath(buffer.data(), &size) != 0) return {};
    buffer.resize(std::strlen(buffer.c_str()));
    std::error_code error;
    const auto executable = std::filesystem::canonical(buffer, error);
    return error ? std::filesystem::path{} : executable.parent_path() / "bin/Anomaly/Anomaly.Core.dylib";
}

// Only this deployment's thin arm64 ABI is supported. Inspect load commands too:
// __RESTRICT suppresses DYLD injection independently of the signing flags.
bool CheckMachO(const std::filesystem::path& path, std::uint32_t type) {
    struct stat attributes{};
    if (::stat(path.c_str(), &attributes) != 0 || !S_ISREG(attributes.st_mode) ||
        (attributes.st_mode & (S_ISUID | S_ISGID)) != 0 ||
        (attributes.st_flags & SF_RESTRICTED) != 0) {
        std::fprintf(stderr, "[x] file unavailable, set-id or SIP-restricted: %s\n", path.c_str());
        return false;
    }
    std::ifstream input(path, std::ios::binary);
    mach_header_64 header{};
    if (!input.read(reinterpret_cast<char*>(&header), sizeof(header)) ||
        header.magic != MH_MAGIC_64 || header.cputype != CPU_TYPE_ARM64 ||
        (header.cpusubtype & ~CPU_SUBTYPE_MASK) != CPU_SUBTYPE_ARM64_ALL ||
        header.filetype != type || header.sizeofcmds > 16u * 1024u * 1024u ||
        header.ncmds > header.sizeofcmds / sizeof(load_command)) {
        std::fprintf(stderr, "[x] expected thin arm64 Mach-O type %u: %s\n", type, path.c_str());
        return false;
    }
    std::vector<char> commands(header.sizeofcmds);
    if (!input.read(commands.data(), commands.size())) return false;
    std::size_t offset = 0;
    for (std::uint32_t index = 0; index < header.ncmds; ++index) {
        load_command command{};
        if (offset > commands.size() || commands.size() - offset < sizeof(command)) return false;
        std::memcpy(&command, commands.data() + offset, sizeof(command));
        if (command.cmdsize < sizeof(command) || command.cmdsize % 8 != 0 ||
            command.cmdsize > commands.size() - offset) return false;
        if (command.cmd == LC_SEGMENT_64) {
            segment_command_64 segment{};
            if (command.cmdsize < sizeof(segment)) return false;
            std::memcpy(&segment, commands.data() + offset, sizeof(segment));
            if (std::strncmp(segment.segname, "__RESTRICT", sizeof(segment.segname)) == 0) {
                std::fprintf(stderr, "[x] __RESTRICT blocks this loading route: %s\n", path.c_str());
                return false;
            }
        }
        offset += command.cmdsize;
    }
    return offset == commands.size();
}

bool ReadSignature(const std::filesystem::path& path, Signature& signature) {
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        nullptr, reinterpret_cast<const UInt8*>(path.c_str()), path.native().size(), false);
    if (url == nullptr) return false;
    SecStaticCodeRef code = nullptr;
    OSStatus status = SecStaticCodeCreateWithPath(url, kSecCSDefaultFlags, &code);
    CFRelease(url);
    if (status != errSecSuccess) return false;
    // Validate this Mach-O, not nested bundle resources (e.g. crashpad). Never
    // request revocation/network access or evaluate Gatekeeper launch policy.
    status = SecStaticCodeCheckValidity(code,
        static_cast<SecCSFlags>(kSecCSDoNotValidateResources) |
            static_cast<SecCSFlags>(kSecCSNoNetworkAccess), nullptr);
    CFDictionaryRef information = nullptr;
    if (status == errSecSuccess) {
        status = SecCodeCopySigningInformation(code, kSecCSSigningInformation, &information);
    }
    CFRelease(code);
    if (status != errSecSuccess || information == nullptr) {
        std::fprintf(stderr, "[x] signature check failed (%d): %s\n", static_cast<int>(status), path.c_str());
        return false;
    }
    auto flags = static_cast<CFNumberRef>(CFDictionaryGetValue(information, kSecCodeInfoFlags));
    std::int64_t value = 0;
    const bool valid = flags != nullptr && CFGetTypeID(flags) == CFNumberGetTypeID() &&
        CFNumberGetValue(flags, kCFNumberSInt64Type, &value);
    signature.flags = static_cast<std::uint64_t>(value);
    auto entitlements = static_cast<CFDictionaryRef>(
        CFDictionaryGetValue(information, kSecCodeInfoEntitlementsDict));
    if (entitlements != nullptr && CFGetTypeID(entitlements) == CFDictionaryGetTypeID()) {
        signature.allow_dyld_environment = CFDictionaryGetValue(entitlements,
            CFSTR("com.apple.security.cs.allow-dyld-environment-variables")) == kCFBooleanTrue;
        signature.disable_library_validation = CFDictionaryGetValue(entitlements,
            CFSTR("com.apple.security.cs.disable-library-validation")) == kCFBooleanTrue;
    }
    auto hash = static_cast<CFDataRef>(CFDictionaryGetValue(information, kSecCodeInfoUnique));
    if (hash != nullptr && CFGetTypeID(hash) == CFDataGetTypeID()) {
        const auto* bytes = CFDataGetBytePtr(hash);
        for (CFIndex index = 0; index < CFDataGetLength(hash); ++index) {
            char hex[3]{};
            std::snprintf(hex, sizeof(hex), "%02x", bytes[index]);
            signature.cd_hash += hex;
        }
    }
    CFRelease(information);
    std::printf("%s: signature-flags=0x%llx CDHash=%s\n", path.c_str(),
        static_cast<unsigned long long>(signature.flags), signature.cd_hash.c_str());
    return valid && !signature.cd_hash.empty();
}

bool AllowsInsertion(const Signature& signature) {
    if ((signature.flags & kSecCodeSignatureRestrict) != 0) return false;
    const bool hardened = (signature.flags & kSecCodeSignatureRuntime) != 0;
    if (hardened && !signature.allow_dyld_environment) return false;
    if ((hardened || (signature.flags & kSecCodeSignatureLibraryValidation) != 0) &&
        !signature.disable_library_validation) return false;
    return true;
}

bool NeedsFolderGrant(std::filesystem::path path) {
    const passwd* user = ::getpwuid(::getuid());
    if (user == nullptr) return true;
    const std::filesystem::path home_directory(user->pw_dir);
    // Use file identity so symlinks and case-insensitive paths cannot hide the
    // Desktop build tree. Runtime files belong in Library/Application Support.
    while (path.has_relative_path()) {
        for (const char* folder : {"Desktop", "Documents", "Downloads"}) {
            std::error_code error;
            if (std::filesystem::equivalent(path, home_directory / folder, error)) return true;
        }
        path = path.parent_path();
    }
    return false;
}

}  // namespace

int main(int argc, char** argv) {
    if (argc == 2 && (std::strcmp(argv[1], "--help") == 0 || std::strcmp(argv[1], "-h") == 0)) {
        Usage();
        return 0;
    }
    Options options;
    if (!Parse(argc, argv, options)) { Usage(); return 2; }
    std::error_code error;
    options.executable = std::filesystem::canonical(options.executable, error);
    if (error || ::access(options.executable.c_str(), X_OK) != 0) return 3;
    if (options.dylib.empty()) options.dylib = DefaultCorePath();
    options.dylib = std::filesystem::canonical(options.dylib, error);
    if (error || options.dylib.native().find(':') != std::string::npos) return 3;
    if (options.runtime_root.empty()) options.runtime_root = options.dylib.parent_path();
    options.runtime_root = std::filesystem::canonical(options.runtime_root, error);
    if (error || !std::filesystem::is_directory(options.runtime_root, error) || error) return 3;

    if (!CheckMachO(options.executable, MH_EXECUTE) || !CheckMachO(options.dylib, MH_DYLIB)) return 4;
    Signature target;
    Signature library;
    if (!ReadSignature(options.executable, target) || !ReadSignature(options.dylib, library)) return 4;
    if (!AllowsInsertion(target)) {
        std::fprintf(stderr, "[x] target restricts DYLD or library validation; refusing to launch\n");
        return 4;
    }
    if (NeedsFolderGrant(options.dylib) || NeedsFolderGrant(options.runtime_root)) {
        std::fprintf(stderr, "[x] runtime is in Desktop/Documents/Downloads; stage it in\n"
                             "    Library/Application Support and pass --dylib/--runtime-root\n");
        return 4;
    }
    std::printf("DYLD_INSERT_LIBRARIES=%s\nAURORA_AUTOSTART=1\nAURORA_RUNTIME_ROOT=%s\n"
                "AURORA_AUTOSTART_TARGET=%s\n",
        options.dylib.c_str(), options.runtime_root.c_str(), options.executable.c_str());
    if (!options.launch) {
        std::printf("[ok] static preflight passed; no process started. Loading/TCC remain untested.\n");
        return 0;
    }
    if (::getuid() == 0 || ::geteuid() != ::getuid()) {
        std::fprintf(stderr, "[x] launch as the ordinary research user, without sudo\n");
        return 5;
    }

    // No shell or /usr/bin/env between us and dyld: a restricted intermediary
    // could strip DYLD_*. Do not carry unrelated inherited loader overrides.
    std::vector<std::string> environment;
    for (char** entry = environ; *entry != nullptr; ++entry) {
        const std::string_view value(*entry);
        if (value.starts_with("DYLD_") || value.starts_with("AURORA_AUTOSTART=") ||
            value.starts_with("AURORA_RUNTIME_ROOT=") || value.starts_with("AURORA_AUTOSTART_TARGET=")) continue;
        environment.emplace_back(value);
    }
    environment.emplace_back("DYLD_INSERT_LIBRARIES=" + options.dylib.string());
    environment.emplace_back("AURORA_AUTOSTART=1");
    environment.emplace_back("AURORA_RUNTIME_ROOT=" + options.runtime_root.string());
    environment.emplace_back("AURORA_AUTOSTART_TARGET=" + options.executable.string());
    std::vector<char*> envp;
    for (auto& value : environment) envp.push_back(value.data());
    envp.push_back(nullptr);
    options.arguments.insert(options.arguments.begin(), options.executable.string());
    std::vector<char*> target_argv;
    for (auto& value : options.arguments) target_argv.push_back(value.data());
    target_argv.push_back(nullptr);
    if (::chdir(options.executable.parent_path().c_str()) == 0) {
        std::fflush(stdout);
        ::execve(options.executable.c_str(), target_argv.data(), envp.data());
    }
    std::fprintf(stderr, "[x] launch failed: %s\n", std::strerror(errno));
    return 5;
}
