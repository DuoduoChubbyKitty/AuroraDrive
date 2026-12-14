// ============================================================================
//  esp_writer_test.cpp — ESP 写端逻辑的端到端验证（不入产品构建）
//
//  【为什么需要它】
//  `esp_writer.cpp` 是给游戏进程用的，但它的核心逻辑（分页取实体 → 投影
//  8 个角 → 归一化 → 写共享内存）**不依赖真实游戏**：只要按 SDK 契约伪造
//  出 `anomaly.ue5.ahud` 和 `anomaly.nte.entities` 两个服务，就能在普通
//  进程里驱动它，并检查共享内存里最终出现了什么。
//  这样验证的是**真实的写端代码**（直接 include 源文件，不是复制逻辑）。
//
//  【为什么不直接用真游戏】
//  1. 游戏需要人工启动，且要等 UE 引擎初始化；
//  2. Anomaly 的 macOS 注入层（task-5）尚未完成，Runtime 还进不了游戏进程；
//  3. 投影是否正确依赖真实相机矩阵，而本测试要验的是**坐标换算与协议写入**
//     这两段纯逻辑，它们与相机无关。
//
//  【用法】
//    c++ -std=c++20 -O2 -I <anomaly>/include -I <anomaly>/build-macos/generated/sdk-build/include \
//        -D ANOMALY_USE_CONFIGURED_VERSION=1 \
//        Anomaly/src/game/ue5/esp_writer.cpp Probe/esp_writer_test.cpp -o /tmp/esp_writer_test
//    /tmp/esp_writer_test
// ============================================================================

// 直接包含待测源文件：这样能访问它内部的匿名 namespace 实现。
// 代价是它自带的 AnomalyPluginEntryV1 会一起被编译进来 —— 本测试不调用它，
// 只调 OnAhudFrame，所以无副作用。
#include "game/ue5/esp_writer.cpp"

#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <thread>
#include <vector>

namespace {

int g_pass = 0;
int g_fail = 0;

void Check(bool condition, const char* name, const char* detail = "") {
    if (condition) {
        ++g_pass;
        std::printf("  \u2713 %s%s%s\n", name, *detail ? " — " : "", detail);
    } else {
        ++g_fail;
        std::printf("  \u2717 %s%s%s\n", name, *detail ? " — " : "", detail);
    }
}

// ── 伪造数据 ────────────────────────────────────────────────────────────
// 两个实体：
//   · 自车：世界坐标 (0,0,0)，包围盒 ±100
//   · 敌人：世界坐标 (500,0,200)，包围盒 ±50
struct FakeEntity final {
    double center[3];
    double extent[3];
    std::uint32_t flags;
    std::uint64_t class_id;
    std::uint32_t class_name_id;
};

std::vector<FakeEntity> g_fake_entities;

// ── 伪造 AHUD project() ─────────────────────────────────────────────────
// 用一个简化的透视投影：屏幕坐标 = 视口中心 + 世界 XZ 偏移 * 比例。
// 关键：投影结果必须是**确定的**，这样测试才能算出期望的归一化包围盒。
constexpr float kViewportW = 1920.0f;
constexpr float kViewportH = 1080.0f;
constexpr float kPixelsPerWorldUnit = 0.5f;

int ANOMALY_CALL FakeProject(void* /*user*/, const double world[3],
                             float screen[2], double* depth) {
    // 与真实投影一致的形状：把世界点映射到视口内
    screen[0] = kViewportW * 0.5f + static_cast<float>(world[0]) * kPixelsPerWorldUnit;
    screen[1] = kViewportH * 0.5f + static_cast<float>(world[2]) * kPixelsPerWorldUnit;
    if (depth != nullptr) *depth = 1000.0;
    return 1;   // 0 = 成功（SDK 约定：project 返回 0 表示成功）
}

// ── 伪造实体服务 frame() / page() ───────────────────────────────────────
AnomalyStatusV1 ANOMALY_CALL FakeFrame(void* /*user*/, AnomalyNteEntityFrameV1* frame) {
    if (frame == nullptr) return {ANOMALY_STATUS_V1_INVALID_ARGUMENT, 0, {}};
    frame->generation = 7;                                     // 固定世代
    frame->sequence = 1;
    frame->entity_count = static_cast<std::uint32_t>(g_fake_entities.size());
    frame->flags = ANOMALY_NTE_SNAPSHOT_V1_VALID;               // 完整快照
    return {ANOMALY_STATUS_V1_OK, 0, {}};
}

AnomalyStatusV1 ANOMALY_CALL FakePage(void* /*user*/,
                                      const AnomalyNteEntityPageRequestV1* request,
                                      AnomalyNteEntitySnapshotV1* destination,
                                      AnomalyNteEntityPageResultV1* result) {
    if (request == nullptr || destination == nullptr || result == nullptr) {
        return {ANOMALY_STATUS_V1_INVALID_ARGUMENT, 0, {}};
    }
    const std::uint32_t total = static_cast<std::uint32_t>(g_fake_entities.size());
    const std::uint32_t offset = request->offset;
    std::uint32_t returned = 0;
    if (offset < total) {
        const std::uint32_t remaining = total - offset;
        returned = remaining < request->capacity ? remaining : request->capacity;
        for (std::uint32_t i = 0; i < returned; ++i) {
            const FakeEntity& src = g_fake_entities[offset + i];
            AnomalyNteEntitySnapshotV1& dst = destination[i];
            dst.struct_size = sizeof(dst);
            dst.flags = ANOMALY_NTE_SNAPSHOT_V1_VALID;
            dst.handle.generation = 7;
            dst.entity_id = 1000 + offset + i;
            dst.class_id = src.class_id;
            dst.class_name_id = src.class_name_id;
            for (int axis = 0; axis < 3; ++axis) {
                dst.bounds_center[axis] = src.center[axis];
                dst.bounds_extent[axis] = src.extent[axis];
            }
            dst.flags = src.flags;
        }
    }
    result->generation = 7;
    result->sequence = 1;
    result->total_matches = total;
    result->returned = returned;
    result->next_offset = offset + returned;
    result->flags = ANOMALY_NTE_SNAPSHOT_V1_VALID;
    return {ANOMALY_STATUS_V1_OK, 0, {}};
}

// 用伪造服务驱动 OnAhudFrame（不带实体服务：验证降级路径）
void RunOneFrameWithoutEntities() {
    AnomalyUe5AhudFrameV1 frame {};
    frame.struct_size = sizeof(frame);
    frame.viewport_width = static_cast<std::uint32_t>(kViewportW);
    frame.viewport_height = static_cast<std::uint32_t>(kViewportH);
    frame.project = FakeProject;
    g_writer.entities = nullptr;
    OnAhudFrame(nullptr, &frame);
}

// 用伪造服务驱动 OnAhudFrame
void RunOneFrame() {
    AnomalyUe5AhudFrameV1 frame {};
    frame.struct_size = sizeof(frame);
    frame.viewport_width = static_cast<std::uint32_t>(kViewportW);
    frame.viewport_height = static_cast<std::uint32_t>(kViewportH);
    frame.user = nullptr;
    frame.project = FakeProject;

    AnomalyNteEntitiesServiceV1 entities {};
    entities.struct_size = sizeof(entities);
    entities.frame = FakeFrame;
    entities.page = FakePage;
    g_writer.entities = &entities;

    OnAhudFrame(nullptr, &frame);
}

// 快照标记为 PARTIAL 的一帧（验证写端拒绝发布）
AnomalyStatusV1 ANOMALY_CALL PartialFrame(void* /*user*/, AnomalyNteEntityFrameV1* frame) {
    if (frame == nullptr) return {ANOMALY_STATUS_V1_INVALID_ARGUMENT, 0, {}};
    frame->generation = 8;
    frame->entity_count = 1;
    frame->flags = ANOMALY_NTE_SNAPSHOT_V1_PARTIAL;   // ← 不完整
    return {ANOMALY_STATUS_V1_OK, 0, {}};
}

void RunOneFrameWithPartial() {
    AnomalyUe5AhudFrameV1 frame {};
    frame.struct_size = sizeof(frame);
    frame.viewport_width = static_cast<std::uint32_t>(kViewportW);
    frame.viewport_height = static_cast<std::uint32_t>(kViewportH);
    frame.project = FakeProject;

    AnomalyNteEntitiesServiceV1 entities {};
    entities.struct_size = sizeof(entities);
    entities.frame = PartialFrame;
    entities.page = FakePage;
    g_writer.entities = &entities;

    // 先清掉上一帧的 count，才能确认本帧确实没写
    StoreU32(g_writer.base, kOffCount, 0);
    OnAhudFrame(nullptr, &frame);
}

}  // namespace

int main(int argc, char** argv) {
    std::printf("═══ ESP 写端逻辑端到端验证 ═══\n");

    // ── 准备 ────────────────────────────────────────────────────────────
    if (!CreateChannel()) {
        std::printf("  \u2717 创建共享内存失败\n");
        return 1;
    }
    std::printf("  通道已创建（%zu 字节）\n", kTotalSize);

    // 两个实体：自车在原点，敌人右前方
    g_fake_entities = {
        {{0.0, 0.0, 0.0}, {100.0, 100.0, 100.0},
         ANOMALY_NTE_SNAPSHOT_V1_VALID | ANOMALY_NTE_ENTITY_V1_LOCAL_PLAYER, 1, 11},
        {{500.0, 0.0, 200.0}, {50.0, 50.0, 50.0}, ANOMALY_NTE_SNAPSHOT_V1_VALID, 2, 22},
    };

    RunOneFrame();

    // ── 校验头部 ────────────────────────────────────────────────────────
    std::printf("\n── 头部 ──\n");
    const auto magic = *reinterpret_cast<const std::uint32_t*>(g_writer.base + kOffMagic);
    const auto version = *reinterpret_cast<const std::uint32_t*>(g_writer.base + kOffVersion);
    const std::uint32_t count = *reinterpret_cast<const std::uint32_t*>(g_writer.base + kOffCount);
    const std::uint32_t flags = *reinterpret_cast<const std::uint32_t*>(g_writer.base + kOffFlags);
    const std::uint64_t seq = *reinterpret_cast<const std::uint64_t*>(g_writer.base + kOffSeq);
    const double heartbeat = *reinterpret_cast<const double*>(g_writer.base + kOffHeartbeat);

    Check(magic == kChannelMagic, "magic 正确", "");
    Check(version == kChannelVersion, "版本正确", "");
    Check(count == 2, "实体数 = 2", "");
    Check((flags & kFlagReflectionReady) != 0, "reflectionReady 置位", "");
    Check(seq % 2 == 0, "seq 是偶数（稳定态）", "");
    Check(heartbeat > 0, "心跳时间有效", "");

    // 碰撞必须是 unknown（本插件没有碰撞观测源，写 clear 会污染 RL 口径）
    const auto collision = *reinterpret_cast<const std::uint32_t*>(g_writer.base + kOffCollision);
    Check(collision == static_cast<std::uint32_t>(CollisionState::kUnknown),
          "碰撞三态 = unknown（不冒充 clear）", "");

    // ── 校验实体坐标 ────────────────────────────────────────────────────
    std::printf("\n── 实体坐标（归一化，左上原点）──\n");
    for (std::uint32_t i = 0; i < count; ++i) {
        const std::size_t o = kEntitiesOffset + i * kEntityStride;
        const float x = *reinterpret_cast<const float*>(g_writer.base + o + kOffEntX);
        const float y = *reinterpret_cast<const float*>(g_writer.base + o + kOffEntY);
        const float w = *reinterpret_cast<const float*>(g_writer.base + o + kOffEntW);
        const float h = *reinterpret_cast<const float*>(g_writer.base + o + kOffEntH);
        std::printf("     [%u] (%.4f, %.4f) %.4f x %.4f\n", i, x, y, w, h);
        Check(x >= -0.5f && x <= 1.5f && y >= -0.5f && y <= 1.5f,
              "归一化坐标在合理范围", "");
        Check(w > 0.0f && h > 0.0f, "包围盒尺寸为正", "");
    }

    // 自车：世界 (0,0,0) ± 100，投影后中心在视口正中 (960,540)
    //   X: 960/1920 = 0.5，Y: 540/1080 = 0.5
    //   宽: 200 世界单位 * 0.5 px/unit = 100 px → 100/1920 ≈ 0.0521
    {
        const std::size_t o = kEntitiesOffset;
        const float x = *reinterpret_cast<const float*>(g_writer.base + o + kOffEntX);
        const float y = *reinterpret_cast<const float*>(g_writer.base + o + kOffEntY);
        const float w = *reinterpret_cast<const float*>(g_writer.base + o + kOffEntW);
        const float h = *reinterpret_cast<const float*>(g_writer.base + o + kOffEntH);
        const float expected_w = 100.0f / kViewportW;
        const float expected_h = 100.0f / kViewportH;
        Check(std::abs(x - (0.5f - expected_w * 0.5f)) < 1e-4f,
              "自车 X = 视口中心减去半宽", "");
        Check(std::abs(y - (0.5f - expected_h * 0.5f)) < 1e-4f,
              "自车 Y = 视口中心减去半高（左上原点）", "");
        Check(std::abs(w - expected_w) < 1e-4f, "自车宽 = 200世界单位 × 0.5px / 1920", "");
    }

    // 类别：自车应为 kSelfVehicle
    {
        const std::uint8_t cat = g_writer.base[kEntitiesOffset + kOffEntCategory];
        Check(cat == static_cast<std::uint8_t>(Category::kSelfVehicle),
              "自车类别 = kSelfVehicle", "");
    }

    // ── 校验降级路径 ────────────────────────────────────────────────────
    std::printf("\n── 降级路径 ──\n");
    // 1) 没有实体服务时，应发布「reflectionReady + count=0」
    g_writer.entities = nullptr;
    RunOneFrameWithoutEntities();
    {
        const std::uint32_t c = *reinterpret_cast<const std::uint32_t*>(g_writer.base + kOffCount);
        Check(c == 0, "无实体服务 → count=0（不保留上一帧）", "");
    }

    // 2) 快照 PARTIAL 时不应发布实体
    //    把服务换回「PARTIAL」版本，验证写端拒绝发布
    g_fake_entities.clear();
    g_writer.entities = nullptr;
    RunOneFrameWithPartial();
    {
        const std::uint32_t c = *reinterpret_cast<const std::uint32_t*>(g_writer.base + kOffCount);
        Check(c == 0, "快照 PARTIAL → 不发布实体（不画半帧数据）", "");
    }

    // --keep：保留通道并持续刷新，供 AuroraDrive 浮层做端到端验证。
    //   否则测试结束就 DestroyChannel，读端无从观察。
    bool keep = false;
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--keep") == 0) keep = true;
    }
    if (keep) {
        std::printf("\n[keep] 通道保持打开，30Hz 刷新 60 秒（供 AuroraDrive 浮层验证）\n");
        g_fake_entities = {
            {{0.0, 0.0, 0.0}, {100.0, 0.0, 100.0},
             ANOMALY_NTE_SNAPSHOT_V1_VALID | ANOMALY_NTE_ENTITY_V1_LOCAL_PLAYER, 1, 11},
            {{-600.0, 0.0, -300.0}, {60.0, 0.0, 60.0}, ANOMALY_NTE_SNAPSHOT_V1_VALID, 2, 22},
            {{700.0, 0.0, 250.0}, {80.0, 0.0, 80.0}, ANOMALY_NTE_SNAPSHOT_V1_VALID, 2, 22},
        };
        for (int frame = 0; frame < 1800; ++frame) {
            // 让实体缓慢移动，截图能看出是活的
            const double phase = static_cast<double>(frame) * 0.05;
            g_fake_entities[1].center[0] = -600.0 + 200.0 * std::cos(phase * 0.7);
            g_fake_entities[1].center[2] = -300.0 + 150.0 * std::sin(phase * 0.9);
            g_fake_entities[2].center[0] = 700.0 + 250.0 * std::cos(phase * 0.5 + 2.0);
            RunOneFrame();
            std::this_thread::sleep_for(std::chrono::milliseconds(33));
        }
    }
    DestroyChannel();
    std::printf("\n═══ 结果：%d 通过 / %d 失败 ═══\n", g_pass, g_fail);
    return g_fail == 0 ? 0 : 1;
}