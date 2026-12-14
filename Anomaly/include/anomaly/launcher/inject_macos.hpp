#pragma once

// macOS 注入面：以 LC_LOAD_DYLIB 把运行时 dylib 挂进游戏本体。
//
// 【为什么不是 Windows 那套】manual_map.hpp 的手动映射依赖
//   CreateRemoteThread / NtMapViewOfSection / 远程 PE 解析，全部是 Win32 DNA，
//   macOS 上没有任何等价组合能在不改二进制的前提下成立。本机实测可用的
//   唯一路径是把 dylib 写进游戏本体的 load command 表——dyld 加载主程序时
//   就会顺手把它装进同一进程，不需要 task_for_pid、不需要跨进程写内存。
//
// 【与 manual_map 的抽象对应】ManualMapOptions/ManualMapResult 那一对结构在
//   这里保留同样的形状：调用方组装 Options，拿 Result 判断成败，错误码
//   代替 GetLastError。区别在于这里的"映射"发生在游戏启动之前，落盘而非
//   内存，因此必须有 install/uninstall/status 三件事，而不是一次性 attach。
//
// 【签名是整个设计的主轴】每重签一次 CDHash 就变，而 macOS 的 TCC 按签名
//   身份记账，于是每次重签都会让用户之前授予的权限失效并重新弹窗。用户
//   为此被反复折腾过，所以这里的铁律是：只在 LC 真正变化的那一次重签，
//   之后一律复用既有签名；status 必须能把"当前会不会触发 TCC 失效"讲清楚。

#include <cstdint>
#include <filesystem>
#include <string>
#include <vector>

namespace anomaly::launcher::macos {

// 一次注入要碰的全部对象。默认值对应本机已验证的部署：去沙盒副本
// + 用户 Library 下的状态目录。target 刻意不给默认值——指向哪个二进制
// 是这个模块唯一不能猜的参数。
struct DylibInjectOptions final {
    // 游戏主二进制（不是 .app 目录）。LC_LOAD_DYLIB 只能写进 Mach-O。
    std::filesystem::path target_executable;
    // 要挂进去的 dylib 绝对路径。它会原样写进 load command，所以必须是
    // 目标进程运行时也能打开的稳定路径，不能是构建目录里的临时产物。
    std::filesystem::path dylib_path;
    // 签名后要重新封装的 .app 目录。为空时只签主二进制——注意这会让
    // bundle 的签名与内部二进制不一致，codesign -v 会报 bundle 无效。
    std::filesystem::path bundle_path;
    // entitlements 由外部传入。空 entitlements 是本机去沙盒副本的必要条件，
    // 但内容属于部署策略，不写死在代码里。
    std::filesystem::path entitlements_path;
    // 原始二进制备份。install 前必须存在且可读，uninstall 靠它还原。
    std::filesystem::path backup_executable;
    // 状态、锁、签名快照的落盘目录（默认 ~/Library/Application Support/AuroraDrive）。
    std::filesystem::path state_directory;
    // LC 插入/L 移除的工具。复用而不是重写：它已经把空洞计算、8 字节对齐、
    // ncmds/sizeofcmds 更新和幂等做对了，重写一遍只会多一个出错点。
    std::filesystem::path patcher_script;
    // 同上，用于重签与签名信息读取。
    std::filesystem::path codesign_tool{"/usr/bin/codesign"};
};

// 与 ManualMapError 同构：调用方按错误码分支，message 只用于日志。
enum class DylibInjectError : std::uint8_t {
    None,
    InvalidOptions,
    TargetUnavailable,
    BackupUnavailable,
    BackupMismatch,
    NotMachO,
    // 目标不是单架构 Mach-O。patcher 只按"一个 mach_header_64 + 一张命令表"
    // 改写；FAT 的每个 slice 各有自己的头与偏移，按 thin 去改会把 LC 写进错误
    // 的位置。这里在动任何字节之前就拒绝，而不是让 patcher 产生半损坏文件。
    FatBinaryUnsupported,
    // arm64e 的指针认证会改变函数指针与栈帧的语义；本路径没有在 arm64e 上
    // 做过任何验证，按"宁可拒绝也不写坏"处理。
    Arm64eUnsupported,
    // 非 arm64（例如 x86_64）目标：LC 插入本身不区分架构，但本模块所有实测
    // 都在 arm64 上完成，且备份/签名策略按 arm64 部署设计。
    UnsupportedArchitecture,
    NoLoadCommandRoom,
    PatchFailure,
    Unsigned,
    SignFailure,
    PermissionDenied,
    AlreadyInjected,
    NotInstalled,
    StateCorrupt,
    ToolFailure,
};

// 签名的"身份"由 CDHash 决定，仅凭它就能判断 TCC 授权是否还有效。
struct CodeSignatureInfo final {
    std::string cd_hash;
    std::string identifier;
    bool ad_hoc{};
};

struct DylibInjectResult final {
    DylibInjectError error{DylibInjectError::None};
    int exit_code{};
    std::string message;

    [[nodiscard]] bool Ok() const noexcept { return error == DylibInjectError::None; }
};

// 落盘的状态，供 status 与"是否还需要重签"的决策使用。
// 存的是可比较的事实（哈希、路径、CDHash），不是"上次成功过"这种转述。
struct DylibInjectState final {
    std::string dylib_path;
    std::string installed_macho_sha256;
    std::string installed_cd_hash;
    std::string original_macho_sha256;
    std::string original_cd_hash;
    std::int64_t installed_unix_seconds{};
};

struct DylibInstallStatus final {
    bool state_present{};
    bool dylib_registered{};
    bool signature_changed_since_backup{};
    bool signature_matches_state{};
    bool binary_matches_backup{};
    bool backup_available{};
    // 目标二进制自身的架构事实。FAT/arm64e 是"连预检都过不去"的两类目标，
    // 必须在 status 里能直接看到，否则调用方只能从一句 parse error 猜原因。
    bool target_is_fat_binary{};
    bool target_is_arm64e{};
    // 字面回答用户最关心的问题：现在动手/现在跑起来会不会再次弹权限框。
    bool tcc_invalidation_expected{};
    std::string current_cd_hash;
    std::string state_cd_hash;
    std::string current_macho_sha256;
    std::string state_macho_sha256;
    std::vector<std::string> findings;
};

// 目标 Mach-O 的架构事实。只读探测，不改任何字节。
//
// 单独暴露给"注入前置检查"类调用方（例如 macOS attach CLI）：它们需要在真正
// 请求特权代理之前就知道目标是不是 FAT / arm64e——代理侧的 RunDlopen 会拒绝
// arm64e，但那要等请求发出去才知道，本地先判能把失败提前且不产生副作用。
struct TargetArchInfo final {
    bool is_fat_binary{};
    bool is_arm64{};
    bool is_arm64e{};
    // FAT / arm64e / 非 arm64 都算本路径不支持，error 给出对应错误码；
    // 支持时 error == DylibInjectError::None。
    DylibInjectError error{DylibInjectError::None};
    std::string message;
};

// 只读探测目标架构。文件不存在返回 TargetUnavailable，非 Mach-O 返回 NotMachO。
[[nodiscard]] TargetArchInfo ProbeTargetArchitecture(
    const std::filesystem::path& macho) noexcept;

// 只读探测：解析 Mach-O 头与 load command 表，不改任何字节。
[[nodiscard]] std::int64_t LoadCommandRoomBytes(const std::filesystem::path& macho) noexcept;
// 只读探测：读取文件签名，未签名时返回空。
[[nodiscard]] DylibInjectResult ReadCodeSignature(
    const std::filesystem::path& target, const std::filesystem::path& codesign_tool,
    CodeSignatureInfo& signature) noexcept;

// 插 LC + 重签 + 落状态。幂等：已存在同路径条目时不会重复插入，也不会为了
// 插而插——只有 LC 真正变化才重签，这是"只签一次然后冻结"的落点。
//
// 失败语义：patcher 一旦开始写目标文件，后续任何一步失败都会把目标恢复成
// 备份的逐字节副本并补签 bundle；返回的 message 会同时写明原始失败与回滚
// 结果（回滚本身失败也会如实返回，不会假装干净）。
[[nodiscard]] DylibInjectResult InstallDylib(const DylibInjectOptions& options) noexcept;
// 移除 LC 并把二进制还原到备份，使 CDHash 回到注入前。不还原签名会在游戏
// 本体里留下一条指向不存在文件的 LC_LOAD_DYLIB，dyld 会直接拒绝启动。
// 不要求 patcher 存在：还原只需要备份与 codesign，patcher 缺失不应阻止卸载。
[[nodiscard]] DylibInjectResult UninstallDylib(const DylibInjectOptions& options) noexcept;
// 纯只读：报告当前是否已注入、签名是否变化、会不会触发 TCC 失效。
[[nodiscard]] DylibInstallStatus QueryDylibInstallStatus(
    const DylibInjectOptions& options) noexcept;

// 默认状态目录，遵循 macOS 惯例而不是桌面——桌面会额外触发
// kTCCServiceSystemPolicyDesktopFolder 弹窗，正好踩在这条设计的红线上。
[[nodiscard]] std::filesystem::path DefaultStateDirectory() noexcept;

}  // namespace anomaly::launcher::macos