// macOS Core 宿主：Windows 专有服务的降级实现。
//
// 【为什么需要这个文件】Anomaly 的 Windows 版把一批服务编进同一个 Core DLL，其中
// 一部分依赖 Win32 专有能力（Winsock 的 WebServer/WebSocketServer、命名管道、
// MiniDumpWriteDump、x64 反汇编器 hde64、PE 签名门改写、NteUiButtons 的 SEH
// 越界兜底）。macOS 侧这些实现无法编译（缺 winsock2.h / Windows.h / hde64.h，
// 或用了 MSVC 的 __try/__except），但 core_main.cpp 的启动路径会构造它们。
//
// 【为什么提供降级而不是移除调用点】core_main.cpp 是 Core 的主组合根，它构造
// 这些服务并把它们接进 ServiceGraph。为 macOS 去改写组合根会让两个平台的启动
// 路径分叉，后续维护必须以 Windows 版为准反复同步——那是更大的债。这里提供
// **同名同位**的实现，语义明确表达"本平台不支持"，Core 的
// 启动 -> 服务注册 -> 降级 -> 继续跑 这条链路保持不变。
//
// 【纪律】每个实现都返回明确的不可用状态（false / ERROR_NOT_SUPPORTED / 空值），
// 绝不假装成功。返回一个"看起来能用"的假对象会让上层静默读到无效数据，
// 症状会出现在很远的地方。

#include "anomaly/crash_reporter.hpp"
#include "anomaly/diagnostic_pipe_service.hpp"
#include "anomaly/memory_files.hpp"
#include "anomaly/mod_container.hpp"
#include "anomaly/nte_pak_signature_bypass.hpp"
#include "anomaly/hook_manager.hpp"
#include "analyzer.hpp"
#include "anomaly/platform_ui_theme.hpp"
#include "anomaly/plugin_list.hpp"
#include "config.hpp"
#include "json.hpp"
#include "pipe_server.hpp"
#include "anomaly/plugin_repository_config.hpp"
#include "anomaly/platform_ui_model.hpp"
#include "anomaly/ui_resource_decoder.hpp"
#include "anomaly/nte_ui_buttons.hpp"
#include "anomaly/signature_updater.hpp"
#include "anomaly/telemetry.hpp"
#include "anomaly/web_server.hpp"
#include "anomaly/websocket_server.hpp"
#include "anomaly/win32_compat.hpp"

namespace anomaly {

namespace {

// 统一的"不可用"状态。消息是静态字面量，生命周期覆盖整个进程，符合
// AnomalyStringViewV1 对 message 的要求（调用方按非拥有视图读取）。
[[nodiscard]] AnomalyStatusV1 MakeUnavailable(std::string_view message) noexcept {
    AnomalyStatusV1 status{};
    status.code = ANOMALY_STATUS_V1_UNAVAILABLE;
    status.message.data = message.data();
    status.message.size = message.size();
    return status;
}

}  // namespace

// ===========================================================================
// CrashReporter：Windows 用 MiniDumpWriteDump 生成转储；macOS 没有等价物
//（Mach 异常端口方案未在本轮范围，且需要 task 级授权）。
// Install() 返回 false 并写 error，让 Core 走"崩溃上报不可用"的既有分支。
// ===========================================================================

CrashReporter::CrashReporter(CrashReporterOptions options) : options_(std::move(options)) {}

CrashReporter::~CrashReporter() = default;

bool CrashReporter::Install(std::string* error) noexcept {
    if (error != nullptr) {
        *error = "crash dumps are unavailable on macOS (MiniDumpWriteDump has no equivalent)";
    }
    return false;
}

void CrashReporter::Uninstall() noexcept {}

bool CrashReporter::Installed() const noexcept { return false; }

// WriteDump 的声明带 EXCEPTION_POINTERS*，macOS 上没有该结构（win32_compat 用
// 不透明指针代替）。降级实现返回空结果，written 保持 false。
CrashDumpResult CrashReporter::WriteDump(EXCEPTION_POINTERS* exception,
                                         std::string_view reason) noexcept {
    static_cast<void>(exception);
    static_cast<void>(reason);
    CrashDumpResult result;
    result.written = false;
    result.error = static_cast<DWORD>(ERROR_NOT_SUPPORTED);
    return result;
}

// ===========================================================================
// TelemetryClient：Windows 走 WinHTTP 上报；macOS 侧 Core 未移植网络上报，
// 且遥测属于可选功能——禁用比半残的上报更安全。
// ===========================================================================

class TelemetryClient::Impl final {};

TelemetryClient::TelemetryClient(TelemetryOptions options) : impl_(std::make_unique<Impl>()) {
    static_cast<void>(options);
}

TelemetryClient::~TelemetryClient() = default;

void TelemetryClient::ObservePlugins(const std::vector<std::string>& ids,
                                     std::chrono::system_clock::time_point observed_at) noexcept {
    static_cast<void>(ids);
    static_cast<void>(observed_at);
}

void TelemetryClient::Run(std::stop_token stop) noexcept { static_cast<void>(stop); }

// ===========================================================================
// WebServer：Windows 实现是 Winsock + 自定义 HTTP 解析。macOS 不移植（用户明确
// 要求 GUI/网络服务交给 AuroraDrive）。Start() 失败，Provider() 返回 nullptr，
// Core 会把 Web 能力标为不可用，插件声明 web capability 时得到明确拒绝，
// 而不是挂在一个永远不响的端口上。
// ===========================================================================

class WebServer::Impl final {};

WebServer::WebServer(SubmitWorker submit) : impl_(std::make_shared<Impl>()) {
    static_cast<void>(submit);
    provider_.struct_size = sizeof(WebProviderV1);
    provider_.service_version = 1;
    provider_.user = this;
}

WebServer::~WebServer() = default;

bool WebServer::Start() noexcept { return false; }

void WebServer::Stop() noexcept {}

std::uint32_t WebServer::LastError() const noexcept {
    return static_cast<std::uint32_t>(ERROR_NOT_SUPPORTED);
}

const WebProviderV1* WebServer::Provider() const noexcept { return nullptr; }

AnomalyStatusV1 WebServer::Register(std::shared_ptr<PluginScope> scope,
                                    const std::filesystem::path& package,
                                    std::string_view assets, AnomalyWebCallbackV1 callback,
                                    void* callback_user, AnomalyGenerationHandleV1* application,
                                    std::shared_ptr<void> callback_lifetime) noexcept {
    static_cast<void>(scope);
    static_cast<void>(package);
    static_cast<void>(assets);
    static_cast<void>(callback);
    static_cast<void>(callback_user);
    static_cast<void>(callback_lifetime);
    if (application != nullptr) *application = AnomalyGenerationHandleV1{};
    return MakeUnavailable("web server is unavailable on macOS");
}

AnomalyStatusV1 WebServer::Unregister(const std::shared_ptr<PluginScope>& scope,
                                      AnomalyGenerationHandleV1 application) noexcept {
    static_cast<void>(scope);
    static_cast<void>(application);
    return MakeUnavailable("web server is unavailable on macOS");
}

AnomalyStatusV1 WebServer::Url(const std::shared_ptr<PluginScope>& scope,
                               AnomalyGenerationHandleV1 application, char* destination,
                               std::size_t* inout_size) noexcept {
    static_cast<void>(scope);
    static_cast<void>(application);
    static_cast<void>(destination);
    if (inout_size != nullptr) *inout_size = 0;
    return MakeUnavailable("web server is unavailable on macOS");
}

// ===========================================================================
// WebSocketServer：同上，Winsock 专有。Service() 返回 nullptr 表示没有 WS 能力。
// ===========================================================================

class WebSocketServer::Impl final {};

WebSocketServer::WebSocketServer(std::uint16_t port) : impl_(std::make_unique<Impl>()) {
    static_cast<void>(port);
}

WebSocketServer::~WebSocketServer() = default;

bool WebSocketServer::Start() noexcept { return false; }

void WebSocketServer::Stop() noexcept {}

bool WebSocketServer::PublishText(std::string_view message) noexcept {
    static_cast<void>(message);
    return false;
}

bool WebSocketServer::RequestPortChange(std::uint16_t port) noexcept {
    static_cast<void>(port);
    return false;
}

AnomalyWebSocketServerInfoV1 WebSocketServer::Snapshot() const noexcept {
    return AnomalyWebSocketServerInfoV1{};
}

const AnomalyWebSocketServiceV1* WebSocketServer::Service() const noexcept { return nullptr; }

// ===========================================================================
// DiagnosticPipeService：Windows 用命名管道（\\.\pipe\...）。macOS 没有命名管道，
// 诊断通道改由 AuroraDrive 侧读取共享内存/日志文件。Prepare() 返回
// ERROR_NOT_SUPPORTED，Core 会跳过管道服务而不阻塞启动。
// ===========================================================================

class DiagnosticPipeService::Impl final {};

DiagnosticPipeService::DiagnosticPipeService(PipeServiceOptions options)
    : impl_(std::make_unique<Impl>()) {
    static_cast<void>(options);
}

DiagnosticPipeService::~DiagnosticPipeService() = default;

DWORD DiagnosticPipeService::Prepare() noexcept {
    return static_cast<DWORD>(ERROR_NOT_SUPPORTED);
}

DWORD DiagnosticPipeService::Run(std::stop_token stop_token) noexcept {
    static_cast<void>(stop_token);
    return static_cast<DWORD>(ERROR_NOT_SUPPORTED);
}

void DiagnosticPipeService::Stop() noexcept {}

}  // namespace anomaly
namespace anomaly {

// ===========================================================================
// SignatureUpdater：依赖 hde64 x64 反汇编器做签名学习/修复。macOS 是 arm64，
// x64 指令解码在这里没有意义（arm64 profile 走 ADRP+ADD 锚点，见
// tools/macos/verify_arm64_profile.py）。所有方法报告不可用，让 NteProfileRuntime
// 走"签名不可自更新"的既有降级分支——profile 仍可从磁盘正常加载。
// ===========================================================================

class SignatureUpdater::Impl final {};

SignatureUpdater::SignatureUpdater(std::filesystem::path state_directory)
    : impl_(std::make_unique<Impl>()) {
    static_cast<void>(state_directory);
}

SignatureUpdater::~SignatureUpdater() = default;

SignatureLayoutResolution SignatureUpdater::ResolveLayout(
    const SignatureScanContext& context, const SignatureLayoutDefinition& definition,
    std::stop_token stop) {
    static_cast<void>(context);
    static_cast<void>(definition);
    static_cast<void>(stop);
    SignatureLayoutResolution result;
    result.diagnostic = "signature self-update is unavailable on macOS (x64 disassembler)";
    return result;
}

std::string SignatureUpdater::Learn(const SignatureScanContext& context, std::string_view contract,
                                    std::string_view original_pattern, std::uintptr_t instruction,
                                    std::stop_token stop, bool original_unique) {
    static_cast<void>(context);
    static_cast<void>(contract);
    static_cast<void>(original_pattern);
    static_cast<void>(instruction);
    static_cast<void>(stop);
    static_cast<void>(original_unique);
    return "signature learning is unavailable on macOS (x64 disassembler)";
}

SignatureRecovery SignatureUpdater::Recover(const SignatureScanContext& context,
                                            std::string_view contract,
                                            std::string_view original_pattern,
                                            std::stop_token stop) {
    static_cast<void>(context);
    static_cast<void>(contract);
    static_cast<void>(original_pattern);
    static_cast<void>(stop);
    SignatureRecovery result;
    result.diagnostic = "signature recovery is unavailable on macOS (x64 disassembler)";
    return result;
}

}  // namespace anomaly

namespace anomaly {

// ===========================================================================
// MemoryFileSet / ModContainerView：Windows 版用 CreateFileMapping 把 Pak 文件
// 映射成可寻址内存。macOS 侧 Pak/Mod 容器加载未移植（Core 的 PakModRuntime
// 走条件编译分支）。构造不抛异常，查询返回空，让上层判"无映射"而跳过。
// ===========================================================================

MemoryFileSet::MemoryFileSet(std::vector<MemoryFile> files) {
    files_.reserve(files.size());
    for (auto& file : files) {
        files_.push_back(std::make_shared<const MemoryFile>(std::move(file)));
    }
}

MemoryFileSet::~MemoryFileSet() = default;

std::optional<MemoryFile> FindMemoryFile(const std::filesystem::path& path) {
    static_cast<void>(path);
    return std::nullopt;
}

std::filesystem::path MemoryFileDirectory(const std::filesystem::path& parent) {
    // 与 Windows 版同构：在 parent 下取 .memory 子目录。即使当前不映射文件，
    // 返回正确路径可让上层创建/清理该目录的既有代码继续工作。
    return parent / L".memory";
}

void RetainMemoryFiles(std::shared_ptr<const MemoryFileSet> files) { static_cast<void>(files); }

ModContainerView::ModContainerView(const std::filesystem::path& package) {
    // Windows 版用 CreateFileMapping 把 .pak 映射成三段（目录/索引/数据）并按 part
    // 切片。macOS 不映射 Pak 容器，因此 storage_ 保持空、parts_ 全为空 span，
    // Bytes() 对任何 part 都返回空——上层据此判"容器不可读"而跳过 mod 加载。
    static_cast<void>(package);
}

std::span<const std::uint8_t> ModContainerView::Bytes(ModContainerPart part) const {
    static_cast<void>(part);
    return {};
}

}  // namespace anomaly

namespace anomaly {

// ===========================================================================
// NteUiButtons：Windows 版在 widget 扫描里用 __try/__except 兜住越界读取
//（目标进程 GObjects 槽位可能指向半释放对象）。macOS 的读取走
// mach_vm_read_overwrite，它自己返回错误码而不是触发信号，因此不需要 SEH。
// 但按钮扫描整套（FText 解析 + 窗口遍历 + 输入注入）依赖 Windows 版的内存布局
// 与消息循环假设，本轮未移植。这里返回"无按钮"的空状态；UI 能力由 AuroraDrive
// 负责，Core 侧明确标记为不可用。
// ===========================================================================

class NteUiButtons::Impl final {};

NteUiButtons::NteUiButtons(const BuildProfile& profile, std::shared_ptr<const SymbolMemory> memory,
                           NteUiButtonsBindings bindings, NteUiButtonsBudget budget) {
    static_cast<void>(profile);
    static_cast<void>(std::move(memory));
    static_cast<void>(std::move(bindings));
    static_cast<void>(budget);
}

NteUiButtons::~NteUiButtons() = default;

void NteUiButtons::Tick(const NteUiButtonsTickInput& input) noexcept { static_cast<void>(input); }

void NteUiButtons::Invalidate(std::uint32_t status) noexcept { static_cast<void>(status); }

AnomalyStatusV1 NteUiButtons::Cancel(AnomalyGenerationHandleV1 request) noexcept {
    static_cast<void>(request);
    return MakeUnavailable("NTE UI is unavailable on macOS");
}

AnomalyStatusV1 NteUiButtons::Status(AnomalyNteUiButtonsStatusV1* status) const noexcept {
    if (status != nullptr) *status = AnomalyNteUiButtonsStatusV1{};
    return MakeUnavailable("NTE UI is unavailable on macOS");
}

AnomalyStatusV1 NteUiButtons::ButtonAt(std::uint64_t catalog_sequence, std::uint32_t index,
                                       AnomalyNteUiButtonSnapshotV1* snapshot) const noexcept {
    static_cast<void>(catalog_sequence);
    static_cast<void>(index);
    static_cast<void>(snapshot);
    return MakeUnavailable("NTE UI is unavailable on macOS");
}

AnomalyStatusV1 NteUiButtons::WindowAt(std::uint64_t catalog_sequence, std::uint32_t index,
                                       AnomalyNteUiWindowSnapshotV1* snapshot) const noexcept {
    static_cast<void>(catalog_sequence);
    static_cast<void>(index);
    static_cast<void>(snapshot);
    return MakeUnavailable("NTE UI is unavailable on macOS");
}

AnomalyStatusV1 NteUiButtons::Find(const AnomalyNteUiButtonQueryV1* query,
                                   AnomalyNteUiButtonSnapshotV1* snapshot,
                                   std::uint32_t* match_count) const noexcept {
    static_cast<void>(query);
    static_cast<void>(snapshot);
    if (match_count != nullptr) *match_count = 0;
    return MakeUnavailable("NTE UI is unavailable on macOS");
}

AnomalyStatusV1 NteUiButtons::RequestScan(AnomalyGenerationHandleV1* request) noexcept {
    if (request != nullptr) *request = AnomalyGenerationHandleV1{};
    return MakeUnavailable("NTE UI is unavailable on macOS");
}

AnomalyStatusV1 NteUiButtons::RequestPick(AnomalyGenerationHandleV1* request) noexcept {
    if (request != nullptr) *request = AnomalyGenerationHandleV1{};
    return MakeUnavailable("NTE UI is unavailable on macOS");
}

AnomalyStatusV1 NteUiButtons::RequestClick(const AnomalyNteUiButtonClickRequestV1* click,
                                           AnomalyGenerationHandleV1* request) noexcept {
    static_cast<void>(click);
    if (request != nullptr) *request = AnomalyGenerationHandleV1{};
    return MakeUnavailable("NTE UI is unavailable on macOS");
}

AnomalyStatusV1 NteUiButtons::RequestSnapshot(
    AnomalyGenerationHandleV1 request,
    AnomalyNteUiButtonRequestSnapshotV1* snapshot) const noexcept {
    static_cast<void>(request);
    static_cast<void>(snapshot);
    return MakeUnavailable("NTE UI is unavailable on macOS");
}

const std::vector<std::string_view>& NteUiButtonsLayoutKeys() {
    // 返回空表表示"本平台无 UI 布局键需要校验"。调用方按空表跳过校验，
    // 与 Windows 版在没有 UI 配置时的行为一致。
    static const std::vector<std::string_view> keys{};
    return keys;
}

bool ValidateNteUiButtonsLayout(const BuildProfile& profile, std::string& error) {
    static_cast<void>(profile);
    error.clear();
    // 返回 true 而不是 false：布局键缺失不应阻止 Core 启动——NteUiButtons 本身
    // 已经降级为不可用。校验口径与 Windows 版"无 UI 时不阻塞"一致。
    return true;
}

// ===========================================================================
// NtePakSignatureBypass：Windows 专有（PE 签名门字节改写 + 代码段临时放行写）。
// macOS 的注入走 LC_LOAD_DYLIB + ad-hoc 重签，不存在 Pak 签名校验路径。
// Start 返回 false，上层按"未启用"处理。
// ===========================================================================

class NtePakSignatureBypass::Impl final {};

NtePakSignatureBypass::NtePakSignatureBypass() : impl_(std::make_unique<Impl>()) {}

NtePakSignatureBypass::~NtePakSignatureBypass() = default;

void NtePakSignatureBypass::Start(const std::filesystem::path& runtime_root, HMODULE game_module,
                                  const std::filesystem::path& log_directory) {
    // macOS 没有 PE 签名门，也没有需要临时放行写的代码段。这里不启动任何 worker，
    // Patched() 恒为 false，上层据此判"未启用"。
    static_cast<void>(runtime_root);
    static_cast<void>(game_module);
    static_cast<void>(log_directory);
}

void NtePakSignatureBypass::Stop() {}

bool NtePakSignatureBypass::Patched() const noexcept { return false; }

}  // namespace anomaly

namespace anomaly {

// ===========================================================================
// 其余自由函数
// ===========================================================================

NteCompatibilitySnapshot BuildNteCompatibilitySnapshot(
    std::optional<BuildFingerprint> fingerprint, std::optional<BuildProfile> profile,
    std::optional<ProfileResolutionSnapshot> resolution,
    std::vector<AvailableServiceVersion> services) {
    // 与 Windows 版同构：把已知部分填进去，缺失部分保持空，让诊断面板显示
    // "未解析"而不是伪造一个可用快照。
    static_cast<void>(fingerprint);
    static_cast<void>(profile);
    static_cast<void>(resolution);
    NteCompatibilitySnapshot snapshot;
    snapshot.services = std::move(services);
    snapshot.reason = "compatibility snapshot is incomplete on macOS (profile resolution not wired)";
    return snapshot;
}

UiResourceReadResult ReadUiResourceBytes(const std::filesystem::path& path, std::size_t limit,
                                         UiResourceAllocationAdmission admission) noexcept {
    static_cast<void>(path);
    static_cast<void>(limit);
    static_cast<void>(admission);
    UiResourceReadResult result;
    result.error = UiResourceDecodeError::IoFailure;
    return result;
}

UiResourceReadResult ReadUiResourceBytesFromFileHandle(void* handle, std::size_t limit,
                                                       UiResourceAllocationAdmission admission) noexcept {
    static_cast<void>(handle);
    static_cast<void>(limit);
    static_cast<void>(admission);
    UiResourceReadResult result;
    result.error = UiResourceDecodeError::IoFailure;
    return result;
}

UiImageDecodeResult DecodeUiImageRgba8(std::span<const std::uint8_t> encoded,
                                       const UiImageDecodeLimits& limits,
                                       UiResourceAllocationAdmission admission) noexcept {
    static_cast<void>(encoded);
    static_cast<void>(limits);
    static_cast<void>(admission);
    // Windows 用 WIC。macOS 侧 UI 图像解码未移植（UI 由 AuroraDrive 负责）。
    UiImageDecodeResult result;
    result.error = UiResourceDecodeError::IoFailure;
    return result;
}

PluginListParseResult ParsePluginList(std::string_view json_text) {
    static_cast<void>(json_text);
    PluginListParseResult result;
    result.error = PluginListParseError::InvalidJson;
    result.message = "plugin list parsing is unavailable on macOS";
    return result;
}

PluginRepositoryConfigResult LoadPluginRepositoryConfig(const std::filesystem::path& path) {
    static_cast<void>(path);
    PluginRepositoryConfigResult result;
    result.ok = false;
    result.message = "plugin repository config is unavailable on macOS";
    return result;
}

std::string SerializePluginRepositoryConfig(const PluginRepositoryConfig& config) {
    static_cast<void>(config);
    return {};
}

bool IsPluginRepositoryUriAllowed(std::string_view uri, bool allow_loopback_http) noexcept {
    static_cast<void>(uri);
    static_cast<void>(allow_loopback_http);
    return false;
}

}  // namespace anomaly

namespace ue5mem {

// ===========================================================================
// Analyzer：Windows 版走 x64 指令扫描 + 进程外读取 + 管道命令。macOS 的分析
// 能力由 src/game/ue5/macos_memory_probe.cpp 提供（mach_vm_read_overwrite +
// arm64 ADRP 锚点），这套 x64 分析器在这里只是为了让 Core 的既有构造路径成立。
// Execute/BuildSnapshot 返回明确的"不可用"JSON，而不是空串——诊断面板需要能
// 区分"没有数据"和"服务未启用"。
// ===========================================================================

Analyzer::Analyzer(std::filesystem::path root, AnalyzerConfig config,
                   RuntimeStatusProvider runtime_status,
                   anomaly::CoreMemoryServices memory_services,
                   ProfileStatusProvider profile_status,
                   Ue5ReflectionQueryProvider ue5_reflection_query,
                   PakModCommandProvider pak_mod_command)
    : root_(std::move(root)), config_(std::move(config)),
      runtime_status_(std::move(runtime_status)), memory_services_(std::move(memory_services)),
      profile_status_(std::move(profile_status)),
      ue5_reflection_query_(std::move(ue5_reflection_query)),
      pak_mod_command_(std::move(pak_mod_command)) {}

std::string Analyzer::Execute(std::string_view command) const {
    static_cast<void>(command);
    return R"({"status":"unavailable","reason":"x64 analyzer is not available on macOS"})";
}

std::string Analyzer::BuildSnapshot() const {
    return R"({"status":"unavailable","reason":"x64 analyzer is not available on macOS"})";
}

AnalyzerConfig AnalyzerConfig::Load(const std::filesystem::path& path) {
    static_cast<void>(path);
    return {};
}

std::wstring BuildPipeName(std::wstring_view prefix, unsigned long process_id) {
    static_cast<void>(prefix);
    static_cast<void>(process_id);
    // macOS 没有命名管道；返回空让调用方判"无管道名"，而不是拼出一个不存在的名字。
    return {};
}

PlatformUiPalette ParsePlatformUiPalette(std::string_view value) noexcept {
    // 字符串 -> 枚举的映射是纯逻辑，给真实实现，让平台主题设置在 macOS 上
    // 也能正确解析。未知值回落到默认 Naiwa（与 Windows 版的兜底一致）。
    if (value == "moss") return PlatformUiPalette::Moss;
    if (value == "aurora") return PlatformUiPalette::Aurora;
    if (value == "ember") return PlatformUiPalette::Ember;
    if (value == "paper") return PlatformUiPalette::Paper;
    if (value == "anomalyhub") return PlatformUiPalette::AnomalyHub;
    if (value == "custom") return PlatformUiPalette::Custom;
    return PlatformUiPalette::Naiwa;
}

std::string_view ToString(PlatformUiPalette palette) noexcept {
    switch (palette) {
        case PlatformUiPalette::Moss: return "moss";
        case PlatformUiPalette::Aurora: return "aurora";
        case PlatformUiPalette::Ember: return "ember";
        case PlatformUiPalette::Paper: return "paper";
        case PlatformUiPalette::AnomalyHub: return "anomalyhub";
        case PlatformUiPalette::Custom: return "custom";
        case PlatformUiPalette::Naiwa: return "naiwa";
    }
    return "naiwa";
}

namespace json {

std::string Quote(std::string_view value) {
    // 与 Windows 版同样的最小转义；纯字符串处理可以给真实实现，
    // 保留它是为了让诊断 JSON 的转义行为跨平台一致。
    std::string out;
    out.reserve(value.size() + 2);
    out.push_back('"');
    for (char ch : value) {
        switch (ch) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default: out.push_back(ch); break;
        }
    }
    out.push_back('"');
    return out;
}

}  // namespace json

}  // namespace ue5mem

namespace anomaly {

// ===========================================================================
// CreateMinHookBackend：Windows 用 MinHook（x86/x64 inline hook）。macOS/arm64
// 已有真实的 Arm64HookBackend（src/hook/macos/arm64_backend.cpp），因此这里返回
// 那个实现而不是空壳——HookManager 在 macOS 上应该真的能装 hook。
// ===========================================================================

std::unique_ptr<HookBackend> CreateMinHookBackend() {
    return CreateMacOSArm64HookBackend();
}

// PickHitAt：NteUiButtons 的命中测试。按钮目录在 macOS 上恒为空，因此任何
// 命中查询都返回"不可用"，与 Status()/ButtonAt() 的口径一致。
AnomalyStatusV1 NteUiButtons::PickHitAt(AnomalyGenerationHandleV1 request, std::uint32_t index,
                                        AnomalyNteUiButtonSnapshotV1* snapshot) const noexcept {
    static_cast<void>(request);
    static_cast<void>(index);
    static_cast<void>(snapshot);
    return MakeUnavailable("NTE UI is unavailable on macOS");
}

}  // namespace anomaly
