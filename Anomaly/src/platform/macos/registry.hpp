#pragma once

#include <filesystem>
#include <optional>
#include <string>
#include <vector>

namespace anomaly::platform::macos {

// Windows 侧通过注册表找两样东西：
//   1. App Paths\<launcher>.exe 的默认值（启动器绝对路径）与 "Path"（安装根）
//   2. Uninstall 子键里的 DisplayName / DisplayIcon / InstallLocation / UninstallString，
//      用来识别 NTE 的安装目录
// macOS 没有注册表，这里用一份 JSON 配置承担同样职责（见 schema 注释）。
// 只读：宿主只需查询，不写回配置文件。

struct RegisteredApplication final {
    std::string display_name;       // 对应 DisplayName，用于识别是不是目标程序
    std::string install_location;   // 对应 InstallLocation，安装根目录
    std::string display_icon;       // 对应 DisplayIcon，可执行文件或图标路径
    std::string uninstall_command;  // 对应 UninstallString
    bool is_steam_install = false;  // 对应 Steam App <id> 子键名
};

// JSON 结构（根对象）：
// {
//   "appPaths": { "<launcher>.exe": { "path": "/Applications/...", "executable": "..." } },
//   "uninstallEntries": [ { "displayName": ..., "installLocation": ...,
//                           "displayIcon": ..., "uninstallString": ...,
//                           "steamAppId": "123" } ]
// }
// 键名大小写不敏感匹配，保持与 Windows 注册表值名的使用习惯一致。
class RegistryConfig final {
public:
    // 缺少文件或 JSON 非法时返回空配置并给出原因：调用方（launcher 的安装路径探测）
    // 在缺注册表时本来就会继续尝试其他来源，不应因此中断启动。
    [[nodiscard]] static RegistryConfig Load(const std::filesystem::path& path);

    // 直接解析内存中的 JSON，便于自测与宿主内嵌默认配置。
    [[nodiscard]] static RegistryConfig Parse(const std::string& json_text);

    // 等价 RegOpenKeyEx + 查询默认值：找不到返回 nullopt。
    [[nodiscard]] std::optional<std::string> ApplicationExecutable(
        std::string_view executable_name) const;

    // 等价 RegOpenKeyEx + 查询 "Path" 值。
    [[nodiscard]] std::optional<std::string> ApplicationRoot(
        std::string_view executable_name) const;

    // 等价 RegEnumKeyEx + RegQueryValueEx 遍历 Uninstall 子键。
    [[nodiscard]] const std::vector<RegisteredApplication>& Applications() const noexcept {
        return applications_;
    }

    // 加载失败原因；为空表示加载成功。调用方可用它写一条带上下文的诊断日志。
    [[nodiscard]] const std::string& Diagnostic() const noexcept { return diagnostic_; }

private:
    struct AppPath final {
        std::string executable;
        std::string root;
    };

    [[nodiscard]] const AppPath* FindAppPath(std::string_view executable_name) const;

    std::vector<std::pair<std::string, AppPath>> app_paths_;
    std::vector<RegisteredApplication> applications_;
    std::string diagnostic_;
};

}  // namespace anomaly::platform::macos