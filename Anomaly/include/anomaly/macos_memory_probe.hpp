#pragma once

// macOS 游戏内存探测/改写模块（进程内运行，注入后调用）。
//
// 【为什么需要单独一层】Windows 版靠 manual map 把 Core 塞进游戏后，由 platform
// 层提供 ReadProcessMemory/WriteProcessMemory；macOS 上不能跨进程（task_for_pid
// 会弹窗），但**注入进来之后**我们已经在游戏进程里，读写自己的地址空间不需要任何
// 授权。所以这一层是「进程内自读自写」的门面，把 UE5 的对象/属性语义封在上层，
// 底层只依赖 ue5mem::ReadMemoryInto / WriteMemory。
//
// 【只签一次架构的落点】本模块所有能力都在运行时通过「符号锚点 + 偏移」定位，
// 不含任何编译期写死的游戏地址。将来换游戏版本、改属性偏移，只需要换 profile
// 或改 vtable 表文件 —— **不需要重新签名主二进制**。这是用户被弹窗折腾三天后
// 定下的硬约束：LC_LOAD_DYLIB 只在首次安装时插一次并重签一次，之后永久复用。
//
// 【为什么符号定位不用 nm 符号表】macOS 版二进制有完整符号表，但 nm 报出来的
// _GUObjectArray 地址读出来是 ICU 字符串（符号表与运行时布局不可信）。唯一可靠
// 的入口是 __text 里的指令锚点：扫描特征码找到指令，再加 addend 反算出全局变量
// 地址。profile 里 ue5.GObjects 的 pattern + addend 就是这么来的。
//
// 【引擎未就绪的判据】构造期读到的指针可能是垃圾值（实测 0xd49682b3fff1ca1 这类），
// 不是 NULL。所以每个指针都要过 IsPlausiblePointer：范围、对齐、且必须落在本进程
// 已映射区域内。只判非空会把垃圾当成有效对象，进而读到错误数据甚至崩进程。

#include "anomaly/esp_channel.h"

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

namespace anomaly::macos {

// 布局结构体刻意**不带默认值**：AGENTS.md 要求扫描签名、对象字段偏移、记录
// 尺寸与步长只能放在 Profile，禁止在代码里留第二份数值副本（哪怕只是默认值）。
// 全部字段由调用方从 Profile 的 layout 段填入，缺失时初始化即失败。

// UE5 对象数组（FChunkedFixedUObjectArray）的运行时布局。
struct ObjectArrayLayout {
    std::uintptr_t items_offset{};
    std::uintptr_t count_offset{};
    std::uintptr_t max_count_offset{};
    std::uintptr_t max_chunks_offset{};
    std::uintptr_t num_chunks_offset{};
    std::uint32_t chunk_size{};
    std::uint32_t item_stride{};
};

// UE 反射遍历（FField 链）所需的布局。
struct ReflectionLayout {
    std::uintptr_t ustruct_super_struct{};
    std::uintptr_t ustruct_property_link{};
    std::uintptr_t ffield_next{};
    std::uintptr_t ffield_class{};
    std::uintptr_t ffield_name{};
    std::uintptr_t fproperty_offset_internal{};
    std::uintptr_t fproperty_array_dim{};
    std::uintptr_t fproperty_element_size{};
    // FStructProperty::Struct —— 指向 UScriptStruct。用它沿反射走进内嵌结构体
    // （例如 FCameraCacheEntry 里的 POV），不需要该结构体的硬编码字段偏移：
    // UScriptStruct 自己的 propertyLink 链就描述了它的字段。
    std::uintptr_t fstruct_property_struct{};
    std::uintptr_t object_class{};
    std::uintptr_t object_name_offset{};
};

// FNamePool 布局。用于把 FField 的 FName 索引解析成属性名字符串。
struct NamePoolLayout {
    std::uintptr_t blocks_offset{};
    std::uint32_t block_bits{};
    std::uint32_t entry_stride{};
    std::uint32_t header_length_shift{};
};

// 一个已识别的对象。
struct ProbeObject {
    std::uintptr_t address{};
    std::string class_name;
};

// 读到的属性值。union 而不是 std::variant：这里只有标量/定长向量，
// 用 union 能让调用方按 kind 直接取字段，不需要 visitor。
struct PropertyValue {
    enum class Kind : std::uint8_t {
        kUnavailable,
        kBool,
        kInt32,
        kUInt32,
        kInt64,
        kFloat,
        kDouble,
        kVector3,   // 3 × float（FVector）
        kRotator,   // 3 × float（FRotator）
        // UObject* 属性（FObjectProperty）。读出来的是**目标对象的地址**，
        // 不是值本身。用于沿指针链取数据：Actor.RootComponent -> RelativeLocation。
        // 校验：非零、8 字节对齐、且落在本进程已映射区（见 IsPlausiblePointer）。
        kObjectPtr,
    };

    Kind kind{Kind::kUnavailable};
    bool bool_value{};
    std::int32_t int32_value{};
    std::uint32_t uint32_value{};
    std::int64_t int64_value{};
    float float_value{};
    double double_value{};
    float vector[3]{};
    // kObjectPtr 时有效：目标 UObject 的地址。
    std::uintptr_t object_ptr{};

    [[nodiscard]] bool Available() const noexcept { return kind != Kind::kUnavailable; }
};

// 玩家/相机链的字段偏移，全部来自 profile 的 layout 段。这些偏移在 macOS
// arm64 真机上实测过（.local/w29_player_chain_final.md），按偏移读链比按属性名
// 反射稳：属性名与反射链在不同平台上不一定对得上。
// 任一字段为 0 表示 profile 没给这个键（少数键如 pov.location、tarray.data 的
// 合法值本身就是 0，所以另用布尔字段记录键是否齐全）。缺键时 ReadCameraView
// 对该跳回退到按属性名反射，两条路都失败才报错——不在这里补默认偏移。
struct CameraChainLayout {
    std::uintptr_t world_game_instance{};
    std::uintptr_t game_instance_local_players{};
    std::uintptr_t local_player_controller{};
    // tarray.* 用来读 LocalPlayers 这个 TArray。data 的合法值就是 0，
    // 所以「键是否齐全」单独用布尔记录，不能靠值判空。
    std::uintptr_t tarray_data{};
    std::uintptr_t tarray_num{};
    bool tarray_offsets_present{};
    // 相机段：Controller -> PlayerCameraManager -> CameraCachePrivate -> POV。
    // pov.location 的合法值同样就是 0（POV 的第一个字段），所以键齐不齐也用
    // 布尔记录。活进程实测：896 / 6544 / 16 / 0 / 24 / 48。
    std::uintptr_t controller_player_camera_manager{};
    std::uintptr_t camera_cache_private{};
    std::uintptr_t camera_cache_pov{};
    std::uintptr_t pov_location{};
    std::uintptr_t pov_rotation{};
    std::uintptr_t pov_fov{};
    bool camera_cache_offsets_present{};
    // AController::Pawn（当前被本地玩家操控的 Actor）。相机链走到的
    // PlayerController 再加这一跳就是「当前角色」——异环会把整支编队都实例化
    // 为 AHTPlayerCharacter 常驻世界，区分「谁在被操控」只能靠这个指针。
    // 缺键时 ReadActivePawnAddress 回退到按属性名反射。
    std::uintptr_t controller_pawn{};
};

// 模块配置。全部来自 profile / 外部文件，代码里不给游戏地址默认值。
struct ProbeConfig {
    // ue5.GObjects 的运行时地址（由符号锚点解析后传入）。
    std::uintptr_t gobjects_address{};
    // 本镜像的 dyld slide。
    std::uintptr_t image_slide{};
    ObjectArrayLayout objects{};
    ReflectionLayout reflection{};
    NamePoolLayout names{};
    // ue5.FNamePool 的运行时地址。为 0 时属性名无法解析（按名字访问不可用）。
    std::uintptr_t fname_pool_address{};
    // ue5.GWorld 的运行时地址（UWorld*）。为 0 时相机定位不可用，
    // ESP 投影随之不可用——但对象枚举与属性读写仍正常。
    // 相机链的入口是 UWorld，没有它就定位不到 PlayerController。
    std::uintptr_t gworld_address{};
    // 玩家/相机链的字段偏移（profile layout 段）。
    CameraChainLayout camera_chain;
    // vtable 表：类名 <-> 静态 vmaddr。为空时类识别不可用（降级，不报错）。
    std::vector<std::pair<std::uintptr_t, std::string>> class_vtables;
    // 对象扫描上限，防止把进程拖死（实测扫 2GB 会被系统 kill）。
    std::uint32_t max_objects_to_scan{2000000};
    // vptr 轮转校验步长 N：每个扫描周期只校验缓存命中的 1/N（默认 8，5Hz 下
    // 每条目约 1.6s 轮到一次完整重验）。地址复用会立即失配重读；代次切换
    // 清空缓存回到全量。这是扫描策略参数而非游戏布局偏移，与
    // max_objects_to_scan 同类，允许代码默认值。
    std::uint32_t scan_validation_stride{8};
};

// 探测模块主体。构造不读内存；Initialize 之后才可以查询。
// 内部查询缓冲与布局缓存非线程安全，仅由发布线程使用。
class MemoryProbe final {
public:
    explicit MemoryProbe(ProbeConfig config);
    ~MemoryProbe();

    MemoryProbe(const MemoryProbe&) = delete;
    MemoryProbe& operator=(const MemoryProbe&) = delete;

    // 解析 GObjects 并校验布局。引擎未就绪时返回 false，调用方应重试。
    // 布局缺项（未从 Profile 填入）也返回 false —— 那属于配置错误，
    // 不是「引擎还没好」，但两者的处理都是「不要继续读内存」。
    bool Initialize();

    [[nodiscard]] bool IsReady() const noexcept { return ready_; }

    // 当前对象数组里的对象总数（UE 的 NumElements）。未就绪返回 0。
    [[nodiscard]] std::uint32_t ObjectCount() const;

    // 按精确类名收集所有实例地址。类名比较是**精确匹配**：
    // 实测用 strstr("PlayerCharacter") 会命中 UHTPlayerCharacterStateDataAsset，
    // 必须用完整类名，否则玩家角色会被错认。
    //
    // 【注意复杂度】每次调用都会重新读一次 GObjects 并从第 0 个对象扫到结尾，
    // 单次约 38.9 万次 ClassOf（每对象一次读 vptr + 一次二分）。需要多个类名时
    // 必须用下面的 FindObjectsByClasses，否则 24 个类名就是 24 次全量遍历。
    [[nodiscard]] std::vector<ProbeObject> FindObjectsByClass(
        std::string_view class_name, std::size_t limit = 4096) const;

    // 批量按精确类名收集：**只读一次 GObjects、只遍历一次对象数组**，按类名分桶。
    // 每个类名各自受 limit_per_class 约束；同一类名内的对象顺序与
    // FindObjectsByClass 完全一致（按对象数组下标升序），因此可以原地替换
    // 「对每个类名各调一次 FindObjectsByClass」的调用点而不改变输出语义。
    // 输入里的空类名被忽略；返回的 map 只包含输入中出现的类名（可能是空桶）。
    [[nodiscard]] std::unordered_map<std::string, std::vector<ProbeObject>>
    FindObjectsByClasses(const std::vector<std::string>& class_names,
                         std::size_t limit_per_class) const;

    // 统计所有 AHT*/UHT* 对象的类名分布，用于确认识别链路是否正常。
    [[nodiscard]] std::vector<std::pair<std::string, std::size_t>> ClassTally(
        std::size_t limit = 64) const;

    // 读取对象的某个属性。属性名精确匹配 FField 的 FName（区分大小写，
    // 与 UE 的 FName 语义一致）。属性不存在或类型未知时返回 kUnavailable。
    [[nodiscard]] PropertyValue ReadProperty(
        std::uintptr_t object, std::string_view property_name) const;

    // 只取属性偏移，不读值。用于调用方在同一帧内多次访问同一属性时避免重复遍历。
    [[nodiscard]] std::optional<std::uintptr_t> FindPropertyOffset(
        std::uintptr_t object, std::string_view property_name) const;

    // 写对象的某个属性。值必须与属性类型兼容，否则返回 false 而不是写垃圾。
    // 只写数据段；目标页若在 __TEXT（maxprot 不含写）直接拒绝。
    bool WriteProperty(
        std::uintptr_t object, std::string_view property_name, const PropertyValue& value);

    // 读取「内嵌结构体属性」里的子字段。
    // 场景：CameraCachePrivate 是内嵌 FCameraCacheEntry（不是指针），它的 POV
    // 字段在这个结构体的反射描述里。用法：
    //   ReadStructField(manager, "CameraCachePrivate", "POV", "Location")
    // 全程走 FStructProperty -> UScriptStruct -> propertyLink，无硬编码偏移。
    // 任一跳失败返回 kUnavailable（不猜偏移、不返回半有效值）。
    [[nodiscard]] PropertyValue ReadStructField(
        std::uintptr_t object, std::string_view struct_name, std::string_view nested_path,
        std::string_view field_name) const;

    // 枚举对象的全部属性名与偏移，供诊断和确认属性是否存在。
    struct PropertyInfo {
        std::string name;
        std::uintptr_t offset{};
        std::uint32_t element_size{};
        // 字段类型名。当前只有「结构体属性」能填（来自 FStructProperty::Struct
        // 指向的 UScriptStruct 的类名）；标量类型名需要解析 FFieldClass，
        // 未实现前留空。非空即可判定「这个字段是内嵌结构体」。
        std::string type_name;
        // 该字段是内嵌结构体时，它的字段（递归一层，用于发现 POV 这类结构）。
        // 非结构体字段为空。
        std::vector<std::string> nested_fields;
    };
    [[nodiscard]] std::vector<PropertyInfo> EnumerateProperties(std::uintptr_t object) const;

    // 相机位姿。由 ReadCameraView 填充；valid=false 表示未取到（调用方必须跳过投影）。
    struct CameraView {
        bool valid{};
        float location[3]{};   // 世界坐标
        float rotation[3]{};   // FRotator：Pitch / Yaw / Roll（度）
        float fov_degrees{};
    };

    // 沿反射链定位游戏相机：UWorld -> OwningGameInstance -> PlayerController
    //                    -> PlayerCameraManager -> CameraCachePrivate.POV
    // 全程走属性名（引擎类型定义，稳定），不硬编码任何结构体偏移。
    // 任一跳失败返回 false 并填写 reason（不猜、不返回半有效值）。
    bool ReadCameraView(CameraView& out, std::string* reason = nullptr) const;

    // 沿与相机链相同的前三跳（GWorld -> GameInstance -> LocalPlayer ->
    // PlayerController）再读 controller.pawn，返回当前被本地玩家操控的
    // Pawn 地址。这是「编队 4 个 AHTPlayerCharacter 里谁在被操控」的唯一
    // 可靠判据（游戏自身语义：AHTPlayerController::GetPlayerCharacter）。
    // 任一跳失败返回 0，调用方应回退到旧行为（框全部 SELF 候选）而不是
    // 用猜的指针过滤。
    [[nodiscard]] std::uintptr_t ReadActivePawnAddress() const;

    // 读对象的世界坐标（Actor 的 RootComponent + RelativeLocation，或直接字段）。
    // 找不到坐标时返回 false，调用方应跳过该对象而不是画在 (0,0)。
    bool ReadWorldLocation(std::uintptr_t object, float out[3]) const;

    // 把一批实体写进 ESP 共享内存通道。返回实际写入条数。
    // 通道未创建时返回 0（读端会按自己的超时降级，不需要这里报错）。
    std::size_t PublishEspEntities(
        const std::vector<esp::Entity>& entities, std::uint32_t flags) const;

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
    bool ready_{};
};

// 便捷入口：从 profile 的 layout map 构造。layout 键名与 profile JSON 一致
// （点分命名），缺失的键用结构体默认值。这样 profile 演进时不需要改本文件。
[[nodiscard]] ProbeConfig BuildProbeConfigFromLayout(
    std::uintptr_t gobjects_address,
    std::uintptr_t image_slide,
    const std::vector<std::pair<std::string, std::uintptr_t>>& layout_values);


// 世界坐标 → 屏幕归一化坐标（左上原点，y 向下）。
//
// 【为什么是自由函数而不是 MemoryProbe 的成员】它是纯数学：只依赖相机位姿和
// 一个世界点，不读内存、不依赖探测状态。暴露出来才能用独立几何用例验证——
// 投影算错会让框画到完全错误的位置，而这种错误在真机上很难和「没读到数据」
// 区分开。返回 false 表示点在相机后方（depth < 1cm）或数值不可用。
[[nodiscard]] bool ProjectPointToScreen(const anomaly::macos::MemoryProbe::CameraView& camera,
                                        const float world[3], float out[2], float& out_depth);

// 把一个实体的世界坐标投影成 2D 包围盒（esp::Entity 的 x/y/width/height）。
// 用中心点与头顶（+180cm）两点定位，宽度按高度比例估算。
// 完全在屏幕外（含 0.5 屏余量）时返回 false，调用方应跳过该实体。
[[nodiscard]] bool ProjectEntity(const anomaly::macos::MemoryProbe::CameraView& camera,
                                 const float world[3], anomaly::esp::Category category,
                                 const char* label, anomaly::esp::Entity& out);

}  // namespace anomaly::macos
