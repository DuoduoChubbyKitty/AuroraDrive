// esp_protocol_test.cpp — esp_protocol.h 的工具函数/常量单测（不需要共享内存）
// 编译：clang++ -std=c++17 -Wall -Wextra -o /tmp/esp_protocol_test esp_tool/tests/protocol_test.cpp
#include "../esp_protocol.h"

#include <cmath>
#include <cstdio>
#include <ctime>
#include <string>
#include <thread>

namespace {

int g_pass = 0;
int g_fail = 0;

void Check(bool condition, const char* name) {
    if (condition) {
        ++g_pass;
        std::printf("  PASS %s\n", name);
    } else {
        ++g_fail;
        std::printf("  FAIL %s\n", name);
    }
}

}  // namespace

int main() {
    using namespace esp_tool;

    Check(kOffMagic == 0 && kOffVersion == 4 && kOffHeaderSize == 8 && kOffCapacity == 12 &&
              kOffStride == 16 && kOffFlags == 20 && kOffCount == 24 && kOffWriterPid == 28 &&
              kOffSeq == 32 && kOffHeartbeat == 40 && kOffCollision == 48,
          "头部偏移与 esp_channel.h / EspIpc.swift 一致（含 offCollision=48）");
    Check(kEntitiesOffset == 4096 && kEntityStride == 64 && kTotalSize == 20480,
          "实体区/步长/总大小与协议一致");
    Check(kFlagInvalid == 1u && kFlagReflectionReady == 2u, "flags 位定义一致");
    Check(kCollisionUnknown == 0u && kCollisionClear == 1u && kCollisionHit == 2u,
          "碰撞三态取值一致（默认 unknown=0）");

    {
        // 「测」是 3 字节；40 字节最多放 13 个完整字符（39B），不能切出半个。
        std::string cjk;
        for (int i = 0; i < 20; ++i) cjk += "测";
        const std::string label = EncodeLabel(cjk);
        Check(label.size() == 39, "20 个中文截断为 13 个完整字符 = 39 字节");
        Check(SanitizeUtf8(label) == label, "截断后的标签仍是合法 UTF-8");
        Check(label.size() % 3 == 0, "没有落在多字节字符中间");
    }
    {
        // 'a' + 10 个 4 字节 emoji：40 字节只能放 'a'+9 个（37B）。
        std::string emoji = "a";
        for (int i = 0; i < 10; ++i) emoji += "\xF0\x9F\x9A\x80";  // 🚀
        const std::string label = EncodeLabel(emoji);
        Check(label.size() == 37, "'a'+10 个 4 字节 emoji 截断为 37 字节（不切半个）");
        Check(SanitizeUtf8(label) == label, "emoji 标签合法 UTF-8");
    }
    {
        std::string invalid = "ab";
        invalid.push_back(static_cast<char>(0xFF));
        invalid.push_back(static_cast<char>(0xFE));
        invalid += "cd";
        Check(SanitizeUtf8(invalid) == "ab??cd", "非法 UTF-8 字节替换为 ?");
        const std::string with_nul("a\0b", 3);
        Check(SanitizeUtf8(with_nul) == "a?b", "NUL 替换为 ?（避免 Swift 提前截断）");
        std::string control = "line\n";
        Check(SanitizeUtf8(control) == control, "控制字符不被破坏（JSON 侧负责转义）");
    }
    {
        std::string raw = "a\"b\\c\n\t";
        raw.push_back(static_cast<char>(0x01));
        const std::string escaped = JsonEscape(raw);
        Check(escaped == "\"a\\\"b\\\\c\\n\\t\\u0001\"", "JSON 转义：引号/反斜杠/换行/控制字符");
        Check(JsonEscape("含中文🚀") == "\"含中文🚀\"", "合法 UTF-8 原样输出（不转成 \\u）");
    }
    {
        const double first = MachAbsoluteSeconds();
        Check(std::isfinite(first) && first > 0.0, "mach 绝对秒为正有限数");
        struct timespec uptime {};
        const bool timed = clock_gettime(CLOCK_UPTIME_RAW, &uptime) == 0;
        const double uptime_seconds = static_cast<double>(uptime.tv_sec) +
                                      static_cast<double>(uptime.tv_nsec) / 1e9;
        Check(timed && std::fabs(first - uptime_seconds) < 0.05,
              "与 CLOCK_UPTIME_RAW（≈ ProcessInfo.systemUptime）一致，<50ms");
        std::this_thread::sleep_for(std::chrono::milliseconds(60));
        const double delta = MachAbsoluteSeconds() - first;
        Check(delta > 0.03 && delta < 0.5, "睡眠 60ms 后 mach 秒数前进 ~0.06s");
    }

    std::printf("protocol: %d passed, %d failed\n", g_pass, g_fail);
    return g_fail == 0 ? 0 : 1;
}
