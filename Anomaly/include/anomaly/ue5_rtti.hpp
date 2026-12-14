#pragma once

// 通过 vtable 指针识别 UE 对象类型（macOS 版《异环》）。
//
// 为什么需要这条路径：Windows 版 Anomaly 靠 pattern scan 找 GUObjectArray，再解析
// FNamePool 拿类名。macOS 版二进制保留了完整符号表，但运行时 nm 报出来的
// _GUObjectArray 地址读出来是 ICU 字符串——符号表与运行时布局不可信。而 vtable
// 地址是编译期常量，运行时等于「vmaddr + dyld slide」，既不需要解析名字池，也不受
// UObject 内部布局版本差异影响，是 macOS 上更稳的类识别入口。
//
// 三个关键事实来自对二进制的静态核对（见 .local/rtti/verify_vtable.py）：
// 1) 游戏以 -fno-rtti 编译：AHT/UHT 类没有任何 __ZTI 符号，vtable 的 +0 槽
//    (offset_to_top) 与 +8 槽 (typeinfo) 恒为 0。所以不能靠 typeinfo 反查类名，
//    只能靠「vtable 地址 → 类名」映射表。
// 2) 对象首字存的是 **vtable 起始地址 + 16**，不是 vtable 起始地址。
//    这是 Itanium ABI 的固定布局：__ZTV 符号处先放两个 0（offset_to_top 与
//    typeinfo 槽），第一个虚函数在 +16；编译器在构造对象时写入的是 &vtable[2]。
//    用最小 C++ 程序反汇编实测确认（clang++ -fno-rtti -O0）：
//        __ZTV7Derived:  .quad 0
//                        .quad 0
//                        .quad __ZN7Derived1aEv      <- +16 才是第一个虚函数
//        构造处:         add x8, x8, #16             <- 对象首字 = _ZTV+16
//    所以查表时必须把对象首字减 16 再比。上一版按「对象首字 == _ZTV」建键是错的，
//    会导致所有对象都识别不出类（与运行日志里 AHTPlayerCharacter not found 吻合）。
//    kDefaultVTableAddressOffset 把这个 +16 显式化，而不是散落在调用点。
// 3) vtable 槽里是 LC_DYLD_CHAINED_FIXUPS 编码的指针（低 36 位是镜像内偏移），
//    静态分析时才需要解码；运行时内存里的槽已经是解好的绝对地址。
//
// vtable 地址属于「游戏相关的兼容数据」，按 AGENTS.md 的要求不能硬编码在代码里，
// 必须由调用方（Profile / 配置）提供。本模块只负责加载、校验和查表。

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace anomaly {

// 一个类的 vtable 描述。address 是未加 slide 的静态 vmaddr（即 nm 输出的地址）。
struct ClassVTableEntry {
    std::string class_name;
    std::uintptr_t address{};
};

// 对象首字所在偏移的候选。0 是 UE 的常规布局（UObject 起手就是 vtable 指针）；
// 其余候选用于在偏移 0 读到的值明显不合法时做诊断——只记录，不猜测性采用。
inline constexpr std::size_t kClassVTableOffsetCandidates[] = {0, 8, 16};

// 对象首字（vptr）与 __ZTV 符号地址之间的固定差值。
// 见文件头事实 2：Itanium ABI 把两个 0 放在 __ZTV 起始处，对象首字指向 +16。
// 表里的地址取自 nm 的 __ZTV 符号，所以查表前要减去本值。
inline constexpr std::uintptr_t kDefaultVTableAddressOffset = 16;

// vtable 表加载结果。为什么单独用结构而不是抛异常：表缺失是「功能降级」而不是
// 致命错误——Runtime 仍应继续运行，只是类识别不可用。
struct ClassVTableTable {
    std::vector<ClassVTableEntry> entries;
    // 数据文件声明的 vptr 相对 __ZTV 的偏移；文本格式没有这项，取默认 16。
    std::uintptr_t vptr_offset{kDefaultVTableAddressOffset};
    // 加载阶段跳过的行及其原因，供诊断输出；不静默丢弃坏数据。
    std::vector<std::string> rejected_lines;
    std::string error;
};

// 从一个「每行一条」的清单文本解析 vtable 表。
//
// 期望格式（空白分隔）：
//   0x0000000111f71b50 AHTCharacter
// 兼容 nm 的原始三列输出（地址 类型 符号名），符号名按 Itanium 规则拆出类名。
// 空行与 # 开头行忽略。同一地址重复出现视为数据冲突并拒绝后者——两个类共用
// 一个 vtable 一定是清单错误，静默接受会让识别结果随机。
ClassVTableTable ParseClassVTableTable(std::string_view text);

// 从文件读取并解析。自动识别格式：
//   - JSON（profiles/nte/nte-class-vtables.json，见 ParseClassVTableJson）
//   - 纯文本（每行「地址 类名」或 nm 三列，见 ParseClassVTableTable）
// 用首字符判断而不是看扩展名：文件可能被改名或不带后缀。
// file_path 为空或不可读时返回带 error 的空表。
ClassVTableTable LoadClassVTableTable(const std::string& file_path);

// 解析 profile 里的类 vtable JSON：
//   { "vptrOffsetFromZTV": 16, "classVtables": { "AHTCharacter": 4581090xx, ... } }
// 地址是十进制或十六进制整数（JSON 里不写 0x，故按无符号整数读）。
// vptrOffsetFromZTV 通过 vptr_offset 输出，供调用方构造索引时使用。
// 只做结构校验（键必须是合法类名、地址必须非零），不做猜测性修复。
ClassVTableTable ParseClassVTableJson(std::string_view text,
                                      std::uintptr_t& vptr_offset);

// 已加 slide 的查找表。构建后只读，可在多线程下并发查询。
class ClassVTableIndex {
public:
    // slide 是本镜像的 dyld slide（_dyld_get_image_vmaddr_slide）。
    // 传 0 表示地址已是运行地址（静态分析场景）。
    //
    // vtable_offset 是「对象首字 - __ZTV 符号地址」的差值，默认 16（见事实 2）。
    // 之所以做成参数而不是写死：若某个构建改回 offset_to_top 布局或用了不同 ABI，
    // 只需调这里；同时让单元测试能用 0 构造贴近 nm 语义的表。
    explicit ClassVTableIndex(
        const ClassVTableTable& table,
        std::uintptr_t slide,
        std::uintptr_t vtable_offset = kDefaultVTableAddressOffset);

    // 由对象首字（vptr）得到类名；未命中返回 nullptr。
    // 内部会先减去 vtable_offset 再与表内 __ZTV 地址比较。
    const std::string* FindClassName(std::uintptr_t object_vptr) const noexcept;

    // 该地址是否落在某条目的 ±kDistanceSlack 内（同样按 vptr 语义解释）。
    // 用于判断读到的值「像不像」一个已知 vtable——引擎未就绪时读到的是随机垃圾
    // （实测 0xd49682b3fff1ca1 这类值），精确匹配会全部落空，用邻域判断可以区分
    // 「指针错位」与「根本不是指针」。
    std::optional<std::uintptr_t> FindNearestEntry(std::uintptr_t object_vptr) const noexcept;

    // 由类名反查该类的 __ZTV 运行地址（已加 slide）。属性反射用它把
    // 「已知类名」变成「可读的 UClass 对照信息」；找不到返回 0。
    std::uintptr_t FindVTableByName(std::string_view class_name) const noexcept;

    // 按 __ZTV 起始地址（不是 vptr）取类名。FindNearestEntry 返回的就是这种地址，
    // 单独开一个入口避免调用方再做 -vtable_offset 的二次换算。
    const std::string* FindClassNameByVTable(std::uintptr_t vtable_address) const noexcept;

    std::size_t size() const noexcept { return entries_.size(); }
    std::uintptr_t slide() const noexcept { return slide_; }
    std::uintptr_t vtable_offset() const noexcept { return vtable_offset_; }

    // 邻域容差。vtable 之间最小间距在静态度量中是 0xc0（实测），所以 8 不会跨类。
    // 为什么只给 8 而不是更大：容差的作用是容忍「指针指向 vtable 内某个槽」的单槽
    // 错位；如果给到 16 以上，就会把「忘了减 vtable_offset」这种系统性 ABI 偏差
    // 悄悄匹配上——那正是会让整条链路静默失效却测试全绿的错法。
    static constexpr std::uintptr_t kDistanceSlack = 8;

private:
    struct ResolvedEntry {
        std::uintptr_t vtable{};
        std::string class_name;
    };
    std::vector<ResolvedEntry> entries_;
    // 按类名排序的索引，供 FindVTableByName 二分；与 entries_ 指向同一批条目。
    std::vector<const ResolvedEntry*> by_name_;
    std::uintptr_t slide_{};
    std::uintptr_t vtable_offset_{kDefaultVTableAddressOffset};
};

// 一次对象识别的结果。
struct ObjectClassProbe {
    bool is_identified{};
    std::size_t vtable_offset{};   // 命中的对象内偏移（0/8/16）
    std::uintptr_t vtable{};       // 归一到 __ZTV 起始地址（已减去 vptr 偏移）
    std::uintptr_t object_vptr{};  // 对象首字原值，便于诊断
    std::string class_name;
    // 各候选偏移读到的原始值，便于诊断「偏移 0 是不是 vtable」。
    std::vector<std::uintptr_t> raw_words;
};

// 给定对象地址，读出首字并查表判断类。
//
// read_word 回调把「读一个指针」这件事留给调用方：Runtime 内用
// ue5mem::ReadMemoryInto（自身地址空间，不用 task_for_pid），静态验证工具可以
// 换成读文件。回调返回 false 表示地址不可读。
//
// 行为约定（不是防御性兜底，而是这条路径的固有故障模型）：
// 引擎未就绪时对象指针本身可能非空但指向垃圾，所以先按偏移 0 精确匹配；
// 不中再看 ±kDistanceSlack 邻域；仍不中则依次尝试 8/16 偏移。全部失败就返回
// is_identified=false 并保留 raw_words，绝不返回猜测的类名。
using ReadPointerFn = bool (*)(void* context, std::uintptr_t address, std::uintptr_t* value);

ObjectClassProbe IdentifyObjectClass(
    std::uintptr_t object,
    const ClassVTableIndex& index,
    ReadPointerFn read_pointer,
    void* context);

// ---------------------------------------------------------------------------
// 属性反射读取
// ---------------------------------------------------------------------------
//
// 为什么要自己走反射而不是硬编码偏移：Velocity 这类属性在 UHTPlayerCharacter 上
// 的真实偏移随构建变化，只有从 FProperty 里读出来的 offset_internal 才是当日有效值。
//
// 所有结构偏移都由调用方从 Profile 传入，代码不写死任何数字。这与 AGENTS.md
// 「offset 只能放 Profile」一致，也让同一份代码能跑 Windows 与 macOS 两种布局。

// 反射所需的全部 layout 偏移。缺失任意一项都视为「反射不可用」而不是猜默认值。
struct ClassReflectionLayout {
    std::uintptr_t object_class{};        // object.class      对象 → UClass*
    std::uintptr_t ustruct_super{};       // ustruct.superStruct
    std::uintptr_t ustruct_property{};    // ustruct.propertyLink（FField 链头）
    std::uintptr_t ffield_next{};         // ffield.next
    std::uintptr_t ffield_name{};         // ffield.name（FName id）
    std::uintptr_t ffield_class{};        // ffield.class
    std::uintptr_t ffield_class_name{};   // ffieldClass.name
    std::uintptr_t fproperty_offset{};    // fproperty.offsetInternal
    std::uintptr_t fproperty_element{};   // fproperty.elementSize
    std::uintptr_t fstruct_struct{};      // fstructProperty.struct（仅 StructProperty 有效）
};

// 一个已解析的属性。
struct ReflectedProperty {
    std::string name;
    std::string type;         // 如 "StructProperty" / "FloatProperty"
    std::int32_t offset{};    // 对象内偏移
    std::int32_t element_size{};
    // StructProperty 指向的 UScriptStruct，供继续解 Vector 之类的子结构。
    std::uintptr_t struct_address{};
    // 解析失败时保留原始 FName id，便于调用方拿名字池自查（0 表示未读到）。
    std::uint32_t name_id{};
    std::uint32_t type_id{};
};

// FName id → 名字。本模块不持有 FNamePool（那是另一层的职责），
// 由调用方注入：Runtime 内用 profile 的 names.* 布局解，测试里给查表函数。
// 返回 false 表示该 id 解析不出名字（名字池未就绪/越界），调用方应视为未命中。
using ResolveFNameFn = bool (*)(void* context, std::uint32_t name_id, std::string& out);

// 反射遍历的边界。属性链理论上可以很长，但 512 已经远超任何真实 UClass；
// 超过说明链被读坏了（例如 offset 不对导致把垃圾当 next），必须停下。
inline constexpr std::size_t kMaximumReflectedProperties = 512;
inline constexpr std::size_t kMaximumClassHierarchyDepth = 64;

// 类层级查询：从 UClass 沿 superStruct 递归。返回深度（含自身），0 表示参数无效。
// 递归深度受限，避免布局错误时把环当成无限父类。
std::size_t WalkClassHierarchy(
    std::uintptr_t uclass,
    const ClassReflectionLayout& layout,
    ReadPointerFn read_pointer,
    void* context,
    std::vector<std::uintptr_t>& hierarchy);

// 在类层级上按名字查属性（子类优先，与 UE 的覆盖语义一致）。
// 找到返回 true 并填 out；没找到返回 false。
bool FindReflectedProperty(
    std::uintptr_t uclass,
    std::string_view property_name,
    const ClassReflectionLayout& layout,
    ReadPointerFn read_pointer,
    void* read_context,
    ResolveFNameFn resolve_name,
    void* name_context,
    ReflectedProperty& out,
    std::vector<std::uintptr_t>* hierarchy_out = nullptr);

// 列出某个类（含父类）的全部属性，用于诊断「属性名到底是什么」。
// 输出顺序为子类属性在前、父类在后。
std::vector<ReflectedProperty> EnumerateReflectedProperties(
    std::uintptr_t uclass,
    const ClassReflectionLayout& layout,
    ReadPointerFn read_pointer,
    void* read_context,
    ResolveFNameFn resolve_name,
    void* name_context);

// 一个 Vector 值（3 个 float）。
struct ReflectedVector3 {
    float x{};
    float y{};
    float z{};
    bool is_finite{};
};

// 按属性名读一个 Vector 值。属性不存在、类型不是 Struct/Vector 或读取失败都返回
// false，并把原因写进 error（带属性名与类名，便于定位是哪一层对不上）。
bool ReadVectorProperty(
    std::uintptr_t object,
    std::string_view property_name,
    const ClassReflectionLayout& layout,
    ReadPointerFn read_pointer,
    void* read_context,
    ResolveFNameFn resolve_name,
    void* name_context,
    ReflectedVector3& out,
    std::string& error);

}  // namespace anomaly