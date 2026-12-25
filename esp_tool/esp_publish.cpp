// esp_publish — 以普通用户身份把 JSON 写进 ESP 共享内存通道
//
// 【为什么单独一个进程】
// 读游戏内存需要 sudo（task_for_pid 特权），但 sudo 创建的 shm 归 root 所有，
// AuroraDrive（普通用户）读端 shm_open(O_RDONLY) 会拿到 errno=13。
// 所以拆成两个进程：
//   sudo esp_read <pid> --json [path]     （读内存，写文件）
//   ./esp_publish --json [path]           （普通用户，写 shm）
//
// 用法：
//   ./esp_publish --json [path] --loop
//   ./esp_publish --json [path] --loop --seconds 30
//   ./esp_publish --json [path] --seconds 30
//   ./esp_publish --json [path] --max-age 2.0
//
// 默认 JSON 路径与 esp_read 一致：/tmp/aurora_esp_frame.json
//
// 【过期数据】JSON 的 mtime 超过 --max-age（默认 2 秒）就只发 invalid 帧
// （count=0、heartbeat 照常更新）：读端会返回空实体清空浮层，而不会把旧框
// 一直留在屏幕上。JSON 缺失 / 解析失败同样发 invalid 帧并计数。心跳只表示
// 「发布进程还活着」，不代表这份数据是新鲜的。
//
// 退出码：0 至少发布过一帧有效帧；2 通道创建失败；3 没有有效帧。

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

#include "esp_protocol.h"

namespace {

// JSON 文件大小上限：256 条记录的真实文件约 50KB，1MiB 足够且不至于被
// 超大文件拖住。超过直接判 malformed，不读进内存。
constexpr std::size_t kMaxJsonBytes = 1u << 20;
constexpr double kDefaultMaxAgeSeconds = 2.0;
constexpr double kFutureMtimeToleranceSeconds = 1.0;
constexpr double kDefaultLoopIntervalSeconds = 0.5;

struct Frame {
    bool reflection_ready = false;
    bool camera_valid = false;
    bool invalid_hint = false;
    std::vector<esp_tool::WireEntity> entities;
};

// ── 严格的受限 JSON 解析 ────────────────────────────────────────────────
// 只接受 esp_read 写出的结构（顶层对象 + entities 数组），但按 JSON 语法
// 严格解析：支持字符串转义/Unicode、未知字段跳过；拒绝非有限数、越界颜色、
// 非法 UTF-8 标签、超容量实体和截断文件。
// 【为什么不引入 JSON 库】格式是我们自己控制的（与项目既有取舍一致）。
class JsonParser {
public:
    explicit JsonParser(const std::string& text) : text_(text) {}

    bool ParseFrame(Frame& frame, std::string& error) {
        if (!ParseFrameInternal(frame)) {
            error = error_;
            return false;
        }
        return true;
    }

private:
    bool Fail(const std::string& message) {
        error_ = message + "（位置 " + std::to_string(pos_) + "）";
        return false;
    }

    bool IsAtEnd() const { return pos_ >= text_.size(); }

    void SkipWhitespace() {
        while (pos_ < text_.size()) {
            const char c = text_[pos_];
            if (c == ' ' || c == '\t' || c == '\n' || c == '\r') ++pos_;
            else break;
        }
    }

    bool Consume(char expected) {
        if (pos_ < text_.size() && text_[pos_] == expected) {
            ++pos_;
            return true;
        }
        return false;
    }

    bool MatchLiteral(const char* literal) {
        const std::size_t length = std::strlen(literal);
        if (pos_ + length > text_.size() || text_.compare(pos_, length, literal) != 0) {
            return false;
        }
        pos_ += length;
        return true;
    }

    bool ParseHex4(unsigned& value) {
        if (pos_ + 4 > text_.size()) return Fail("\\u 转义不完整");
        unsigned result = 0;
        for (int i = 0; i < 4; ++i) {
            const char c = text_[pos_++];
            result <<= 4;
            if (c >= '0' && c <= '9') result |= static_cast<unsigned>(c - '0');
            else if (c >= 'a' && c <= 'f') result |= static_cast<unsigned>(c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') result |= static_cast<unsigned>(c - 'A' + 10);
            else return Fail("\\u 转义含非法十六进制");
        }
        value = result;
        return true;
    }

    static void AppendUtf8(unsigned codepoint, std::string& out) {
        if (codepoint <= 0x7Fu) {
            out.push_back(static_cast<char>(codepoint));
        } else if (codepoint <= 0x7FFu) {
            out.push_back(static_cast<char>(0xC0u | (codepoint >> 6)));
            out.push_back(static_cast<char>(0x80u | (codepoint & 0x3Fu)));
        } else if (codepoint <= 0xFFFFu) {
            out.push_back(static_cast<char>(0xE0u | (codepoint >> 12)));
            out.push_back(static_cast<char>(0x80u | ((codepoint >> 6) & 0x3Fu)));
            out.push_back(static_cast<char>(0x80u | (codepoint & 0x3Fu)));
        } else {
            out.push_back(static_cast<char>(0xF0u | (codepoint >> 18)));
            out.push_back(static_cast<char>(0x80u | ((codepoint >> 12) & 0x3Fu)));
            out.push_back(static_cast<char>(0x80u | ((codepoint >> 6) & 0x3Fu)));
            out.push_back(static_cast<char>(0x80u | (codepoint & 0x3Fu)));
        }
    }

    bool ParseString(std::string& out) {
        out.clear();
        if (!Consume('"')) return Fail("需要字符串");
        while (pos_ < text_.size()) {
            const unsigned char c = static_cast<unsigned char>(text_[pos_++]);
            if (c == '"') return true;
            if (c < 0x20) return Fail("字符串含未转义的控制字符");
            if (c != '\\') {
                out.push_back(static_cast<char>(c));
                continue;
            }
            if (IsAtEnd()) return Fail("字符串转义不完整");
            const char escape = text_[pos_++];
            switch (escape) {
                case '"': out.push_back('"'); break;
                case '\\': out.push_back('\\'); break;
                case '/': out.push_back('/'); break;
                case 'b': out.push_back('\b'); break;
                case 'f': out.push_back('\f'); break;
                case 'n': out.push_back('\n'); break;
                case 'r': out.push_back('\r'); break;
                case 't': out.push_back('\t'); break;
                case 'u': {
                    unsigned codepoint = 0;
                    if (!ParseHex4(codepoint)) return false;
                    if (codepoint >= 0xD800u && codepoint <= 0xDBFFu) {
                        if (pos_ + 2 > text_.size() || text_[pos_] != '\\' || text_[pos_ + 1] != 'u') {
                            return Fail("高位代理项没有配对的低位代理项");
                        }
                        pos_ += 2;
                        unsigned low = 0;
                        if (!ParseHex4(low)) return false;
                        if (low < 0xDC00u || low > 0xDFFFu) {
                            return Fail("高位代理项没有配对的低位代理项");
                        }
                        codepoint = 0x10000u + ((codepoint - 0xD800u) << 10) + (low - 0xDC00u);
                    } else if (codepoint >= 0xDC00u && codepoint <= 0xDFFFu) {
                        return Fail("孤立的低位代理项");
                    }
                    AppendUtf8(codepoint, out);
                    break;
                }
                default:
                    return Fail("不支持的字符串转义");
            }
        }
        return Fail("字符串没有结束引号");
    }

    bool ParseNumber(double& value) {
        const std::size_t begin = pos_;
        if (pos_ < text_.size() && text_[pos_] == '-') ++pos_;
        if (pos_ >= text_.size()) return Fail("数字不完整");
        if (text_[pos_] == '0') {
            ++pos_;
        } else if (text_[pos_] >= '1' && text_[pos_] <= '9') {
            while (pos_ < text_.size() && text_[pos_] >= '0' && text_[pos_] <= '9') ++pos_;
        } else {
            return Fail("数字格式非法");
        }
        if (pos_ < text_.size() && text_[pos_] == '.') {
            ++pos_;
            if (pos_ >= text_.size() || text_[pos_] < '0' || text_[pos_] > '9') {
                return Fail("数字小数点后没有数字");
            }
            while (pos_ < text_.size() && text_[pos_] >= '0' && text_[pos_] <= '9') ++pos_;
        }
        if (pos_ < text_.size() && (text_[pos_] == 'e' || text_[pos_] == 'E')) {
            ++pos_;
            if (pos_ < text_.size() && (text_[pos_] == '+' || text_[pos_] == '-')) ++pos_;
            if (pos_ >= text_.size() || text_[pos_] < '0' || text_[pos_] > '9') {
                return Fail("数字指数部分没有数字");
            }
            while (pos_ < text_.size() && text_[pos_] >= '0' && text_[pos_] <= '9') ++pos_;
        }
        const std::string token = text_.substr(begin, pos_ - begin);
        char* end = nullptr;
        errno = 0;
        value = std::strtod(token.c_str(), &end);
        if (end != token.c_str() + token.size() || errno == ERANGE || !std::isfinite(value)) {
            return Fail("数字超出可表示范围");
        }
        return true;
    }

    bool ParseBool(bool& value) {
        if (MatchLiteral("true")) {
            value = true;
            return true;
        }
        if (MatchLiteral("false")) {
            value = false;
            return true;
        }
        return Fail("需要 true 或 false");
    }

    bool SkipValue(int depth) {
        if (depth > 32) return Fail("JSON 嵌套过深");
        SkipWhitespace();
        if (IsAtEnd()) return Fail("JSON 值不完整");
        const char c = text_[pos_];
        if (c == '"') {
            std::string ignored;
            return ParseString(ignored);
        }
        if (c == '{') {
            ++pos_;
            SkipWhitespace();
            if (Consume('}')) return true;
            for (;;) {
                SkipWhitespace();
                std::string key;
                if (!ParseString(key)) return false;
                SkipWhitespace();
                if (!Consume(':')) return Fail("对象成员缺少冒号");
                if (!SkipValue(depth + 1)) return false;
                SkipWhitespace();
                if (Consume(',')) continue;
                if (Consume('}')) return true;
                return Fail("对象成员之间缺少逗号或右花括号");
            }
        }
        if (c == '[') {
            ++pos_;
            SkipWhitespace();
            if (Consume(']')) return true;
            for (;;) {
                if (!SkipValue(depth + 1)) return false;
                SkipWhitespace();
                if (Consume(',')) continue;
                if (Consume(']')) return true;
                return Fail("数组元素之间缺少逗号或右方括号");
            }
        }
        if (MatchLiteral("true") || MatchLiteral("false") || MatchLiteral("null")) return true;
        double ignored = 0.0;
        return ParseNumber(ignored);
    }

    bool ParseByteField(const char* name, std::uint8_t& out) {
        double value = 0.0;
        if (!ParseNumber(value)) return false;
        if (!(value >= 0.0 && value <= 255.0) || value != std::floor(value)) {
            return Fail(std::string(name) + " 必须是 0..255 的整数");
        }
        out = static_cast<std::uint8_t>(value);
        return true;
    }

    bool ParseCoordinateField(const char* name, float& out, bool& present) {
        double value = 0.0;
        if (!ParseNumber(value)) return false;
        // 归一化坐标通常落在 [0,1]（可越界，读端会裁）；这里只兜住明显损坏的
        // 巨值/非有限值，同时保证转成 float 后仍然是有限数。
        if (!std::isfinite(value) || std::fabs(value) > 1.0e6) {
            return Fail(std::string(name) + " 超出合理范围");
        }
        out = static_cast<float>(value);
        if (!std::isfinite(out)) return Fail(std::string(name) + " 转成 float 后溢出");
        present = true;
        return true;
    }

    bool ParseEntity(esp_tool::WireEntity& entity) {
        SkipWhitespace();
        if (!Consume('{')) return Fail("entity 必须是 JSON 对象");
        bool has_x = false, has_y = false, has_w = false, has_h = false;
        SkipWhitespace();
        if (!Consume('}')) {
            for (;;) {
                SkipWhitespace();
                std::string key;
                if (!ParseString(key)) return false;
                SkipWhitespace();
                if (!Consume(':')) return Fail("entity 成员缺少冒号");
                SkipWhitespace();
                if (key == "x") {
                    if (!ParseCoordinateField("x", entity.x, has_x)) return false;
                } else if (key == "y") {
                    if (!ParseCoordinateField("y", entity.y, has_y)) return false;
                } else if (key == "w") {
                    if (!ParseCoordinateField("w", entity.w, has_w)) return false;
                } else if (key == "h") {
                    if (!ParseCoordinateField("h", entity.h, has_h)) return false;
                } else if (key == "r") {
                    if (!ParseByteField("r", entity.r)) return false;
                } else if (key == "g") {
                    if (!ParseByteField("g", entity.g)) return false;
                } else if (key == "b") {
                    if (!ParseByteField("b", entity.b)) return false;
                } else if (key == "a") {
                    if (!ParseByteField("a", entity.a)) return false;
                } else if (key == "category") {
                    if (!ParseByteField("category", entity.category)) return false;
                } else if (key == "label") {
                    if (!ParseString(entity.label)) return false;
                    if (esp_tool::SanitizeUtf8(entity.label) != entity.label) {
                        return Fail("label 不是合法 UTF-8（或含 NUL）");
                    }
                } else {
                    if (!SkipValue(0)) return false;
                }
                SkipWhitespace();
                if (Consume(',')) continue;
                if (Consume('}')) break;
                return Fail("entity 成员之间缺少逗号或右花括号");
            }
        }
        if (!has_x || !has_y || !has_w || !has_h) return Fail("entity 缺少 x/y/w/h");
        if (!(entity.w > 0.0f) || !(entity.h > 0.0f)) return Fail("entity 的宽高必须为正数");
        return true;
    }

    bool ParseEntities(std::vector<esp_tool::WireEntity>& entities) {
        SkipWhitespace();
        if (!Consume('[')) return Fail("entities 必须是数组");
        SkipWhitespace();
        if (Consume(']')) return true;
        for (;;) {
            if (entities.size() >= esp_tool::kMaxEntities) {
                return Fail("entities 数量超过协议上限 256");
            }
            esp_tool::WireEntity entity;
            if (!ParseEntity(entity)) return false;
            entities.push_back(std::move(entity));
            SkipWhitespace();
            if (Consume(',')) continue;
            if (Consume(']')) return true;
            return Fail("entities 数组元素之间缺少逗号或右方括号");
        }
    }

    bool ParseFrameInternal(Frame& frame) {
        frame = Frame{};
        SkipWhitespace();
        if (!Consume('{')) return Fail("顶层必须是 JSON 对象");
        bool has_entities = false;
        SkipWhitespace();
        if (!Consume('}')) {
            for (;;) {
                SkipWhitespace();
                std::string key;
                if (!ParseString(key)) return false;
                SkipWhitespace();
                if (!Consume(':')) return Fail("顶层成员缺少冒号");
                SkipWhitespace();
                if (key == "reflectionReady") {
                    if (!ParseBool(frame.reflection_ready)) return false;
                } else if (key == "cameraValid") {
                    if (!ParseBool(frame.camera_valid)) return false;
                } else if (key == "invalid") {
                    if (!ParseBool(frame.invalid_hint)) return false;
                } else if (key == "entities") {
                    has_entities = true;
                    if (!ParseEntities(frame.entities)) return false;
                } else {
                    if (!SkipValue(0)) return false;
                }
                SkipWhitespace();
                if (Consume(',')) continue;
                if (Consume('}')) break;
                return Fail("顶层成员之间缺少逗号或右花括号");
            }
        }
        SkipWhitespace();
        if (!IsAtEnd()) return Fail("顶层对象之后还有多余内容");
        if (!has_entities) return Fail("缺少 entities 数组");
        return true;
    }

    const std::string& text_;
    std::size_t pos_ = 0;
    std::string error_;
};

// ── 文件读取（带 mtime 与大小上限）────────────────────────────────────────
struct JsonSnapshot {
    std::string content;
    double mtime_epoch = 0.0;
};

enum class LoadStatus { kOk, kUnreadable, kMalformed, kStale };

double RealtimeSeconds() {
    return std::chrono::duration<double>(
        std::chrono::system_clock::now().time_since_epoch()).count();
}

LoadStatus LoadJsonSnapshot(const char* path, JsonSnapshot& snapshot, std::string& error) {
    const int fd = ::open(path, O_RDONLY);
    if (fd < 0) {
        error = std::string("无法打开: ") + std::strerror(errno);
        return LoadStatus::kUnreadable;
    }
    struct stat info {};
    if (fstat(fd, &info) != 0) {
        error = std::string("fstat 失败: ") + std::strerror(errno);
        ::close(fd);
        return LoadStatus::kUnreadable;
    }
    if (!S_ISREG(info.st_mode)) {
        error = "不是普通文件";
        ::close(fd);
        return LoadStatus::kMalformed;
    }
    if (info.st_size <= 0) {
        error = "文件为空";
        ::close(fd);
        return LoadStatus::kMalformed;
    }
    if (static_cast<std::uint64_t>(info.st_size) > kMaxJsonBytes) {
        error = "文件超过 1MiB 上限";
        ::close(fd);
        return LoadStatus::kMalformed;
    }

    std::string content(static_cast<std::size_t>(info.st_size), '\0');
    std::size_t got = 0;
    while (got < content.size()) {
        const ssize_t n = ::read(fd, &content[got], content.size() - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            error = std::string("read 失败: ") + std::strerror(errno);
            ::close(fd);
            return LoadStatus::kUnreadable;
        }
        if (n == 0) break;
        got += static_cast<std::size_t>(n);
    }
    ::close(fd);
    if (got != content.size()) {
        error = "文件在读取过程中变短";
        return LoadStatus::kMalformed;
    }
    snapshot.content = std::move(content);
    snapshot.mtime_epoch = static_cast<double>(info.st_mtimespec.tv_sec) +
                           static_cast<double>(info.st_mtimespec.tv_nsec) / 1e9;
    return LoadStatus::kOk;
}

bool ParseDurationSeconds(const char* text, double& seconds) {
    char* end = nullptr;
    errno = 0;
    const double value = std::strtod(text, &end);
    if (end == text || *end != '\0' || errno != 0 || !std::isfinite(value) || value < 0.0) {
        return false;
    }
    seconds = value;
    return true;
}

void PrintUsage(const char* program) {
    std::printf(
        "用法: %s [--json [path]] [--loop] [--seconds N] [--max-age N]\n"
        "\n"
        "  --json [path]   数据源路径（默认 %s）\n"
        "  --loop          每 500ms 重读 JSON 并发布，直到 --seconds 到点或 Ctrl-C\n"
        "  --seconds N     总运行时长（秒）；与 --loop 搭配时生效，0 表示不限\n"
        "  --max-age N     JSON mtime 超过 N 秒只发 invalid 帧（默认 2.0）\n"
        "  -h, --help      显示本帮助\n"
        "\n"
        "退出码: 0 至少发布过一帧有效帧；2 通道创建失败；3 没有有效帧。\n",
        program, esp_tool::kDefaultJsonPath);
}

struct PublishOptions {
    std::string json_path = esp_tool::kDefaultJsonPath;
    bool loop = false;
    double seconds = 0.0;
    double max_age = kDefaultMaxAgeSeconds;
};

struct Counters {
    unsigned long long frames_ok = 0;
    unsigned long long frames_invalid = 0;
    unsigned long long unreadable = 0;
    unsigned long long parse_failed = 0;
    unsigned long long stale = 0;
};

}  // namespace

int main(int argc, char** argv) {
    PublishOptions options;
    for (int i = 1; i < argc; ++i) {
        const std::string argument = argv[i];
        if (argument == "--help" || argument == "-h") {
            PrintUsage(argv[0]);
            return 0;
        }
        if (argument == "--json") {
            if (i + 1 < argc && argv[i + 1][0] != '-') options.json_path = argv[++i];
        } else if (argument.rfind("--json=", 0) == 0) {
            options.json_path = argument.substr(7);
        } else if (argument == "--loop") {
            options.loop = true;
        } else if (argument == "--seconds") {
            if (i + 1 >= argc || !ParseDurationSeconds(argv[++i], options.seconds)) {
                std::fprintf(stderr, "--seconds 需要一个非负的秒数\n");
                return 1;
            }
        } else if (argument.rfind("--seconds=", 0) == 0) {
            if (!ParseDurationSeconds(argument.c_str() + 10, options.seconds)) {
                std::fprintf(stderr, "--seconds 需要一个非负的秒数\n");
                return 1;
            }
        } else if (argument == "--max-age") {
            if (i + 1 >= argc || !ParseDurationSeconds(argv[++i], options.max_age) ||
                !(options.max_age > 0.0)) {
                std::fprintf(stderr, "--max-age 需要一个正的秒数\n");
                return 1;
            }
        } else if (argument.rfind("--max-age=", 0) == 0) {
            if (!ParseDurationSeconds(argument.c_str() + 10, options.max_age) ||
                !(options.max_age > 0.0)) {
                std::fprintf(stderr, "--max-age 需要一个正的秒数\n");
                return 1;
            }
        } else {
            std::fprintf(stderr, "未知参数: %s\n", argument.c_str());
            PrintUsage(argv[0]);
            return 1;
        }
    }
    if (options.json_path.empty()) {
        std::fprintf(stderr, "--json 的路径不能为空\n");
        return 1;
    }

    esp_tool::ChannelWriter writer;
    if (!writer.Open()) return 2;

    std::printf("通道已就绪 %s（%zu 字节）\n", esp_tool::kChannelName, esp_tool::kTotalSize);
    std::printf("数据源：%s（超过 %.1fs 未更新即视为过期）\n",
                options.json_path.c_str(), options.max_age);
    std::fflush(stdout);

    const auto started = std::chrono::steady_clock::now();
    Counters counters;
    LoadStatus last_status = LoadStatus::kOk;
    double last_status_log_seconds = -1.0e9;

    for (;;) {
        Frame frame;
        LoadStatus status = LoadStatus::kOk;
        std::string reason;

        JsonSnapshot snapshot;
        status = LoadJsonSnapshot(options.json_path.c_str(), snapshot, reason);
        if (status == LoadStatus::kOk) {
            JsonParser parser(snapshot.content);
            std::string parse_error;
            if (!parser.ParseFrame(frame, parse_error)) {
                status = LoadStatus::kMalformed;
                reason = "解析失败: " + parse_error;
            } else {
                const double age = RealtimeSeconds() - snapshot.mtime_epoch;
                if (age > options.max_age) {
                    status = LoadStatus::kStale;
                    reason = "JSON 已过期 age=" + std::to_string(age) + "s";
                } else if (age < -kFutureMtimeToleranceSeconds) {
                    status = LoadStatus::kStale;
                    reason = "JSON mtime 在未来 age=" + std::to_string(age) + "s（时间基准异常）";
                }
            }
        }

        const double now_steady = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - started).count();
        if (status == LoadStatus::kOk) {
            esp_tool::WireFrame wire;
            wire.reflection_ready = frame.reflection_ready;
            // 相机无效 / JSON 明确标 invalid → 整帧 invalid（count 写 0）。
            wire.invalid = frame.invalid_hint || !frame.camera_valid;
            // 本工具没有碰撞观测源：永远写 unknown(0)，不能假装观测过。
            wire.collision = esp_tool::kCollisionUnknown;
            wire.entities = frame.entities;
            if (!writer.Publish(wire, esp_tool::MachAbsoluteSeconds())) {
                std::fprintf(stderr, "[esp_publish] 写共享内存失败\n");
            }
            if (wire.invalid) {
                ++counters.frames_invalid;
            } else {
                ++counters.frames_ok;
            }
        } else {
            if (status == LoadStatus::kUnreadable) ++counters.unreadable;
            else if (status == LoadStatus::kMalformed) ++counters.parse_failed;
            else ++counters.stale;

            // 不能用旧数据顶替：发一帧 invalid（count=0），心跳照常刷新，
            // 读端会清空浮层；同时让「发布进程活着」与「数据新鲜」保持区分。
            esp_tool::WireFrame invalid_frame;  // 默认 invalid=true、reflection=false
            if (!writer.Publish(invalid_frame, esp_tool::MachAbsoluteSeconds())) {
                std::fprintf(stderr, "[esp_publish] 写共享内存失败\n");
            }
            ++counters.frames_invalid;

            // 限频：只在状态变化时或每 5 秒打印一次，避免刷屏。
            if (status != last_status || now_steady - last_status_log_seconds >= 5.0) {
                std::fprintf(stderr,
                             "[esp_publish] %s；累计 不可读=%llu 解析失败=%llu 过期=%llu\n",
                             reason.c_str(), counters.unreadable, counters.parse_failed,
                             counters.stale);
                last_status_log_seconds = now_steady;
            }
        }
        last_status = status;

        const unsigned long long total = counters.frames_ok + counters.frames_invalid;
        if (options.loop && total > 0 && total % 10 == 0) {
            std::printf("已发布 %llu 帧（有效 %llu / 无效 %llu）\n",
                        total, counters.frames_ok, counters.frames_invalid);
            std::fflush(stdout);
        }

        const double elapsed = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - started).count();
        if (options.seconds > 0.0) {
            if (elapsed >= options.seconds) break;
        } else if (!options.loop) {
            break;
        }
        double sleep_seconds = kDefaultLoopIntervalSeconds;
        if (options.seconds > 0.0) {
            sleep_seconds = std::min(sleep_seconds, std::max(0.0, options.seconds - elapsed));
        }
        if (sleep_seconds > 0.0) {
            std::this_thread::sleep_for(std::chrono::duration<double>(sleep_seconds));
        }
    }

    std::printf("完成：有效帧 %llu，无效帧 %llu（不可读/缺失 %llu，解析失败 %llu，过期 %llu）\n",
                counters.frames_ok, counters.frames_invalid, counters.unreadable,
                counters.parse_failed, counters.stale);
    return counters.frames_ok > 0 ? 0 : 3;
}
