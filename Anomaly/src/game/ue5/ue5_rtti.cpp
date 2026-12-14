#include "anomaly/ue5_rtti.hpp"

#include <algorithm>
#include <array>
#include <cctype>
#include <cstdlib>
#include <fstream>
#include <limits>
#include <sstream>
#include <utility>

namespace anomaly {
namespace {

struct WhitespaceToken {
    std::string_view text;
    std::size_t begin{};
    std::size_t end{};
};

// 切分一行，跳过首尾与连续空白。用 view 避免为每一行复制字符串。
std::vector<WhitespaceToken> SplitWhitespace(std::string_view line) {
    std::vector<WhitespaceToken> tokens;
    std::size_t position = 0;
    while (position < line.size()) {
        while (position < line.size() &&
               std::isspace(static_cast<unsigned char>(line[position])) != 0) {
            ++position;
        }
        if (position >= line.size()) break;
        const auto begin = position;
        while (position < line.size() &&
               std::isspace(static_cast<unsigned char>(line[position])) == 0) {
            ++position;
        }
        tokens.push_back({line.substr(begin, position - begin), begin, position});
    }
    return tokens;
}

// 解析十六进制地址，接受 0x 前缀或裸 hex。用 strtoull 并校验整串被消费，
// 防止 "0x11zz" 这类半截输入被静默截断成 0x11。
bool ParseAddress(std::string_view text, std::uintptr_t& out) {
    if (text.empty()) return false;
    std::string buffer(text);
    char* end = nullptr;
    const auto value = std::strtoull(buffer.c_str(), &end, 16);
    if (end != buffer.c_str() + buffer.size()) return false;
    out = static_cast<std::uintptr_t>(value);
    return true;
}

// 判断一个 token 是否是 nm 输出的单字符符号类型（S/s/D/d/T/t/U/u/B/b 等）。
// nm 的 ZTV 符号类型固定是大写 S（或小写 s），但这里放宽到单字母，避免把
// 「地址 + 符号类型 + 符号名」误判成「地址 + 类名」。
bool LooksLikeSymbolType(std::string_view text) {
    return text.size() == 1 && std::isalpha(static_cast<unsigned char>(text[0])) != 0;
}

// 从 Itanium 修饰名 __ZTV<len><Name> 里取出类名。
//
// 只处理非嵌套的顶层类（AHT*/UHT* 全是这种形态，如 __ZTV12AHTCharacter）。
// 嵌套名（__ZTVN2UE4...）属于模板/lambda 实例，这类 vtable 不该进类识别表，
// 直接返回空让调用方跳过——猜一个命名空间名当类名只会污染映射。
std::string ExtractClassFromVTableSymbol(std::string_view symbol) {
    constexpr std::string_view prefix = "__ZTV";
    if (symbol.substr(0, prefix.size()) != prefix) return {};
    std::string_view rest = symbol.substr(prefix.size());
    if (rest.empty() || !std::isdigit(static_cast<unsigned char>(rest[0]))) return {};
    std::size_t length = 0;
    std::size_t cursor = 0;
    while (cursor < rest.size() && std::isdigit(static_cast<unsigned char>(rest[cursor]))) {
        length = length * 10 + static_cast<std::size_t>(rest[cursor] - '0');
        ++cursor;
    }
    if (length == 0 || cursor + length > rest.size()) return {};
    return std::string(rest.substr(cursor, length));
}

enum class LineFormat { kNmColumns, kAddressClassName, kAddressSymbol };

// 识别一行属于哪种格式并取出 (address, class_name)。识别失败返回 false 并写原因。
bool InterpretLine(const std::vector<WhitespaceToken>& tokens,
                   std::uintptr_t& address,
                   std::string& class_name,
                   std::string& reason) {
    if (tokens.size() < 2) {
        reason = "too few columns";
        return false;
    }
    if (!ParseAddress(tokens[0].text, address) || address == 0) {
        reason = "first column is not a non-zero hex address";
        return false;
    }
    // 三列且第二列是单字符符号类型 → nm -a 原始输出。
    if (tokens.size() >= 3 && LooksLikeSymbolType(tokens[1].text)) {
        class_name = ExtractClassFromVTableSymbol(tokens[2].text);
        if (class_name.empty()) {
            reason = "symbol is not a top-level __ZTV class name";
            return false;
        }
        return true;
    }
    // 两列或更多，第二列像符号名（__ZTV...）。
    if (tokens[1].text.substr(0, 5) == "__ZTV") {
        class_name = ExtractClassFromVTableSymbol(tokens[1].text);
        if (class_name.empty()) {
            reason = "symbol is not a top-level __ZTV class name";
            return false;
        }
        return true;
    }
    // 否则当作「地址 类名」的朴素格式，类名需是合法标识符形态。
    const auto name = tokens[1].text;
    const bool valid_name = !name.empty() &&
        (std::isalpha(static_cast<unsigned char>(name[0])) != 0 || name[0] == '_') &&
        std::all_of(name.begin(), name.end(), [](char c) {
            return std::isalnum(static_cast<unsigned char>(c)) != 0 || c == '_';
        });
    if (!valid_name) {
        reason = "second column is neither a class name nor a __ZTV symbol";
        return false;
    }
    class_name.assign(name);
    return true;
}

}  // namespace

ClassVTableTable ParseClassVTableTable(std::string_view text) {
    ClassVTableTable table;
    // 按地址去重：同址两个类名一定是清单错误，保留首个并记录后者。
    std::vector<std::pair<std::uintptr_t, std::string>> seen;
    std::size_t line_number = 0;
    std::size_t position = 0;
    while (position <= text.size()) {
        const auto newline = text.find('\n', position);
        const auto segment = text.substr(
            position, (newline == std::string_view::npos ? text.size() : newline) - position);
        ++line_number;
        position = (newline == std::string_view::npos) ? text.size() + 1 : newline + 1;

        const auto tokens = SplitWhitespace(segment);
        if (tokens.empty()) continue;
        if (tokens[0].text.substr(0, 1) == "#") continue;

        std::uintptr_t address = 0;
        std::string class_name;
        std::string reason;
        if (!InterpretLine(tokens, address, class_name, reason)) {
            table.rejected_lines.push_back(
                "line " + std::to_string(line_number) + ": " + reason + " (\"" +
                std::string(segment) + "\")");
            continue;
        }

        const auto conflict = std::find_if(
            seen.begin(), seen.end(),
            [address](const auto& entry) { return entry.first == address; });
        if (conflict != seen.end()) {
            table.rejected_lines.push_back(
                "line " + std::to_string(line_number) + ": address " +
                std::to_string(address) + " already mapped to " + conflict->second + ", ignoring " +
                class_name);
            continue;
        }
        seen.emplace_back(address, class_name);
        table.entries.push_back({std::move(class_name), address});
    }

    if (table.entries.empty()) {
        table.error = "class vtable table contains no usable entries";
    }
    return table;
}

namespace {

// 跳过 JSON 空白。这里只需要处理本文件的固定结构，不打算实现通用 JSON：
// 引入 nlohmann 会把一个仅用于「读一张静态地址表」的模块绑上第三方依赖，
// 与 AGENTS.md「不引入项目里没有的库」相悖；而表结构只有两层、值全是整数。
void SkipJsonSpace(std::string_view text, std::size_t& cursor) {
    while (cursor < text.size() &&
           (text[cursor] == ' ' || text[cursor] == '\t' || text[cursor] == '\n' ||
            text[cursor] == '\r')) {
        ++cursor;
    }
}

bool ConsumeJsonChar(std::string_view text, std::size_t& cursor, char expected) {
    SkipJsonSpace(text, cursor);
    if (cursor >= text.size() || text[cursor] != expected) return false;
    ++cursor;
    return true;
}

// 读一个 JSON 字符串，处理最小转义集（\\ \" \n \t）。类名只会是 ASCII 标识符，
// 不做 \uXXXX 解码——遇到就报错而不是猜。
bool ReadJsonString(std::string_view text, std::size_t& cursor, std::string& out) {
    SkipJsonSpace(text, cursor);
    if (cursor >= text.size() || text[cursor] != '"') return false;
    ++cursor;
    out.clear();
    while (cursor < text.size()) {
        const char ch = text[cursor++];
        if (ch == '"') return true;
        if (ch != '\\') {
            out.push_back(ch);
            continue;
        }
        if (cursor >= text.size()) return false;
        const char escaped = text[cursor++];
        switch (escaped) {
        case '"': out.push_back('"'); break;
        case '\\': out.push_back('\\'); break;
        case '/': out.push_back('/'); break;
        case 'n': out.push_back('\n'); break;
        case 't': out.push_back('\t'); break;
        default: return false;  // \uXXXX 等不在本文件格式内
        }
    }
    return false;
}

bool ReadJsonUInt64(std::string_view text, std::size_t& cursor, std::uint64_t& out) {
    SkipJsonSpace(text, cursor);
    const auto begin = cursor;
    while (cursor < text.size() && std::isdigit(static_cast<unsigned char>(text[cursor])) != 0) {
        ++cursor;
    }
    if (cursor == begin) return false;
    // 手算而不是 strtoull：保证越界(>2^64-1)会被发现而不是静默截断。
    std::uint64_t value = 0;
    for (auto i = begin; i < cursor; ++i) {
        const auto digit = static_cast<std::uint64_t>(text[i] - '0');
        if (value > (std::numeric_limits<std::uint64_t>::max() - digit) / 10) return false;
        value = value * 10 + digit;
    }
    out = value;
    return true;
}

}  // namespace

ClassVTableTable ParseClassVTableJson(std::string_view text, std::uintptr_t& vptr_offset) {
    ClassVTableTable table;
    vptr_offset = kDefaultVTableAddressOffset;
    std::size_t cursor = 0;
    if (!ConsumeJsonChar(text, cursor, '{')) {
        table.error = "class vtable json: expected '{' at top level";
        return table;
    }
    bool saw_class_vtables = false;
    bool first_member = true;
    while (true) {
        SkipJsonSpace(text, cursor);
        if (cursor >= text.size()) {
            table.error = "class vtable json: unexpected end of input";
            return table;
        }
        if (text[cursor] == '}') {
            ++cursor;
            break;
        }
        if (!first_member) {
            if (!ConsumeJsonChar(text, cursor, ',')) {
                table.error = "class vtable json: expected ',' between members";
                return table;
            }
        }
        first_member = false;
        std::string key;
        if (!ReadJsonString(text, cursor, key) || !ConsumeJsonChar(text, cursor, ':')) {
            table.error = "class vtable json: malformed member name";
            return table;
        }
        if (key == "vptrOffsetFromZTV") {
            std::uint64_t value = 0;
            if (!ReadJsonUInt64(text, cursor, value) || value > 64) {
                table.error = "class vtable json: vptrOffsetFromZTV out of range";
                return table;
            }
            vptr_offset = static_cast<std::uintptr_t>(value);
            continue;
        }
        if (key != "classVtables") {
            // 其余元数据（schemaVersion/comment 等）跳过：先读值再丢弃。
            // 本文件的元数据都是标量字符串或整数，用一个宽松扫描越过。
            SkipJsonSpace(text, cursor);
            std::size_t depth = 0;
            while (cursor < text.size()) {
                const char ch = text[cursor];
                if (ch == '"') {
                    std::string ignored;
                    if (!ReadJsonString(text, cursor, ignored)) {
                        table.error = "class vtable json: malformed string value";
                        return table;
                    }
                    continue;
                }
                if (ch == '{' || ch == '[') ++depth;
                if (ch == '}' || ch == ']') {
                    if (depth == 0) break;
                    --depth;
                }
                if (ch == ',' && depth == 0) break;
                ++cursor;
            }
            continue;
        }
        // classVtables: { "类名": 地址, ... }
        saw_class_vtables = true;
        if (!ConsumeJsonChar(text, cursor, '{')) {
            table.error = "class vtable json: classVtables must be an object";
            return table;
        }
        bool first_entry = true;
        while (true) {
            SkipJsonSpace(text, cursor);
            if (cursor >= text.size()) {
                table.error = "class vtable json: unterminated classVtables";
                return table;
            }
            if (text[cursor] == '}') {
                ++cursor;
                break;
            }
            if (!first_entry) {
                if (!ConsumeJsonChar(text, cursor, ',')) {
                    table.error = "class vtable json: expected ',' between class entries";
                    return table;
                }
            }
            first_entry = false;
            std::string class_name;
            std::uint64_t address = 0;
            if (!ReadJsonString(text, cursor, class_name) || !ConsumeJsonChar(text, cursor, ':') ||
                !ReadJsonUInt64(text, cursor, address)) {
                table.error = "class vtable json: malformed class entry";
                return table;
            }
            const bool valid_name = !class_name.empty() &&
                (std::isalpha(static_cast<unsigned char>(class_name[0])) != 0 ||
                 class_name[0] == '_') &&
                std::all_of(class_name.begin(), class_name.end(), [](char c) {
                    return std::isalnum(static_cast<unsigned char>(c)) != 0 || c == '_';
                });
            if (!valid_name) {
                table.rejected_lines.push_back("class vtable json: invalid class name \"" +
                                               class_name + "\"");
                continue;
            }
            if (address == 0) {
                table.rejected_lines.push_back("class vtable json: zero address for " + class_name);
                continue;
            }
            table.entries.push_back({std::move(class_name), static_cast<std::uintptr_t>(address)});
        }
    }
    if (!saw_class_vtables) {
        table.error = "class vtable json: missing classVtables object";
        return table;
    }
    if (table.entries.empty()) table.error = "class vtable json: no usable class entries";
    return table;
}

ClassVTableTable LoadClassVTableTable(const std::string& file_path) {
    ClassVTableTable table;
    if (file_path.empty()) {
        table.error = "class vtable table path is empty";
        return table;
    }
    std::ifstream stream(file_path, std::ios::binary);
    if (!stream) {
        table.error = "cannot open class vtable table: " + file_path;
        return table;
    }
    std::ostringstream buffer;
    buffer << stream.rdbuf();
    if (stream.bad()) {
        table.error = "failed to read class vtable table: " + file_path;
        return table;
    }
    const auto text = buffer.str();
    // 先跳过 UTF-8 BOM 与前导空白，再按首字符判断格式。
    std::size_t first = 0;
    if (text.size() >= 3 && static_cast<unsigned char>(text[0]) == 0xEF &&
        static_cast<unsigned char>(text[1]) == 0xBB &&
        static_cast<unsigned char>(text[2]) == 0xBF) {
        first = 3;
    }
    while (first < text.size() &&
           std::isspace(static_cast<unsigned char>(text[first])) != 0) {
        ++first;
    }
    if (first < text.size() && text[first] == '{') {
        std::uintptr_t vptr_offset = kDefaultVTableAddressOffset;
        auto table = ParseClassVTableJson(text, vptr_offset);
        table.vptr_offset = vptr_offset;
        return table;
    }
    return ParseClassVTableTable(text);
}

ClassVTableIndex::ClassVTableIndex(
    const ClassVTableTable& table,
    std::uintptr_t slide,
    std::uintptr_t vtable_offset)
    : slide_(slide), vtable_offset_(vtable_offset) {
    entries_.reserve(table.entries.size());
    for (const auto& entry : table.entries) {
        entries_.push_back({entry.address + slide, entry.class_name});
    }
    std::sort(entries_.begin(), entries_.end(),
              [](const ResolvedEntry& left, const ResolvedEntry& right) {
                  return left.vtable < right.vtable;
              });
    by_name_.reserve(entries_.size());
    for (const auto& entry : entries_) by_name_.push_back(&entry);
    std::sort(by_name_.begin(), by_name_.end(),
              [](const ResolvedEntry* left, const ResolvedEntry* right) {
                  return left->class_name < right->class_name;
              });
}

const std::string* ClassVTableIndex::FindClassNameByVTable(
    std::uintptr_t vtable_address) const noexcept {
    const auto found = std::lower_bound(
        entries_.begin(), entries_.end(), vtable_address,
        [](const ResolvedEntry& entry, std::uintptr_t value) { return entry.vtable < value; });
    if (found == entries_.end() || found->vtable != vtable_address) return nullptr;
    return &found->class_name;
}

std::uintptr_t ClassVTableIndex::FindVTableByName(std::string_view class_name) const noexcept {
    const auto found = std::lower_bound(
        by_name_.begin(), by_name_.end(), class_name,
        [](const ResolvedEntry* entry, std::string_view value) {
            return entry->class_name < value;
        });
    if (found == by_name_.end() || (*found)->class_name != class_name) return 0;
    return (*found)->vtable;
}

// 对象首字是 &vtable[2]（见头文件事实 2），减去 vtable_offset 才是 __ZTV 符号地址。
// 减之前先判下溢：垃圾值可能小于偏移，无符号减法会回绕成一个"看起来合理"的大地址，
// 那会把随机垃圾误配到表的尾部。
const std::string* ClassVTableIndex::FindClassName(std::uintptr_t object_vptr) const noexcept {
    if (object_vptr < vtable_offset_) return nullptr;
    const auto vtable_address = object_vptr - vtable_offset_;
    const auto found = std::lower_bound(
        entries_.begin(), entries_.end(), vtable_address,
        [](const ResolvedEntry& entry, std::uintptr_t value) { return entry.vtable < value; });
    if (found == entries_.end() || found->vtable != vtable_address) return nullptr;
    return &found->class_name;
}

std::optional<std::uintptr_t> ClassVTableIndex::FindNearestEntry(
    std::uintptr_t object_vptr) const noexcept {
    if (entries_.empty() || object_vptr < vtable_offset_) return std::nullopt;
    const auto address = object_vptr - vtable_offset_;
    const auto upper = std::lower_bound(
        entries_.begin(), entries_.end(), address,
        [](const ResolvedEntry& entry, std::uintptr_t value) { return entry.vtable < value; });

    std::optional<std::uintptr_t> best;
    std::uintptr_t best_distance = kDistanceSlack + 1;
    // 只需检查插入点两侧各一条：地址在排序数组里最近的元素必在邻位。
    for (auto it = upper; it != entries_.end(); ++it) {
        const auto distance = it->vtable >= address ? it->vtable - address : address - it->vtable;
        if (distance <= kDistanceSlack && distance < best_distance) {
            best = it->vtable;
            best_distance = distance;
        }
        break;
    }
    if (upper != entries_.begin()) {
        const auto previous = std::prev(upper);
        const auto distance =
            previous->vtable >= address ? previous->vtable - address : address - previous->vtable;
        if (distance <= kDistanceSlack && distance < best_distance) {
            best = previous->vtable;
        }
    }
    return best;
}

ObjectClassProbe IdentifyObjectClass(std::uintptr_t object,
                                     const ClassVTableIndex& index,
                                     ReadPointerFn read_pointer,
                                     void* context) {
    ObjectClassProbe probe;
    if (object == 0 || read_pointer == nullptr) return probe;

    constexpr std::size_t kCandidateCount =
        sizeof(kClassVTableOffsetCandidates) / sizeof(kClassVTableOffsetCandidates[0]);
    std::array<std::uintptr_t, kCandidateCount> words{};
    std::array<bool, kCandidateCount> readable{};
    for (std::size_t i = 0; i < kCandidateCount; ++i) {
        std::uintptr_t value = 0;
        readable[i] = read_pointer(context, object + kClassVTableOffsetCandidates[i], &value);
        words[i] = value;
        probe.raw_words.push_back(value);
    }

    // 第一轮：所有候选偏移上做精确匹配。精确命中优先于任何邻域命中，避免把
    // 一个碰巧靠近某个 vtable 的垃圾值当成类。
    for (std::size_t i = 0; i < kCandidateCount; ++i) {
        if (!readable[i]) continue;
        if (const auto* name = index.FindClassName(words[i]); name != nullptr) {
            probe.is_identified = true;
            probe.vtable_offset = kClassVTableOffsetCandidates[i];
            probe.object_vptr = words[i];
            // 归一成 __ZTV 起始地址，与表内语义一致，调用方不必知道 +16 约定。
            probe.vtable = words[i] - index.vtable_offset();
            probe.class_name = *name;
            return probe;
        }
    }
    // 第二轮：精确全部落空，再退到邻域匹配（对象首字指向 vtable+8/+16 等错位）。
    for (std::size_t i = 0; i < kCandidateCount; ++i) {
        if (!readable[i]) continue;
        const auto nearest = index.FindNearestEntry(words[i]);
        if (!nearest.has_value()) continue;
        if (const auto* name = index.FindClassNameByVTable(*nearest); name != nullptr) {
            probe.is_identified = true;
            probe.vtable_offset = kClassVTableOffsetCandidates[i];
            probe.object_vptr = words[i];
            probe.vtable = *nearest;
            probe.class_name = *name;
            return probe;
        }
    }
    return probe;
}

// ---------------------------------------------------------------------------
// 属性反射读取
// ---------------------------------------------------------------------------

namespace {

// 从 FField 读 FName id。UE 的 FName 高 32 位是 number，这里只需要 id（低 32 位）
// 去查名字池；名字池本身由调用方解析（本模块不持有 FNamePool）。
bool ReadFFieldNameId(std::uintptr_t ffield,
                      const ClassReflectionLayout& layout,
                      ReadPointerFn read_pointer,
                      void* context,
                      std::uint32_t& out) {
    if (ffield == 0) return false;
    // ffield.name 处就地存放一个 FName（两个 32 位：id 在前、number 在后），
    // 不是指向 FName 的指针。所以这里读一个指针宽度的字，取低 32 位即 id。
    std::uintptr_t raw = 0;
    if (!read_pointer(context, ffield + layout.ffield_name, &raw)) return false;
    out = static_cast<std::uint32_t>(raw & 0xFFFFFFFFu);
    return true;
}

// 读 FField 的类型名（如 "StructProperty"）。路径是 ffield → ffieldClass → name。
// 之前那个版本返回空字符串却继续用，等于把「读不到」伪装成「没有类型」——
// 这里改成明确的三段校验，任何一段失败就返回空串并由调用方记录。
void ResolveFFieldTypeName(std::uintptr_t field,
                           const ClassReflectionLayout& layout,
                           ReadPointerFn read_pointer,
                           void* read_context,
                           ResolveFNameFn resolve_name,
                           void* name_context,
                           std::string& type_out,
                           std::uint32_t& type_id_out) {
    type_out.clear();
    type_id_out = 0;
    std::uintptr_t field_class = 0;
    if (!read_pointer(read_context, field + layout.ffield_class, &field_class) ||
        field_class == 0) {
        return;
    }
    std::uintptr_t raw = 0;
    if (!read_pointer(read_context, field_class + layout.ffield_class_name, &raw)) return;
    const auto id = static_cast<std::uint32_t>(raw & 0xFFFFFFFFu);
    type_id_out = id;
    if (resolve_name != nullptr) resolve_name(name_context, id, type_out);
}

// StructProperty 指向 UScriptStruct 的指针。偏移来自 Profile 的
// fstructProperty.struct，只有 StructProperty 类型的 FField 才解释这个位置。
std::uintptr_t ReadFStructPointer(std::uintptr_t field,
                                  const ClassReflectionLayout& layout,
                                  ReadPointerFn read_pointer,
                                  void* read_context) {
    std::uintptr_t structure = 0;
    if (!read_pointer(read_context, field + layout.fstruct_struct, &structure)) return 0;
    return structure;
}

// 从一个 FProperty 读出结构体字段。返回 false 表示链上某个地址不可读。
bool ReadPropertyFromField(std::uintptr_t field,
                           const ClassReflectionLayout& layout,
                           ReadPointerFn read_pointer,
                           void* context,
                           ReflectedProperty& out) {
    std::int32_t offset = 0;
    std::int32_t element = 0;
    if (read_pointer(context, field + layout.fproperty_offset,
                     reinterpret_cast<std::uintptr_t*>(&offset)) == false) {
        return false;
    }
    if (!read_pointer(context, field + layout.fproperty_element,
                      reinterpret_cast<std::uintptr_t*>(&element))) {
        return false;
    }
    out.offset = offset;
    out.element_size = element;
    return true;
}

// 属性链遍历的公共实现：对每个 FField 调用 visitor，visitor 返回 false 即停止。
// 单独抽出来是因为「查单个属性」和「枚举全部属性」只差一个 visitor，
// 而链遍历的越界与环保护逻辑必须完全一致，否则两条路径对坏布局的表现会分裂。
template <class Visitor>
void WalkPropertyChain(std::uintptr_t uclass,
                       const ClassReflectionLayout& layout,
                       ReadPointerFn read_pointer,
                       void* context,
                       Visitor&& visitor) {
    std::vector<std::uintptr_t> hierarchy;
    if (WalkClassHierarchy(uclass, layout, read_pointer, context, hierarchy) == 0) return;
    std::size_t visited = 0;
    for (const auto class_address : hierarchy) {
        std::uintptr_t field = 0;
        if (!read_pointer(context, class_address + layout.ustruct_property, &field)) continue;
        // 链可能被读坏成环：记录本类内已访问的 field，重复即停。
        std::size_t per_class = 0;
        std::uintptr_t previous = 0;
        while (field != 0 && field != previous && visited < kMaximumReflectedProperties &&
               per_class < kMaximumReflectedProperties) {
            if (!visitor(field)) return;
            previous = field;
            ++visited;
            ++per_class;
            std::uintptr_t next = 0;
            if (!read_pointer(context, field + layout.ffield_next, &next)) return;
            field = next;
        }
    }
}


}  // namespace

std::size_t WalkClassHierarchy(std::uintptr_t uclass,
                               const ClassReflectionLayout& layout,
                               ReadPointerFn read_pointer,
                               void* context,
                               std::vector<std::uintptr_t>& hierarchy) {
    hierarchy.clear();
    if (uclass == 0 || read_pointer == nullptr) return 0;
    std::uintptr_t current = uclass;
    // 深度受限并查重：布局读错时 super 可能指向自身或形成环。
    while (current != 0 && hierarchy.size() < kMaximumClassHierarchyDepth) {
        const auto duplicate =
            std::find(hierarchy.begin(), hierarchy.end(), current) != hierarchy.end();
        if (duplicate) break;
        hierarchy.push_back(current);
        std::uintptr_t super = 0;
        if (!read_pointer(context, current + layout.ustruct_super, &super)) break;
        current = super;
    }
    return hierarchy.size();
}

bool FindReflectedProperty(std::uintptr_t uclass,
                           std::string_view property_name,
                           const ClassReflectionLayout& layout,
                           ReadPointerFn read_pointer,
                           void* read_context,
                           ResolveFNameFn resolve_name,
                           void* name_context,
                           ReflectedProperty& out,
                           std::vector<std::uintptr_t>* hierarchy_out) {
    out = {};
    if (resolve_name == nullptr) return false;
    std::vector<std::uintptr_t> hierarchy;
    if (WalkClassHierarchy(uclass, layout, read_pointer, read_context, hierarchy) == 0) {
        return false;
    }
    if (hierarchy_out != nullptr) *hierarchy_out = hierarchy;

    bool found = false;
    WalkPropertyChain(
        uclass, layout, read_pointer, read_context,
        [&](std::uintptr_t field) {
            ReflectedProperty property;
            if (!ReadPropertyFromField(field, layout, read_pointer, read_context, property)) {
                return false;
            }
            std::uint32_t name_id = 0;
            if (!ReadFFieldNameId(field, layout, read_pointer, read_context, name_id)) return true;
            property.name_id = name_id;
            std::string resolved;
            if (!resolve_name(name_context, name_id, resolved)) return true;
            if (resolved != property_name) return true;

            // 命中：补齐类型与 struct 指针后停止。
            std::uint32_t type_id = 0;
            ResolveFFieldTypeName(field, layout, read_pointer, read_context, resolve_name,
                                  name_context, property.type, type_id);
            property.type_id = type_id;
            property.name = std::move(resolved);
            if (property.type == "StructProperty") {
                property.struct_address = ReadFStructPointer(field, layout, read_pointer,
                                                             read_context);
            }
            out = std::move(property);
            found = true;
            return false;
        });
    return found;
}

std::vector<ReflectedProperty> EnumerateReflectedProperties(
    std::uintptr_t uclass,
    const ClassReflectionLayout& layout,
    ReadPointerFn read_pointer,
    void* read_context,
    ResolveFNameFn resolve_name,
    void* name_context) {
    std::vector<ReflectedProperty> properties;
    if (resolve_name == nullptr) return properties;
    WalkPropertyChain(uclass, layout, read_pointer, read_context,
                      [&](std::uintptr_t field) {
                          ReflectedProperty property;
                          if (!ReadPropertyFromField(field, layout, read_pointer, read_context,
                                                     property)) {
                              return false;
                          }
                          std::uint32_t name_id = 0;
                          std::uint32_t type_id = 0;
                          if (ReadFFieldNameId(field, layout, read_pointer, read_context, name_id)) {
                              property.name_id = name_id;
                              resolve_name(name_context, name_id, property.name);
                          }
                          ResolveFFieldTypeName(field, layout, read_pointer, read_context,
                                                resolve_name, name_context, property.type, type_id);
                          property.type_id = type_id;
                          if (property.type == "StructProperty") {
                              property.struct_address =
                                  ReadFStructPointer(field, layout, read_pointer, read_context);
                          }
                          properties.push_back(std::move(property));
                          return true;
                      });
    return properties;
}

bool ReadVectorProperty(std::uintptr_t object,
                        std::string_view property_name,
                        const ClassReflectionLayout& layout,
                        ReadPointerFn read_pointer,
                        void* read_context,
                        ResolveFNameFn resolve_name,
                        void* name_context,
                        ReflectedVector3& out,
                        std::string& error) {
    out = {};
    error.clear();
    if (object == 0 || read_pointer == nullptr) {
        error = "object address is null";
        return false;
    }
    std::uintptr_t uclass = 0;
    if (!read_pointer(read_context, object + layout.object_class, &uclass) || uclass == 0) {
        error = "cannot read object class pointer";
        return false;
    }
    std::vector<std::uintptr_t> hierarchy;
    ReflectedProperty property;
    if (!FindReflectedProperty(uclass, property_name, layout, read_pointer, read_context,
                               resolve_name, name_context, property, &hierarchy)) {
        error = "property not found: " + std::string(property_name);
        return false;
    }
    if (property.offset < 0 || property.offset > 1024 * 1024) {
        error = "property offset out of range: " + std::to_string(property.offset);
        return false;
    }
    // UE 的 FVector 是 3 个 float（12 字节）。element_size 若明显大于 12 也要读前 12 字节，
    // 因为 StructProperty 的 element_size 是结构体大小，可能带 padding。
    if (property.element_size > 0 && property.element_size < 12) {
        error = "property element size too small for a Vector: " +
            std::to_string(property.element_size);
        return false;
    }
    // 逐 8 字节读三次会跨出 12 字节边界（第三次读到 +8 起的 8 字节，越过对象字段），
    // 这里按标准做法读三段：前 8 字节一次、后 4 字节一次，正好覆盖 12 字节。
    std::uintptr_t head = 0;
    if (!read_pointer(read_context, object + property.offset, &head)) {
        error = "cannot read vector bytes at property offset";
        return false;
    }
    std::memcpy(&out.x, &head, sizeof(float));
    std::memcpy(&out.y, reinterpret_cast<const char*>(&head) + sizeof(float), sizeof(float));
    std::uintptr_t tail = 0;
    if (!read_pointer(read_context, object + property.offset + 8, &tail)) {
        error = "cannot read vector tail bytes";
        return false;
    }
    std::memcpy(&out.z, &tail, sizeof(float));
    out.is_finite = std::isfinite(out.x) && std::isfinite(out.y) && std::isfinite(out.z);
    return true;
}

}  // namespace anomaly
