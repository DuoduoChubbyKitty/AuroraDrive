// ============================================================================
//  esp_test_writer.c — ESP 共享内存「测试写端」（独立可执行，不入产品构建）
//
//  【为什么需要它】
//  ESP 链路有两端：AuroraDrive 的 Swift 读端 + 浮层（已完成），和 Anomaly 侧
//  的游戏内写端（还没做，依赖 UE5 反射 + 注入）。在写端就绪之前，读端和浮层
//  的正确性**无法验证** —— `--esp-selftest` 只验了布局和往返，验不了
//  「窗口真的在屏幕上画出了框」。
//
//  本程序就是那个缺失的中间件：按 `esp_channel.h` 的正式布局往
//  `/aurora_esp_v1` 写数据，让 AuroraDrive 能立刻显示框。
//  它同时是 Anomaly 写端的**可运行参考实现**：seq 协议、字段写入、截断规则
//  都以此为准。
//
//  【用法】
//    ./esp_test_writer              # 默认模式：8 条实体，各做不同运动
//    ./esp_test_writer --seconds 30 # 跑 30 秒后退出（默认一直跑到 Ctrl-C）
//    ./esp_test_writer --static     # 不运动（给截图取证用的稳定画面）
//    ./esp_test_writer --invalid    # 只发 invalid 帧（验证浮层清空行为）
//
//  【编译】
//    cc -O2 -Wall -Wextra -o esp_test_writer esp_test_writer.c
//  只用 POSIX + C 标准库，不依赖 Anomaly 构建系统。
// ============================================================================

#include <errno.h>
#include <math.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>

// ── 通道布局：必须与 Anomaly/include/anomaly/esp_channel.h 逐字节一致 ──
// 这里刻意**不 include 那个头文件**：测试写端要能在没有 Anomaly 源码树的
// 环境下单独编译（例如 CI 或别人的机器）。代价是常量重复一份，因此下面
// 有 `layout_self_check()` 在启动时把重复的常量互相校验。
#define ESP_CHANNEL_NAME "/aurora_esp_v1"
#define ESP_VERSION 1u
#define ESP_MAGIC 0x41455350u
#define ESP_HEADER_SIZE 4096u
#define ESP_MAX_ENTITIES 256u
#define ESP_ENTITY_STRIDE 64u
#define ESP_LABEL_MAX 40u

#define OFF_MAGIC 0u
#define OFF_VERSION 4u
#define OFF_HEADER_SIZE 8u
#define OFF_CAPACITY 12u
#define OFF_STRIDE 16u
#define OFF_FLAGS 20u
#define OFF_COUNT 24u
#define OFF_WRITER_PID 28u
#define OFF_SEQ 32u
#define OFF_HEARTBEAT 40u
#define OFF_COLLISION 48u

#define ENTITIES_OFFSET ESP_HEADER_SIZE
#define TOTAL_SIZE (ESP_HEADER_SIZE + ESP_MAX_ENTITIES * ESP_ENTITY_STRIDE)

#define ENT_X 0u
#define ENT_Y 4u
#define ENT_W 8u
#define ENT_H 12u
#define ENT_R 16u
#define ENT_G 17u
#define ENT_B 18u
#define ENT_A 19u
#define ENT_CATEGORY 20u
#define ENT_LABEL_LEN 21u
#define ENT_LABEL 24u

#define FLAG_INVALID (1u << 0)
#define FLAG_REFLECTION_READY (1u << 1)

// 与 EspCollisionState 对应
#define COLLISION_UNKNOWN 0u
#define COLLISION_CLEAR 1u
#define COLLISION_HIT 2u

static volatile sig_atomic_t g_stop = 0;
static void on_signal(int sig) { (void)sig; g_stop = 1; }

// ── 小工具 ──────────────────────────────────────────────────────────────
static void store_u32(uint8_t* base, uint32_t off, uint32_t v) {
    memcpy(base + off, &v, sizeof(v));
}
static void store_u64(uint8_t* base, uint64_t off, uint64_t v) {
    memcpy(base + off, &v, sizeof(v));
}
static void store_f64(uint8_t* base, uint32_t off, double v) {
    memcpy(base + off, &v, sizeof(v));
}
static void store_f32(uint8_t* base, uint32_t off, float v) {
    memcpy(base + off, &v, sizeof(v));
}
static void store_u8(uint8_t* base, uint32_t off, uint8_t v) { base[off] = v; }

// mach 绝对时间的秒表示（与 Swift 侧 ProcessInfo.systemUptime 同基准）
static double uptime_seconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

// 写端版本自检：这些断言对应的正是 Swift 侧 `EspChannelLayout.selfCheck()`
// 与 C++ `static_assert` 检查的同一批约束。任何一条失败都说明三份常量漂移了。
static int layout_self_check(void) {
    if (TOTAL_SIZE != 20480u) {
        fprintf(stderr, "[writer] 布局漂移：TOTAL_SIZE=%u，期望 20480\n", TOTAL_SIZE);
        return 1;
    }
    if (OFF_SEQ % 8u != 0u || OFF_HEARTBEAT % 8u != 0u) {
        fprintf(stderr, "[writer] 布局漂移：8 字节字段未对齐\n");
        return 1;
    }
    if (ENTITIES_OFFSET % 8u != 0u || ESP_ENTITY_STRIDE % 8u != 0u) {
        fprintf(stderr, "[writer] 布局漂移：实体区未对齐\n");
        return 1;
    }
    if (ENT_LABEL + ESP_LABEL_MAX > ESP_ENTITY_STRIDE) {
        fprintf(stderr, "[writer] 布局漂移：标签越过单条记录\n");
        return 1;
    }
    return 0;
}

// UTF-8 标签编码：按**字符边界**截断（与 Swift 侧 encodeLabel 同规则）。
// 返回字节数；dst 至少 ESP_LABEL_MAX 字节。
static uint8_t encode_label(const char* text, uint8_t* dst) {
    if (text == NULL) return 0;
    size_t len = strnlen(text, ESP_LABEL_MAX + 1u);
    if (len > ESP_LABEL_MAX) len = ESP_LABEL_MAX;
    memcpy(dst, text, len);
    // 回退到 UTF-8 字符起点：0b10xxxxxx 是续接字节，不能作为截断终点
    while (len > 0u && (dst[len - 1u] & 0xC0u) == 0x80u) --len;
    if (len > 0u && (dst[len - 1u] & 0x80u) != 0u) {
        // 最后一个是多字节起始字节但续接被截断 → 丢掉它
        const uint8_t lead = dst[len - 1u];
        const int need = (lead & 0xF0u) == 0xF0u ? 4 : (lead & 0xE0u) == 0xE0u ? 3
                        : (lead & 0xC0u) == 0xC0u ? 2 : 1;
        if (need > 1) --len;
    }
    return (uint8_t)len;
}

// ── 一条待写实体 ────────────────────────────────────────────────────────
typedef struct {
    float x, y, w, h;
    uint8_t r, g, b, a;
    uint8_t category;
    const char* label;
} TestEntity;

// 把一批实体写进共享内存（含 seq 协议）。
static void publish(uint8_t* base, const TestEntity* ents, size_t count,
                    uint32_t flags, uint32_t collision, uint64_t* seq) {
    const double now = uptime_seconds();
    *seq += 1u;                                   // 变奇：开始写
    store_u64(base, OFF_SEQ, *seq);

    store_u32(base, OFF_FLAGS, flags);
    store_u32(base, OFF_COLLISION, collision);
    store_f64(base, OFF_HEARTBEAT, now);

    size_t writable = (flags & FLAG_INVALID) ? 0u : count;
    if (writable > ESP_MAX_ENTITIES) writable = ESP_MAX_ENTITIES;
    store_u32(base, OFF_COUNT, (uint32_t)writable);

    for (size_t i = 0; i < writable; ++i) {
        const uint32_t o = ENTITIES_OFFSET + (uint32_t)i * ESP_ENTITY_STRIDE;
        const TestEntity* e = &ents[i];
        store_f32(base, o + ENT_X, e->x);
        store_f32(base, o + ENT_Y, e->y);
        store_f32(base, o + ENT_W, e->w);
        store_f32(base, o + ENT_H, e->h);
        store_u8(base, o + ENT_R, e->r);
        store_u8(base, o + ENT_G, e->g);
        store_u8(base, o + ENT_B, e->b);
        store_u8(base, o + ENT_A, e->a);
        store_u8(base, o + ENT_CATEGORY, e->category);
        uint8_t label[ESP_LABEL_MAX];
        const uint8_t n = encode_label(e->label, label);
        store_u8(base, o + ENT_LABEL_LEN, n);
        memcpy(base + o + ENT_LABEL, label, n);
    }

    *seq += 1u;                                   // 变偶：稳定，可读
    store_u64(base, OFF_SEQ, *seq);
}

int main(int argc, char** argv) {
    int static_mode = 0, invalid_mode = 0;
    double seconds = 0.0;   // 0 = 一直跑

    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--static") == 0) static_mode = 1;
        else if (strcmp(argv[i], "--invalid") == 0) invalid_mode = 1;
        else if (strcmp(argv[i], "--seconds") == 0 && i + 1 < argc) seconds = atof(argv[++i]);
    }

    if (layout_self_check() != 0) return 2;

    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);

    // 创建/清空通道。⚠️ 必须先 unlink 再 open：上次异常退出会留下尺寸/权限
    // 异常的残留对象（与 Swift 侧 EspChannelWriter.create 同因）。
    shm_unlink(ESP_CHANNEL_NAME);
    const int fd = shm_open(ESP_CHANNEL_NAME, O_CREAT | O_RDWR, 0600);
    if (fd < 0) {
        fprintf(stderr, "[writer] shm_open 失败 errno=%d (%s)\n", errno, strerror(errno));
        return 3;
    }
    if (ftruncate(fd, (off_t)TOTAL_SIZE) != 0) {
        fprintf(stderr, "[writer] ftruncate 失败 errno=%d (%s)\n", errno, strerror(errno));
        close(fd);
        return 3;
    }
    void* p = mmap(NULL, TOTAL_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (p == MAP_FAILED) {
        fprintf(stderr, "[writer] mmap 失败 errno=%d (%s)\n", errno, strerror(errno));
        close(fd);
        return 3;
    }
    close(fd);   // mmap 后可关闭 fd，映射保持有效
    uint8_t* base = (uint8_t*)p;
    memset(base, 0, TOTAL_SIZE);

    // 头部常量
    store_u32(base, OFF_MAGIC, ESP_MAGIC);
    store_u32(base, OFF_VERSION, ESP_VERSION);
    store_u32(base, OFF_HEADER_SIZE, ESP_HEADER_SIZE);
    store_u32(base, OFF_CAPACITY, ESP_MAX_ENTITIES);
    store_u32(base, OFF_STRIDE, ESP_ENTITY_STRIDE);
    store_u32(base, OFF_WRITER_PID, (uint32_t)getpid());

    printf("[writer] 通道已创建 %s（%u 字节，%u 槽位）pid=%d\n",
           ESP_CHANNEL_NAME, (unsigned)TOTAL_SIZE, (unsigned)ESP_MAX_ENTITIES, (int)getpid());
    printf("[writer] 模式：%s%s，时长：%s\n",
           static_mode ? "静态" : "运动",
           invalid_mode ? " + invalid" : "",
           seconds > 0.0 ? "限时" : "持续到 Ctrl-C");
    fflush(stdout);

    // 8 条实体：每条的初始位置/颜色/类别/标签都不同，便于在屏幕上逐一辨认。
    enum { kCount = 8 };
    TestEntity ents[kCount] = {
        {0.08f, 0.10f, 0.10f, 0.16f, 0x20, 0xE5, 0xFF, 0xFF, 1, "car-01"},   // 青：载具
        {0.24f, 0.30f, 0.08f, 0.20f, 0xFF, 0xB3, 0x3C, 0xFF, 2, "ped-02"},   // 橙：行人
        {0.40f, 0.18f, 0.12f, 0.12f, 0x7C, 0xFF, 0x6B, 0xFF, 3, "item-03"},  // 绿：道具
        {0.58f, 0.44f, 0.10f, 0.18f, 0xFF, 0x4D, 0x6D, 0xFF, 5, "danger-04"},// 红：危险
        {0.72f, 0.24f, 0.09f, 0.22f, 0xFF, 0xFF, 0xFF, 0xFF, 4, "self-05"},  // 白：自车
        {0.86f, 0.55f, 0.07f, 0.14f, 0xC0, 0x8C, 0xFF, 0xFF, 1, "car-06"},   // 紫
        {0.15f, 0.62f, 0.11f, 0.15f, 0xFF, 0xE5, 0x60, 0xFF, 1, "car-07"},   // 黄
        {0.48f, 0.70f, 0.13f, 0.11f, 0x60, 0xFF, 0xD0, 0xFF, 3, "item-08"},  // 薄荷
    };
    // 存初始值用于运动计算
    TestEntity initial[kCount];
    memcpy(initial, ents, sizeof(ents));

    const double start = uptime_seconds();
    uint64_t seq = 0;
    unsigned long frames = 0;
    double last_report = start;
    const double frame_dt = 1.0 / 30.0;   // 30Hz，与读端默认刷新率一致

    while (!g_stop) {
        const double t = uptime_seconds() - start;
        if (seconds > 0.0 && t >= seconds) break;

        if (!invalid_mode) {
            if (!static_mode) {
                // 各实体按不同相位绕椭圆运动，且尺寸做呼吸 —— 一眼能看出是活的
                for (int i = 0; i < kCount; ++i) {
                    const double phase = t * (0.6 + 0.12 * i) + i * 1.7;
                    const double cx = initial[i].x + initial[i].w * 0.5;
                    const double cy = initial[i].y + initial[i].h * 0.5;
                    const double rx = 0.06 + 0.01 * i;
                    const double ry = 0.05 + 0.008 * i;
                    const double nx = cx + rx * cos(phase);
                    const double ny = cy + ry * sin(phase * 1.3);
                    const double breath = 1.0 + 0.18 * sin(phase * 2.0);
                    ents[i].x = (float)(nx - initial[i].w * breath * 0.5);
                    ents[i].y = (float)(ny - initial[i].h * breath * 0.5);
                    ents[i].w = (float)(initial[i].w * breath);
                    ents[i].h = (float)(initial[i].h * breath);
                }
            } else {
                for (int i = 0; i < kCount; ++i) ents[i] = initial[i];
            }
        }

        // 碰撞三态演示：每 4 秒切一次 clear / hit / unknown，
        // 便于在 AuroraDrive 侧观察 `--esp-diag` 的观测值变化。
        const unsigned band = (unsigned)(t / 4.0) % 3u;
        const uint32_t collision = band == 0u ? COLLISION_CLEAR
                                : band == 1u ? COLLISION_HIT
                                             : COLLISION_UNKNOWN;

        publish(base, ents, kCount,
                invalid_mode ? FLAG_INVALID : FLAG_REFLECTION_READY,
                collision, &seq);
        ++frames;

        if (t - (last_report - start) >= 2.0) {
            last_report = uptime_seconds();
            printf("[writer] t=%.1fs frames=%lu seq=%llu collision=%u\n",
                   t, frames, (unsigned long long)seq, collision);
            fflush(stdout);
        }
        struct timespec ts = {(time_t)frame_dt,
                              (long)((frame_dt - (double)(time_t)frame_dt) * 1e9)};
        nanosleep(&ts, NULL);
    }

    printf("[writer] 结束：%lu 帧，seq=%llu\n", frames, (unsigned long long)seq);
    printf("[writer] 提示：通道对象保留（读端可能仍在读）。清理用 shm_unlink 或下次启动自动覆盖。\n");
    // 故意不 unlink：读端会在 1s 退避后看到数据过期并清空浮层，
    // 这本身就是一次「写端退出后浮层正确降级」的验证。
    munmap(p, TOTAL_SIZE);
    return 0;
}