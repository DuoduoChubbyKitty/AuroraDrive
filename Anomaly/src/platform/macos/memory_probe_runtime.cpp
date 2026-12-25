// macOS 的内存探测运行时：把 MemoryProbe 接进 Core 的后端循环。
//
// 【它解决什么问题】MemoryProbe（src/game/ue5/macos_memory_probe.cpp）本身是纯逻辑
// 库：给定 ProbeConfig（gobjects 地址 + 布局 + vtable 表），它能枚举对象、读属性、
// 写属性、写 ESP 通道。但它需要有人做三件事：
//   1. 从 Profile 读出布局偏移和符号锚点；
//   2. 在本进程的 __text 里扫描锚点，算出 _GUObjectArray 的运行时地址；
//   3. 引擎未就绪时轮询等待，就绪后周期性推送 ESP 数据。
//
// 这个文件就是那个接线层。没有它，Core 即使启动也读不到任何游戏数据——
// 目标是"可用的读内存工具"，不是"能加载的库"。
//
// 【为什么在后台线程】引擎从进程启动到 GObjects 可用需要 1-3 分钟（实测 RSS
// 从 900MB 涨到 3GB+）。在 Core 的启动路径里同步等待会拖死 AnomalyStart。
// 因此由运行时持有后台任务，只有 Initialize 成功后才开始推送。
//
// 【为什么不在 constructor 里读内存】实测引擎未就绪时对象数组指针是垃圾值
//（例如 0xd49682b3fff1ca1）而不是 NULL，直接解引用会 EXC_BAD_ACCESS。必须先等
// 布局校验通过（count/maxCount/numChunks 关系合理）才认为引擎就绪。
//
// 【ESP 推送节流】通道是给 UI 按帧读的（30Hz 刷新），但对象扫描本身很贵
//（9.5 万对象全量遍历实测数百毫秒）。因此扫描频率与推送频率分离：按固定间隔
//（默认 400ms）扫描一次并发布，UI 侧靠 seq 世代号判断是不是同一帧。

#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <exception>
#include <filesystem>
#include <functional>
#include <future>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <os/lock.h>
#include <os/log.h>

namespace anomaly {}

#include "anomaly/build_profile.hpp"
#include "anomaly/macos_memory_probe.hpp"
#include "anomaly/symbol_resolver.hpp"
#include "backend_work_budget.hpp"

namespace ue5mem {

// 探测模块与 profile 都在 anomaly 命名空间；这里用 using 而不是逐处写
// anomaly:: 前缀——本文件是它们的唯一 macOS 消费者，前缀会淹没逻辑。
using anomaly::BuildProfile;
using anomaly::LoadBuildProfile;
using anomaly::macos::MemoryProbe;
using anomaly::macos::BuildProbeConfigFromLayout;
using anomaly::macos::ProbeConfig;
using anomaly::macos::PropertyValue;
namespace esp = anomaly::esp;


// 探测运行时的对外状态...

// Profile 只提供布局与锚点，不提供运行时地址。路径来自部署约定。
constexpr const char* kProfileFileName = "nte-mac-arm64.json";
constexpr const char* kVtableFileName = "nte-class-vtables.json";

// 引擎就绪的轮询节奏。实测 1-3 分钟内可用，给 8 分钟上限。
constexpr auto kEnginePollInterval = std::chrono::seconds(2);
constexpr int kEnginePollRounds = 240;  // 8 分钟

// 【ESP 推送节流】对象扫描本身很贵，不能按帧率跑：默认 200ms（5Hz）扫描
// 一次并发布。UI 侧按 10Hz 读取、靠 seq 世代号判断是不是同一帧。
constexpr auto kPublishInterval = std::chrono::milliseconds(200);

namespace {

struct MemoryProbeRuntimeStatus {
    bool started{};
    bool ready{};
    std::uint32_t object_count{};
    // 注意：这里刻意没有「已发布帧数」之类的字段。ESP 发布由 esp_writer 插件
    // 负责，本运行时只维护探测状态；保留那种字段会让诊断信息暗示它在发 ESP。
    std::string last_error;
};

// 运行时状态。用原子量而不是锁，因为主循环只读、探测线程只写这几个标量。
struct RuntimeState {
    ~RuntimeState() noexcept;
    void Stop() noexcept;
    bool WaitUntil(std::chrono::steady_clock::time_point deadline);
    bool WaitForBudget(const anomaly::macos::BackendWorkBudget& budget);

    std::atomic<bool> started{false};
    std::atomic<bool> ready{false};
    std::atomic<bool> stop{false};
    std::mutex wait_mutex;
    std::condition_variable wake;
    std::future<void> worker;
    std::atomic<std::uint32_t> object_count{0};
    // 发布统计：现在本文件确实是 ESP 写端，这两个字段不再是「陈旧遗留」，
    // 而是唯一能证明浮层数据在流动的运行时指标。
    std::atomic<std::uint64_t> published_frames{0};
    std::atomic<std::uint64_t> last_publish_ms{0};
    std::atomic<std::uint32_t> camera_failures{0};
    // 当前 Pawn 解析失败次数。失败时 SELF 过滤回退为框全部候选（旧行为），
    // 计数用于事后从崩溃转储里区分「4 个框是过滤失效」还是「本来就该有 4 个」。
    std::atomic<std::uint32_t> pawn_failures{0};
    // 自车速度（厘米/秒）。RL 的 reward 原始信号；0 也表示「还没读到」，
    // 调用方应结合 last_reason 判断是「静止」还是「读不到」。
    std::atomic<float> self_speed_cm_s{0.0f};
    mutable std::mutex reason_mutex;
    std::string last_reason;
    std::string last_error;
};

// Backend shutdown can arrive during or after static finalization. The gate
// itself has no destructor. The worker never takes it, including on exit.
struct ProbeLifetime {
    os_unfair_lock mutex = OS_UNFAIR_LOCK_INIT;
    bool finalized{};
    void lock() noexcept { os_unfair_lock_lock(&mutex); }
    void unlock() noexcept { os_unfair_lock_unlock(&mutex); }
};
constinit ProbeLifetime probe_lifetime;

RuntimeState* StateLocked() {
    if (probe_lifetime.finalized) return nullptr;
    struct Owner {
        std::optional<RuntimeState> state{std::in_place};
        ~Owner() noexcept {
            std::lock_guard lock(probe_lifetime);
            probe_lifetime.finalized = true;
            state.reset();
        }
    };
    static Owner owner;
    return &*owner.state;
}

std::uint64_t NowMs() {
    using namespace std::chrono;
    return static_cast<std::uint64_t>(
        duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count());
}

void AppendProbeLog(os_log_type_t type, const char* format, ...) noexcept {
    if (!os_log_type_enabled(OS_LOG_DEFAULT, type)) return;
    char message[512];
    std::va_list arguments;
    va_start(arguments, format);
    std::vsnprintf(message, sizeof(message), format, arguments);
    va_end(arguments);
    os_log_with_type(OS_LOG_DEFAULT, type, "Anomaly memory probe: %{private}s", message);
}

RuntimeState::~RuntimeState() noexcept {
    Stop();
}

void RuntimeState::Stop() noexcept {
    {
        std::scoped_lock lock(wait_mutex);
        stop.store(true);
    }
    wake.notify_one();
    if (worker.valid()) {
        try {
            worker.get();
        } catch (const std::exception& error) {
            AppendProbeLog(OS_LOG_TYPE_ERROR, "worker stopped with an exception: %s", error.what());
        } catch (...) {
            AppendProbeLog(OS_LOG_TYPE_ERROR, "worker stopped with an unknown exception");
        }
    }
    ready.store(false);
    started.store(false);
}

bool RuntimeState::WaitUntil(std::chrono::steady_clock::time_point deadline) {
    std::unique_lock lock(wait_mutex);
    return wake.wait_until(lock, deadline, [this] { return stop.load(); });
}

// Like WaitUntil, return true only for shutdown. A pause keeps the worker and
// its channel alive, and Stop() can interrupt the wait at any point.
bool RuntimeState::WaitForBudget(const anomaly::macos::BackendWorkBudget& budget) {
    while (!stop.load()) {
        const auto pause = budget.CurrentPause();
        if (pause.reason == anomaly::macos::BackendWorkBudget::Reason::None) return false;
        if (WaitUntil(pause.until)) return true;
    }
    return true;
}

// 记录最近一次状态/原因（诊断用，不写日志以免每 200ms 刷屏）。
void RecordReason(RuntimeState& state, const char* reason) {
    std::scoped_lock lock(state.reason_mutex);
    state.last_reason = reason;
}

void RecordError(RuntimeState& state, const char* message) {
    {
        std::scoped_lock lock(state.reason_mutex);
        state.last_error = message;
    }
    AppendProbeLog(OS_LOG_TYPE_ERROR, "%s", message);
}

// vtable 清单：{静态 vmaddr, 类名}。运行时地址 = vmaddr + slide。
// 支持 JSON（正式清单）与纯文本（.local fixture）两种格式。
std::vector<std::pair<std::uintptr_t, std::string>> LoadVtables(const std::filesystem::path& path,
                                                                std::uintptr_t slide) {
    std::vector<std::pair<std::uintptr_t, std::string>> result;
    std::FILE* handle = std::fopen(path.string().c_str(), "rb");
    if (handle == nullptr) return result;
    std::string content;
    char buffer[4096];
    std::size_t got = 0;
    while ((got = std::fread(buffer, 1, sizeof(buffer), handle)) > 0) {
        content.append(buffer, got);
    }
    std::fclose(handle);
    if (content.empty()) return result;

    const bool is_json = content.find("\"classVtables\"") != std::string::npos;
    if (!is_json) {
        // 纯文本格式：每行 "0x地址 类名"。
        std::size_t position = 0;
        while (position < content.size()) {
            const std::size_t line_end = content.find('\n', position);
            const std::string line = content.substr(
                position, line_end == std::string::npos ? std::string::npos : line_end - position);
            position = line_end == std::string::npos ? content.size() : line_end + 1;
            unsigned long long address = 0;
            char name[128] = {};
            // 纯文本格式按约定写十六进制；这里保留 %llx，但要求有 0x 前缀
            // 或纯十六进制字符。为兼容两种写法，先试 0x 形式再回退。
            const bool text_hex = line.find("0x") != std::string::npos;
            const int parsed = text_hex
                ? std::sscanf(line.c_str(), "%llx %127s", &address, name)
                : std::sscanf(line.c_str(), "%llu %127s", &address, name);
            if (parsed == 2) {
                result.emplace_back(static_cast<std::uintptr_t>(address) + slide,
                                    std::string(name));
            }
        }
        return result;
    }

    // JSON 格式：逐对提取 "类名": 地址。这是只读静态表，用一个最小扫描而不是
    // 引入 JSON 库——为一个无嵌套结构的扁平映射绑第三方依赖不划算。
    std::size_t position = 0;
    const std::string key = "\"classVtables\"";
    const std::size_t table_at = content.find(key);
    if (table_at == std::string::npos) return result;
    position = content.find('{', table_at);
    if (position == std::string::npos) return result;
    ++position;
    while (position < content.size()) {
        const std::size_t name_begin = content.find('"', position);
        if (name_begin == std::string::npos) break;
        const std::size_t name_end = content.find('"', name_begin + 1);
        if (name_end == std::string::npos) break;
        const std::string name = content.substr(name_begin + 1, name_end - name_begin - 1);
        if (name == "}") break;
        const std::size_t colon = content.find(':', name_end);
        if (colon == std::string::npos) break;
        std::size_t value_begin = colon + 1;
        while (value_begin < content.size() &&
               (content[value_begin] == ' ' || content[value_begin] == '\t' ||
                content[value_begin] == '\n')) {
            ++value_begin;
        }
        // 地址可能带引号，也可能带 0x 前缀。
        bool quoted = false;
        if (value_begin < content.size() && content[value_begin] == '"') {
            quoted = true;
            ++value_begin;
        }
        unsigned long long address = 0;
        // 【必须区分 0x 与纯数字】真实清单（profiles/nte/nte-class-vtables.json）
        // 里的地址是**不带 0x 的十进制**（例如 4569797304 = 0x1106192b8）。
        // 早期这里一律用 %llx 按十六进制解析，把 4569797304 读成 0x4569797304
        // ——放大约 65 倍，于是 4998 条 vtable 地址**全部错误**，任何对象都
        // 匹配不到类，且完全静默。有 0x 前缀才按十六进制，否则按十进制。
        const bool hex_literal =
            value_begin + 1 < content.size() && content[value_begin] == '0' &&
            (content[value_begin + 1] == 'x' || content[value_begin + 1] == 'X');
        const char* number_begin = content.c_str() + value_begin;
        const int consumed = hex_literal ? std::sscanf(number_begin, "%llx", &address)
                                         : std::sscanf(number_begin, "%llu", &address);
        if (consumed != 1) break;
        result.emplace_back(static_cast<std::uintptr_t>(address) + slide, name);
        const std::size_t value_end = content.find(quoted ? '"' : ',', value_begin);
        position = value_end == std::string::npos ? content.size() : value_end + 1;
        // 遇到下一个对象键之前若已到表尾，跳出。
        if (content.find('"', position) == std::string::npos) break;
    }
    return result;
}

// 探测线程主体。
void ProbeWorker(RuntimeState& state, std::filesystem::path profile_path, std::filesystem::path vtable_path,
                 anomaly::ProfileResolutionSnapshot resolution,
                 std::shared_ptr<anomaly::macos::BackendWorkBudget> budget) {
    // 1. 读 Profile。缺少 profile 直接失败，不退回硬编码偏移。
    const auto profile_result = LoadBuildProfile(profile_path);
    if (!profile_result.profile.has_value()) {
        RecordError(state, "build profile could not be loaded");
        return;
    }
    const BuildProfile& profile = *profile_result.profile;
    AppendProbeLog(OS_LOG_TYPE_DEBUG, "profile loaded: %s", profile_path.string().c_str());

    // Reuse the adapter's validated symbols. Startup never scans the code section again.
    const auto* objects_symbol = resolution.FindSymbol("ue5.GObjects");
    const auto* world_symbol = resolution.FindSymbol("ue5.GWorld");
    const auto* names_symbol = resolution.FindSymbol("ue5.FNamePool");
    if (objects_symbol == nullptr || !objects_symbol->Available() ||
        world_symbol == nullptr || !world_symbol->Available() ||
        names_symbol == nullptr || !names_symbol->Available()) {
        RecordError(state, "adapter globals unavailable for memory probe");
        return;
    }
    const auto gobjects = objects_symbol->address;
    const auto gworld = world_symbol->address;
    const auto fname_pool = names_symbol->address;
    AppendProbeLog(OS_LOG_TYPE_DEBUG, "adapter globals: gobjects=%#lx gworld=%#lx fnamepool=%#lx",
                   (unsigned long)gobjects, (unsigned long)gworld, (unsigned long)fname_pool);

    // 3. 填 ProbeConfig。
    ProbeConfig config;
    config.gobjects_address = gobjects;
    config.image_slide = static_cast<std::uintptr_t>(_dyld_get_image_vmaddr_slide(0));
    // 布局映射集中在 BuildProbeConfigFromLayout 一处（与 profile 键名一一对应），
    // 这里不重复维护第二份映射表。
    std::vector<std::pair<std::string, std::uintptr_t>> layout_values;
    layout_values.reserve(profile.layout.size());
    for (const auto& [key, value] : profile.layout) {
        layout_values.emplace_back(key, static_cast<std::uintptr_t>(value));
    }
    config = BuildProbeConfigFromLayout(gobjects, config.image_slide, layout_values);
    config.gworld_address = gworld;
    config.fname_pool_address = fname_pool;
    config.class_vtables = LoadVtables(vtable_path, config.image_slide);

    // 4. 轮询等引擎就绪。Initialize 内部会校验布局合理性，未就绪时返回 false。
    auto probe = std::make_unique<MemoryProbe>(config);
    // 轮询等引擎就绪。每轮都重新读对象数组：引擎未就绪时 items 指针可能是
    // 垃圾值（实测见过 0xd49682b3fff1ca1），Initialize 内部有校验会拒绝。
    //
    // 【为什么要记过程日志】真机上「等 8 分钟都没就绪」和「第 3 秒就绪」
    // 是完全不同的故障，但最后都只看得到一行 Ready/Timeout。记录「第几轮、
    // 读到了什么」才能区分「引擎一直没初始化」和「布局读错了」。
    bool ready = false;
    for (int round = 0; round < kEnginePollRounds; ++round) {
        if (state.WaitForBudget(*budget)) return;
        if (probe->Initialize()) {
            ready = true;
            if (round > 0) {
                AppendProbeLog(OS_LOG_TYPE_DEBUG, "engine ready after %d rounds (%.0fs)", round + 1,
                               (round + 1) * static_cast<double>(kEnginePollInterval.count()));
            }
            break;
        }
        // 每 15 轮（30 秒）记一次进度，避免 240 轮刷 240 行。
        if (round % 15 == 0) {
            AppendProbeLog(OS_LOG_TYPE_DEBUG, "waiting for engine: round=%d object_count=%u", round,
                           probe->ObjectCount());
        }
        if (state.WaitUntil(std::chrono::steady_clock::now() + kEnginePollInterval)) return;
    }
    if (!ready) {
        RecordError(state, "engine did not become ready before timeout");
        return;
    }
    state.ready.store(true);
    state.object_count.store(probe->ObjectCount());
    AppendProbeLog(OS_LOG_TYPE_DEBUG, "engine ready: object_count=%u vtable_entries=%zu",
                   probe->ObjectCount(), config.class_vtables.size());

    // 5. 周期性采集并发布 ESP。
    //
    // 【为什么由本文件发布，而不是 esp_writer 插件】esp_writer 依赖
    // `anomaly.nte.entities` 服务，而该服务要求 framework_hook_ready
    //（见 ue5_nte_adapter.cpp 的 ServiceAvailableForPublication）。macOS 上
    // inline hook 游戏 __TEXT 被内核禁止，framework_hook_ready 恒为 false，
    // 因此那个服务永远不会发布，esp_writer 永远不会工作。
    //
    // 本文件走另一条路：自己读 GWorld 拿相机、自己沿反射链取实体、自己投影。
    // 不改游戏任何代码，因此不受 hook 限制。两条路的产物同构（同一个
    // /aurora_esp_v1 协议），下游 AuroraDrive 浮层无法区分也不需要区分。
    //
    // 【与 esp_writer 的关系】两者不会同时存在：macOS 上 esp_writer 加载不到
    // entities 服务，它自己的 Load 会失败退出，不会与这里抢写通道。
    const std::vector<std::string> kSelfClasses = {"AHTPlayerCharacter"};
    const std::vector<std::string> kVehicleClasses = {"AHTVehicle010Pawn", "AHTChaseCar",
                                                      "AHTPoliceCar"};
    // 以下三组类名全部取自 profile 的 nte-class-vtables.json（由 `nm` 的 __ZTV 符号生成），
    // 也就是 MemoryProbe::ClassOf 能反查到的名字集合。FindObjectsByClass 走精确类名比较，
    // 清单里没有的名字写了也永远不会命中，所以新增类名必须同时出现在清单里。
    //
    // 行人：AI 角色 / 怪物 / 普通 NPC / 人群 NPC / 同伴。这是能在世界坐标上移动、
    // 对驾驶构成实际碰撞风险的非车辆对象。
    const std::vector<std::string> kPedestrianClasses = {
        "AHTAICharacter",  "AHTMonsterCharacter",  "AHTMonsterCharacter_Sub",
        "AHTNPCCharacter", "AHTCrowdCharacter_NPC", "AHTCompanionCharacter"};
    // 物品：掉落箱 / 各类宝箱 / 随机物品 / 任务物品。
    const std::vector<std::string> kItemClasses = {
        "AHTMonsterDropBoxActor",    "AHTPointTreasureBoxActor", "AHTSpecialTreasureBoxActor",
        "AHTStaticTreasureBoxActor", "AHTTreasureBoxActor",      "AHTRandomItemActor",
        "AHTHeistMissionItemActor"};
    // 危险物：追车路障（含警方变体）、路上的损毁车辆、异象魔盒——这些是驾驶时
    // 真正需要提前规避的静态/准静态障碍。符号表里的 AHTLaserActor / AHTTornadoActor
    // 疑为小游戏场景道具，语义未证实，先不收，避免在浮层上画出一堆无效框。
    const std::vector<std::string> kHazardClasses = {
        "AHTChaseObstacle",           "AHTChaseObstacleBase",
        "AHTChaseObstacle_Police",    "AHTChaseObstacle_PoliceCar",
        "AHTChaseObstacle_PoliceCarWithPolice", "AHTBrokenVehicleBase",
        "AHTMagicBoxAnomaly"};
    std::vector<esp::Entity> entities;
    entities.reserve(esp::kMaxEntities);

    std::vector<std::string> all_classes;
    for (const auto* classes : {&kSelfClasses, &kVehicleClasses, &kPedestrianClasses, &kItemClasses, &kHazardClasses})
        all_classes.insert(all_classes.end(), classes->begin(), classes->end());
    using Clock = std::chrono::steady_clock;
    auto next_publish = Clock::now();
    auto last_camera_error = Clock::time_point::min();
    auto last_pawn_error = Clock::time_point::min();
    std::uint32_t velocity_tick = 0;
    // 【临时诊断（写入侧坐标冻结调查）】周期计数，仅给 esp-diag 行用，
    // live test 定案后随诊断块一起移除。
    std::uint64_t diagnostic_cycle = 0;
    while (!state.WaitUntil(next_publish) && !state.WaitForBudget(*budget)) {
        next_publish += kPublishInterval * (1 + (Clock::now() - next_publish) / kPublishInterval);
        const anomaly::macos::BackendWorkBudget::Sample sample(*budget);
        state.object_count.store(probe->ObjectCount());
        entities.clear();

        // 相机每轮重新读：位置/朝向随玩家移动变化，缓存住会画错位置。
        MemoryProbe::CameraView camera;
        std::string camera_reason;
        if (!probe->ReadCameraView(camera, &camera_reason)) {
            state.camera_failures.fetch_add(1);
            RecordReason(state, camera_reason.c_str());
            const auto checked_at = Clock::now();
            if (last_camera_error == Clock::time_point::min() || checked_at - last_camera_error >= std::chrono::seconds(20)) {
                AppendProbeLog(OS_LOG_TYPE_ERROR, "camera unavailable: %s", camera_reason.c_str());
                last_camera_error = checked_at;
            }
            continue;
        }

        const auto objects_by_class = probe->FindObjectsByClasses(all_classes, 32);

        // 当前被操控的 Pawn。每轮重新读：换人瞬间指针会切换，缓存会框错角色。
        // 读不到时保持 0，SELF 过滤退回旧行为（框全部 AHTPlayerCharacter），
        // 保证链路故障时浮层「多框」而不是「无框」——无框是更隐蔽的数据丢失。
        const std::uintptr_t active_pawn = probe->ReadActivePawnAddress();
        if (active_pawn == 0) {
            state.pawn_failures.fetch_add(1);
            const auto checked_at = Clock::now();
            if (last_pawn_error == Clock::time_point::min() ||
                checked_at - last_pawn_error >= std::chrono::seconds(20)) {
                AppendProbeLog(OS_LOG_TYPE_ERROR,
                                "active pawn unavailable; boxing all SELF candidates");
                last_pawn_error = checked_at;
            }
        }

        // Keep the existing velocity source and fallback, without enumerating
        // properties or formatting a diagnostic record in the sampling loop.
        if (++velocity_tick % 10 == 0) {
            for (const auto& class_name : kSelfClasses) {
                const auto found = objects_by_class.find(class_name);
                if (found == objects_by_class.end() || found->second.empty()) continue;
                // 速度必须取自当前被操控的 Pawn：编队常驻实例化后 front()
                // 可能是任何队友，速度与 SELF 框选人不一致会污染 RL 的
                // reward 信号。active_pawn 为 0 时回退第一个候选（旧行为），
                // 保证链路故障时速度信号不消失。
                const auto self = active_pawn != 0 ? active_pawn
                                                   : found->second.front().address;
                auto velocity = probe->ReadProperty(self, "Velocity");
                if (velocity.kind != PropertyValue::Kind::kVector3) {
                    const auto movement = probe->ReadProperty(self, "CharacterMovement");
                    if (movement.kind == PropertyValue::Kind::kObjectPtr && movement.object_ptr)
                        velocity = probe->ReadProperty(movement.object_ptr, "Velocity");
                }
                if (velocity.kind == PropertyValue::Kind::kVector3) {
                    const auto& vector = velocity.vector;
                    state.self_speed_cm_s.store(std::sqrt(vector[0] * vector[0] + vector[1] * vector[1] + vector[2] * vector[2]));
                }
            }
        }

        // 可见性与尺寸下限。ProjectEntity 只保证「不完全出屏（含 0.5 屏余量）」，
        // 于是屏幕外整条框和极小退化框也会进通道——自车在相机附近时实测出现过
        // y=-0.38、w=0.0006 这种值。这里再收紧一次：包围盒必须与屏幕相交，
        // 且不低于最小像素比例（1080p 下 h>=2px、w>=1px）。阈值放在调用点而不是
        // ProjectEntity 里，避免改变已冻结的投影输出语义。
        constexpr float kMinBoxHeight = 0.0020f;
        constexpr float kMinBoxWidth = 0.0009f;
        const auto is_visible_entity = [](const esp::Entity& entity) {
            if (!std::isfinite(entity.x) || !std::isfinite(entity.y) ||
                !std::isfinite(entity.width) || !std::isfinite(entity.height)) {
                return false;
            }
            if (entity.height < kMinBoxHeight || entity.width < kMinBoxWidth) return false;
            // 与 [0,1]² 的屏幕区域必须有正面积重叠。
            return entity.x + entity.width > 0.0f && entity.x < 1.0f &&
                   entity.y + entity.height > 0.0f && entity.y < 1.0f;
        };

        // 【临时诊断】首个成功读到世界坐标的实体（每周期重置）。用于在
        // esp-diag 行里同时观察「实体世界坐标」与「投影结果」是否随场景变化。
        float first_world[3]{};
        std::uintptr_t first_world_actor = 0;
        bool have_first_world = false;
        const auto collect = [&](const std::vector<std::string>& classes,
                                 esp::Category category, const char* label,
                                 std::uintptr_t only_address = 0) {
            for (const auto& class_name : classes) {
                // 不用「空桶兜底」的函数级静态：Core 是手工映射运行的，
                // 函数级动态初始化局部静态会被禁止（见 AGENTS.md 的 TLS 约束）。
                const auto found = objects_by_class.find(class_name);
                if (found == objects_by_class.end()) continue;
                for (const auto& object : found->second) {
                    // only_address 非零时只收地址精确匹配的对象。SELF 用它
                    // 从整支编队里挑出被操控的那一个。
                    if (only_address != 0 && object.address != only_address) continue;
                    if (entities.size() >= esp::kMaxEntities) return;
                    float world[3]{};
                    if (!probe->ReadWorldLocation(object.address, world)) continue;
                    if (!have_first_world) {
                        first_world[0] = world[0];
                        first_world[1] = world[1];
                        first_world[2] = world[2];
                        first_world_actor = object.address;
                        have_first_world = true;
                    }
                    esp::Entity entity;
                    if (!ProjectEntity(camera, world, category, label, entity)) continue;
                    if (!is_visible_entity(entity)) continue;
                    entities.push_back(entity);
                }
            }
        };
        // SELF 只框当前被操控的角色：异环把整支编队（4 人）都实例化为
        // AHTPlayerCharacter 常驻世界（EquipmentManager Phase A 取证亦证实），
        // 按类名收集会全部命中。active_pawn 为 0 表示链路读不到，
        // 此时退回旧行为框全部候选，由上面的限频日志暴露原因。
        collect(kSelfClasses, esp::Category::kSelfVehicle, "SELF", active_pawn);
        collect(kVehicleClasses, esp::Category::kVehicle, "VEHICLE");
        collect(kPedestrianClasses, esp::Category::kPedestrian, "NPC");
        collect(kItemClasses, esp::Category::kItem, "ITEM");
        collect(kHazardClasses, esp::Category::kHazard, "HAZARD");

        // 【临时诊断（写入侧坐标冻结调查）】每周期打印相机 POV、active pawn、
        // 首个实体的世界坐标与首个投影框。stderr 之外同时走 os_log（公开级别），
        // GUI 启动丢 stderr 时可用 log stream 兜底。定案后整块移除。
        {
            char first[128] = "none";
            if (have_first_world) {
                std::snprintf(first, sizeof(first), "actor=%#lx world=(%.1f,%.1f,%.1f)",
                              static_cast<unsigned long>(first_world_actor), first_world[0],
                              first_world[1], first_world[2]);
            }
            char box[64] = "box=<none>";
            if (!entities.empty()) {
                std::snprintf(box, sizeof(box), "box=(%.4f,%.4f,%.4f,%.4f)", entities[0].x,
                              entities[0].y, entities[0].width, entities[0].height);
            }
            char line[512];
            const int written = std::snprintf(
                line, sizeof(line),
                "[esp-diag] cycle=%llu pawn=%#lx cam=(%.1f,%.1f,%.1f) rot=(%.1f,%.1f,%.1f) "
                "fov=%.1f ents=%zu %s %s",
                static_cast<unsigned long long>(diagnostic_cycle),
                static_cast<unsigned long>(active_pawn), camera.location[0],
                camera.location[1], camera.location[2], camera.rotation[0],
                camera.rotation[1], camera.rotation[2], camera.fov_degrees, entities.size(),
                first, box);
            if (written > 0) {
                std::fprintf(stderr, "%s\n", line);
                std::fflush(stderr);
                os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_INFO, "%{public}s", line);
            }
        }
        ++diagnostic_cycle;

        const std::uint32_t flags = (1u << 1);  // kFlagReflectionReady
        if (probe->PublishEspEntities(entities, flags) > 0) {
            state.published_frames.fetch_add(1);
            state.last_publish_ms.store(NowMs());
            RecordReason(state, "publishing ESP");
        }
    }
}

}  // namespace


// 启动探测运行时。幂等：重复调用只起一个线程。
// 返回 false 表示前置条件缺失（此时 last_error 里有原因）。
bool StartMemoryProbeRuntime(std::filesystem::path profile_directory,
                             std::filesystem::path vtable_path,
                             anomaly::ProfileResolutionSnapshot resolution,
                             std::shared_ptr<anomaly::macos::BackendWorkBudget> budget) {
    std::lock_guard lock(probe_lifetime);
    auto* state = StateLocked();
    if (state == nullptr) return false;
    if (state->started.load()) return true;

    std::filesystem::path profile_path = profile_directory / kProfileFileName;
    if (!std::filesystem::exists(profile_path)) {
        RecordError(*state, "profile file not found");
        return false;
    }
    // vtable 清单缺失不是致命：类识别会降级（vtable 表为空时 find 全部落空），
    // 但对象枚举与按偏移读属性仍然可用。
    state->stop.store(false);
    state->ready.store(false);
    state->camera_failures.store(0);
    state->published_frames.store(0);
    state->last_publish_ms.store(0);
    state->worker = std::async(std::launch::async, ProbeWorker, std::ref(*state),
                               std::move(profile_path), std::move(vtable_path), std::move(resolution), std::move(budget));
    state->started.store(true);
    return true;
}

// Join the publisher before a later session resets its stop flag.
void StopMemoryProbeRuntime() {
    std::lock_guard lock(probe_lifetime);
    if (auto* state = StateLocked()) state->Stop();
}

// 查询运行时状态（诊断/UI 用）。
MemoryProbeRuntimeStatus QueryMemoryProbeRuntime() {
    std::lock_guard lock(probe_lifetime);
    const auto* state = StateLocked();
    if (state == nullptr) return {};
    MemoryProbeRuntimeStatus status;
    status.started = state->started.load();
    status.ready = state->ready.load();
    status.object_count = state->object_count.load();
    std::scoped_lock reason_lock(state->reason_mutex);
    status.last_error = state->last_error;
    return status;
}

}  // namespace ue5mem
