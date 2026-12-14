#include "registry.hpp"

#include "file.hpp"

#include <nlohmann/json.hpp>

#include <algorithm>
#include <cctype>
#include <string_view>
#include <utility>

namespace anomaly::platform::macos {
namespace {

// 配置文件很小，限定上限避免误指向大文件时把整个文件读进内存。
constexpr std::uint64_t kMaximumConfigurationBytes = 256U * 1024U;

std::string Fold(std::string_view value) {
    std::string folded(value);
    std::ranges::transform(folded, folded.begin(), [](const unsigned char character) {
        return static_cast<char>(std::tolower(character));
    });
    return folded;
}

// 注册表字符串值可能省略，JSON 里用空串表示"没有这个值"，读取方据此返回 nullopt。
std::optional<std::string> OptionalString(const nlohmann::json& object, const char* key) {
    if (!object.is_object() || !object.contains(key)) return std::nullopt;
    const auto& value = object.at(key);
    if (!value.is_string()) return std::nullopt;
    std::string text = value.get<std::string>();
    if (text.empty()) return std::nullopt;
    return text;
}

}  // namespace

RegistryConfig RegistryConfig::Load(const std::filesystem::path& path) {
    RegistryConfig config;
    std::error_code exists_error;
    if (!std::filesystem::is_regular_file(path, exists_error)) {
        // 缺配置文件是正常情况：launcher 会继续尝试环境变量、默认安装目录等来源。
        config.diagnostic_ = "registry configuration '" + path.string() + "' does not exist";
        return config;
    }
    try {
        if (std::filesystem::file_size(path, exists_error) > kMaximumConfigurationBytes) {
            config.diagnostic_ = "registry configuration '" + path.string() + "' exceeds the size limit";
            return config;
        }
        const auto bytes = File::ReadAllBytes(path);
        return Parse(std::string(bytes.begin(), bytes.end()));
    } catch (const std::exception& error) {
        config.diagnostic_ = "registry configuration '" + path.string() + "' could not be read: " +
            error.what();
        return config;
    }
}

RegistryConfig RegistryConfig::Parse(const std::string& json_text) {
    RegistryConfig config;
    nlohmann::json document;
    try {
        document = nlohmann::json::parse(json_text, nullptr, true, true);
    } catch (const std::exception& error) {
        config.diagnostic_ = std::string("registry configuration is not valid JSON: ") + error.what();
        return config;
    }
    if (!document.is_object()) {
        config.diagnostic_ = "registry configuration root must be a JSON object";
        return config;
    }

    if (document.contains("appPaths") && document.at("appPaths").is_object()) {
        for (const auto& [name, entry] : document.at("appPaths").items()) {
            if (!entry.is_object()) continue;
            AppPath app_path;
            if (const auto executable = OptionalString(entry, "executable")) {
                app_path.executable = *executable;
            }
            if (const auto root = OptionalString(entry, "path")) {
                app_path.root = *root;
            }
            // 两个值都缺失时没有可用信息，跳过而不是留一条空记录。
            if (app_path.executable.empty() && app_path.root.empty()) continue;
            config.app_paths_.emplace_back(name, std::move(app_path));
        }
    }

    if (document.contains("uninstallEntries") && document.at("uninstallEntries").is_array()) {
        for (const auto& entry : document.at("uninstallEntries")) {
            if (!entry.is_object()) continue;
            RegisteredApplication application;
            application.display_name = OptionalString(entry, "displayName").value_or("");
            application.install_location = OptionalString(entry, "installLocation").value_or("");
            application.display_icon = OptionalString(entry, "displayIcon").value_or("");
            application.uninstall_command = OptionalString(entry, "uninstallString").value_or("");
            application.is_steam_install = OptionalString(entry, "steamAppId").has_value();
            // 与 Windows 侧一致：没有任何可识别字段的条目没有意义。
            if (application.display_name.empty() && application.display_icon.empty() &&
                application.install_location.empty() && application.uninstall_command.empty()) {
                continue;
            }
            config.applications_.push_back(std::move(application));
        }
    }
    return config;
}

const RegistryConfig::AppPath* RegistryConfig::FindAppPath(
    const std::string_view executable_name) const {
    const std::string target = Fold(executable_name);
    const auto position = std::ranges::find_if(app_paths_, [&target](const auto& entry) {
        return Fold(entry.first) == target;
    });
    return position == app_paths_.end() ? nullptr : &position->second;
}

std::optional<std::string> RegistryConfig::ApplicationExecutable(
    const std::string_view executable_name) const {
    const AppPath* entry = FindAppPath(executable_name);
    if (entry == nullptr || entry->executable.empty()) return std::nullopt;
    return entry->executable;
}

std::optional<std::string> RegistryConfig::ApplicationRoot(
    const std::string_view executable_name) const {
    const AppPath* entry = FindAppPath(executable_name);
    if (entry == nullptr || entry->root.empty()) return std::nullopt;
    return entry->root;
}

}  // namespace anomaly::platform::macos