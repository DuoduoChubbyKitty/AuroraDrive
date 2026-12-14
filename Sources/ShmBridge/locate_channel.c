// ============================================================================
//  locate_channel.c — 定位通道 /aurora_locate_v1 写端实现（纯 C）
//
//  【为什么是 C 而不是 Swift】用户明确要求「用纯 C / C++ 写」。且 shm_open 是
//    可变参数函数，Swift 侧 `@_silgen_name` 桥接会让 mode_t（UInt16）位宽不匹配
//    → 创建出的对象权限恒为 0o0 → 连创建者自己都打不开（EACCES）。
//    完整实测记录见 `shm_bridge.h:4-19`。本文件一律走 `aurora_shm_open`。
//
//  【映射生命周期】`create`/`open` 建映射后**常驻**，`write` 只用指针 +
//    memcpy，不重复 mmap。15Hz × 每秒 15 次 mmap/munmap 是无谓的系统调用。
//    进程内单写端（AuroraDrive UI 主线程 tick），故用单静态句柄即可；
//    重复 create/open 会先关掉上一个（见 ensure_closed）。
//
//  【seq 奇偶协议】写记录前置奇（写入中）、写完后置偶（本代完成）。
//    读端读到奇数 → 复读，避免读到半新半旧的撕裂快照。
//    与 `/aurora_equip_v1` 的「seq 偶奇 + 前后复读」同语义。
// ============================================================================

#include "locate_channel.h"
#include "shm_bridge.h"

#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

// 写端单例状态。`g_map == NULL` 表示尚未 create/open。
static int   g_fd  = -1;
static void* g_map = NULL;

// ── 偏移写助手（memcpy 避免严格别名/未对齐问题；编译器会内联成单条指令）──
static inline void put_u32(void* base, size_t off, uint32_t v) {
    memcpy((char*)base + off, &v, sizeof(v));
}
static inline void put_u64(void* base, size_t off, uint64_t v) {
    memcpy((char*)base + off, &v, sizeof(v));
}
static inline void put_f64(void* base, size_t off, double v) {
    memcpy((char*)base + off, &v, sizeof(v));
}
static inline uint64_t get_u64(const void* base, size_t off) {
    uint64_t v = 0;
    memcpy(&v, (const char*)base + off, sizeof(v));
    return v;
}

// 关闭并清空当前映射（不 unlink：通道生命周期归 create）。
static void ensure_closed(void) {
    if (g_map != NULL) {
        munmap(g_map, AURORA_LOCATE_TOTAL_SIZE);
        g_map = NULL;
    }
    if (g_fd >= 0) {
        close(g_fd);
        g_fd = -1;
    }
}

// 把 fd 映射进来并初始化头部。成功返回 0，失败返回 -1（errno 已设）。
static int map_and_init(int fd, int reset_contents) {
    if (ftruncate(fd, (off_t)AURORA_LOCATE_TOTAL_SIZE) != 0) {
        return -1;
    }
    void* m = mmap(NULL, AURORA_LOCATE_TOTAL_SIZE,
                   PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (m == MAP_FAILED) {
        return -1;
    }
    if (reset_contents) {
        memset(m, 0, AURORA_LOCATE_TOTAL_SIZE);
    }

    // 头部常量。先写几何字段，再写 magic —— 读端以 magic 为「已初始化」判据。
    put_u32(m, LOC_OFF_VERSION,     AURORA_LOCATE_VERSION);
    put_u32(m, LOC_OFF_HEADER_SIZE, AURORA_LOCATE_HEADER_SIZE);
    put_u32(m, LOC_OFF_CAPACITY,    AURORA_LOCATE_CAPACITY);
    put_u32(m, LOC_OFF_STRIDE,      AURORA_LOCATE_STRIDE);
    put_u32(m, LOC_OFF_FLAGS,       0u);
    put_u32(m, LOC_OFF_COUNT,       AURORA_LOCATE_CAPACITY);
    put_u32(m, LOC_OFF_WRITER_PID,  (uint32_t)getpid());
    put_u32(m, LOC_OFF_ERROR_CODE,  0u);
    put_u64(m, LOC_OFF_SEQ,         0u);   // 偶数 = 已提交
    put_f64(m, LOC_OFF_HEARTBEAT,   0.0);
    put_u64(m, LOC_OFF_RECORD_SEQ,  0u);
    __sync_synchronize();
    put_u32(m, LOC_OFF_MAGIC,       AURORA_LOCATE_MAGIC);

    g_fd  = fd;
    g_map = m;
    return 0;
}

int aurora_locate_create(void) {
    // 先摘掉旧对象：上一个进程可能留下陈旧快照，读端会当成本进程的真值显示。
    // 单实例保证：AuroraDrive UI 进程有 ui.lock 单实例锁，不存在两个写端。
    (void)aurora_shm_unlink(AURORA_LOCATE_NAME);

    int fd = aurora_shm_open(AURORA_LOCATE_NAME, O_CREAT | O_RDWR, 0600);
    if (fd < 0) {
        return -1;
    }
    ensure_closed();
    if (map_and_init(fd, 1) != 0) {
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }
    return g_fd;
}

int aurora_locate_open(void) {
    int fd = aurora_shm_open(AURORA_LOCATE_NAME, O_RDWR, 0);
    if (fd < 0) {
        return -1;
    }
    ensure_closed();
    // 附着到已有通道：**不**清零（保留上一写端写好的头部与最后一帧）。
    if (map_and_init(fd, 0) != 0) {
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }
    // writer_pid 换成当前进程（诊断用）。
    put_u32(g_map, LOC_OFF_WRITER_PID, (uint32_t)getpid());
    return g_fd;
}

int aurora_locate_write(int fd, const aurora_locate_record* rec,
                        uint32_t flags, double heartbeat_seconds,
                        uint64_t source_seq) {
    if (g_map == NULL || g_fd < 0 || rec == NULL) {
        errno = EBADF;
        return -1;
    }
    if (fd != g_fd) {
        // 句柄不匹配：调用方拿的是旧 fd（已 close）。拒绝而不是写错对象。
        errno = EBADF;
        return -1;
    }

    // ── 奇：进入写入中 ──────────────────────────────────────────────
    uint64_t seq = get_u64(g_map, LOC_OFF_SEQ);
    put_u64(g_map, LOC_OFF_SEQ, seq | 1u);
    __sync_synchronize();

    // ── 写记录（128B 槽位，只覆盖前 56B，其余保留）─────────────────
    memcpy((char*)g_map + LOC_RECORD_OFFSET, rec, sizeof(*rec));

    // ── 写头部易变字段 ─────────────────────────────────────────────
    put_u32(g_map, LOC_OFF_FLAGS,       flags);
    put_u32(g_map, LOC_OFF_ERROR_CODE,  0u);
    put_f64(g_map, LOC_OFF_HEARTBEAT,    heartbeat_seconds);
    put_u64(g_map, LOC_OFF_RECORD_SEQ,   source_seq);
    __sync_synchronize();

    // ── 偶：本代提交完成 ────────────────────────────────────────────
    put_u64(g_map, LOC_OFF_SEQ, (seq | 1u) + 1u);
    return 0;
}

void aurora_locate_close(int fd) {
    if (fd >= 0 && fd != g_fd) {
        // 不是当前持有的句柄：只关 fd，不动映射。
        close(fd);
        return;
    }
    ensure_closed();
}
