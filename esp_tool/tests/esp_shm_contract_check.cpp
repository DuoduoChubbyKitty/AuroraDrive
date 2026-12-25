// esp_shm_contract_check.cpp — 只读检查 /aurora_esp_v1 的原始共享内存字节
//
// 不依赖 Swift，直接按 Anomaly/include/anomaly/esp_channel.h 的布局读 shm：
//   · magic/version/headerSize/capacity/stride 与本地契约一致
//   · seq 为偶数且读前读后一致（无撕裂）
//   · heartbeat(mach 绝对秒) 与当前时间之差在阈值内（写端活着）
//   · collision 是合法三态（0/1/2）；flags 与 invalid/count 自洽
//   · 每条实体坐标有限、宽高 > 0、标签长度 ≤ 40 且是合法 UTF-8
// 用法：
//   esp_shm_contract_check [--expect-count N] [--expect-invalid 0|1]
//                          [--expect-collision N] [--max-age SECONDS(默认 1.0)]
// 退出码 0 = 全部通过；1 = 有契约违规或未达期望；2 = 无法打开/映射/用法错误。
// 只读：shm_open(O_RDONLY) + mmap(PROT_READ)。

#include "../esp_protocol.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace {

using namespace esp_tool;

int g_checks = 0;
int g_failures = 0;

bool Check(bool condition, const std::string& name, const std::string& detail = "") {
    ++g_checks;
    if (condition) {
        std::printf("  PASS %s%s%s\n", name.c_str(), detail.empty() ? "" : " — ",
                    detail.c_str());
    } else {
        ++g_failures;
        std::printf("  FAIL %s%s%s\n", name.c_str(), detail.empty() ? "" : " — ",
                    detail.c_str());
    }
    return condition;
}

std::uint32_t Load32(const std::uint8_t* base, std::size_t offset) {
    std::uint32_t value = 0;
    std::memcpy(&value, base + offset, 4);
    return value;
}
std::uint64_t Load64(const std::uint8_t* base, std::size_t offset) {
    std::uint64_t value = 0;
    std::memcpy(&value, base + offset, 8);
    return value;
}
double LoadDouble(const std::uint8_t* base, std::size_t offset) {
    double value = 0;
    std::memcpy(&value, base + offset, 8);
    return value;
}

}  // namespace

int main(int argc, char** argv) {
    int expect_count = -1;
    int expect_invalid = -1;
    int expect_collision = -1;
    double max_age = 1.0;
    for (int i = 1; i < argc; ++i) {
        const std::string arg = argv[i];
        if (arg == "--expect-count" && i + 1 < argc) expect_count = std::atoi(argv[++i]);
        else if (arg == "--expect-invalid" && i + 1 < argc) expect_invalid = std::atoi(argv[++i]);
        else if (arg == "--expect-collision" && i + 1 < argc) expect_collision = std::atoi(argv[++i]);
        else if (arg == "--max-age" && i + 1 < argc) max_age = std::atof(argv[++i]);
        else {
            std::fprintf(stderr, "用法: %s [--expect-count N] [--expect-invalid 0|1] "
                                 "[--expect-collision 0|1|2] [--max-age S]\n", argv[0]);
            return 2;
        }
    }

    const int fd = shm_open(kChannelName, O_RDONLY, 0);
    if (fd < 0) {
        std::fprintf(stderr, "shm_open(%s) 失败 errno=%d\n", kChannelName, errno);
        return 2;
    }
    struct stat info {};
    if (fstat(fd, &info) != 0 || info.st_size < static_cast<off_t>(kTotalSize)) {
        std::fprintf(stderr, "fstat 失败或尺寸不足: %lld < %zu\n",
                     static_cast<long long>(info.st_size), kTotalSize);
        ::close(fd);
        return 2;
    }
    void* mapping = mmap(nullptr, static_cast<std::size_t>(info.st_size), PROT_READ, MAP_SHARED, fd, 0);
    if (mapping == MAP_FAILED) {
        std::fprintf(stderr, "mmap 失败 errno=%d\n", errno);
        ::close(fd);
        return 2;
    }
    const auto* base = static_cast<const std::uint8_t*>(mapping);

    const std::uint32_t magic = Load32(base, kOffMagic);
    const std::uint32_t version = Load32(base, kOffVersion);
    const std::uint32_t header_size = Load32(base, kOffHeaderSize);
    const std::uint32_t capacity = Load32(base, kOffCapacity);
    const std::uint32_t stride = Load32(base, kOffStride);
    const std::uint32_t flags = Load32(base, kOffFlags);
    const std::uint32_t count = Load32(base, kOffCount);
    const std::uint32_t writer_pid = Load32(base, kOffWriterPid);
    const std::uint64_t seq_before = Load64(base, kOffSeq);
    const double heartbeat = LoadDouble(base, kOffHeartbeat);
    const std::uint32_t collision = Load32(base, kOffCollision);

    Check(magic == kChannelMagic, "magic == AESP");
    Check(version == kChannelVersion, "version == 1");
    Check(header_size == kHeaderSize, "headerSize == 4096");
    Check(capacity == kMaxEntities, "capacity == 256");
    Check(stride == kEntityStride, "stride == 64");
    Check(seq_before % 2 == 0, "seq 为偶数（不处于写入中）", "seq=" + std::to_string(seq_before));
    Check(!(flags & ~(kFlagInvalid | kFlagReflectionReady)), "flags 只含已知位",
          "flags=0x" + std::to_string(flags));
    Check(collision <= kCollisionHit, "collision 为合法三态",
          "collision=" + std::to_string(collision));
    Check(count <= capacity && count <= kMaxEntities, "count <= capacity",

          "count=" + std::to_string(count));

    const bool is_invalid = (flags & kFlagInvalid) != 0;
    if (expect_invalid >= 0) {
        Check((is_invalid ? 1 : 0) == expect_invalid, "invalid 标志符合期望",
              "flags=0x" + std::to_string(flags));
    }
    if (expect_count >= 0) {
        Check(static_cast<int>(count) == expect_count, "count 符合期望",
              "count=" + std::to_string(count));
    }
    if (expect_collision >= 0) {
        Check(static_cast<int>(collision) == expect_collision, "collision 符合期望",
              "collision=" + std::to_string(collision));
    }

    const double age = MachAbsoluteSeconds() - heartbeat;
    Check(std::isfinite(heartbeat) && std::isfinite(age), "heartbeat 为有限 mach 秒");
    Check(age > -0.05 && age <= max_age, "heartbeat 年龄在阈值内",
          "age=" + std::to_string(age) + "s max_age=" + std::to_string(max_age) + "s");

    int bad_entities = 0;
    for (std::uint32_t i = 0; i < count; ++i) {
        const std::uint8_t* slot = base + kEntitiesOffset + static_cast<std::size_t>(i) * stride;
        float x = 0, y = 0, w = 0, h = 0;
        std::memcpy(&x, slot + kOffEntX, 4);
        std::memcpy(&y, slot + kOffEntY, 4);
        std::memcpy(&w, slot + kOffEntW, 4);
        std::memcpy(&h, slot + kOffEntH, 4);
        const bool finite = std::isfinite(x) && std::isfinite(y) && std::isfinite(w) &&
                            std::isfinite(h);
        const bool positive = w > 0 && h > 0;
        const std::uint8_t label_length = slot[kOffEntLabelLen];
        std::string label(reinterpret_cast<const char*>(slot + kOffEntLabel),
                          std::min<std::size_t>(label_length, kLabelMaxBytes));
        const bool label_ok = label_length <= kLabelMaxBytes && label.find('\0') == std::string::npos &&
                              SanitizeUtf8(label) == label;
        if (!(finite && positive && label_ok)) ++bad_entities;
    }
    Check(bad_entities == 0, "全部实体坐标有限、宽高>0、标签合法 UTF-8");

    if (flags & kFlagInvalid) {
        std::printf("HEADER magic=0x%08x version=%u flags=0x%x invalid=%d reflection=%d "
                    "collision=%u count=%u pid=%u seq=%llu heartbeat_age=%.3fs\n",
                    magic, version, flags, is_invalid ? 1 : 0,
                    (flags & kFlagReflectionReady) ? 1 : 0, collision, count, writer_pid,
                    static_cast<unsigned long long>(seq_before), age);
    } else {
        std::printf("HEADER magic=0x%08x version=%u flags=0x%x invalid=%d reflection=%d "
                    "collision=%u count=%u pid=%u seq=%llu heartbeat_age=%.3fs\n",
                    magic, version, flags, is_invalid ? 1 : 0,
                    (flags & kFlagReflectionReady) ? 1 : 0, collision, count, writer_pid,
                    static_cast<unsigned long long>(seq_before), age);
    }
    for (std::uint32_t i = 0; i < count; ++i) {
        const std::uint8_t* slot = base + kEntitiesOffset + static_cast<std::size_t>(i) * stride;
        float x = 0, y = 0, w = 0, h = 0;
        std::memcpy(&x, slot + kOffEntX, 4);
        std::memcpy(&y, slot + kOffEntY, 4);
        std::memcpy(&w, slot + kOffEntW, 4);
        std::memcpy(&h, slot + kOffEntH, 4);
        std::string label(reinterpret_cast<const char*>(slot + kOffEntLabel),
                          std::min<std::size_t>(slot[kOffEntLabelLen], kLabelMaxBytes));
        std::printf("ENTITY[%u] x=%.4f y=%.4f w=%.4f h=%.4f a=%u cat=%u label=\"%s\"\n", i,
                    static_cast<double>(x), static_cast<double>(y), static_cast<double>(w),
                    static_cast<double>(h), slot[kOffEntA], slot[kOffEntCategory], label.c_str());
    }

    const std::uint64_t seq_after = Load64(base, kOffSeq);
    Check(seq_after == seq_before, "读前读后 seq 相同（无撕裂）",
          std::to_string(seq_before) + " -> " + std::to_string(seq_after));

    munmap(mapping, static_cast<std::size_t>(info.st_size));
    ::close(fd);
    std::printf("contract checks: %d passed, %d failed\n", g_checks - g_failures, g_failures);
    return g_failures == 0 ? 0 : 1;
}
