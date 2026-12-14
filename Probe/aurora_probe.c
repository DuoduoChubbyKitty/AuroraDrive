// AuroraDrive 只读内存探测 dylib
// 关键教训：不能在任何 constructor 里解引用 GUObjectArray —— 那时引擎未初始化，会崩。
// 正确做法：constructor 只起一个后台线程，等 GEngine/GWorld 就绪后再读。
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <pthread.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>

#define OFF_GUOBJECTARRAY  0x12755b60UL
#define OFF_GWORLD         0x1279a8b0UL
#define OFF_GENGINE        0x1279ba68UL
#define OFF_GFRAMECOUNTER  0x12720508UL

static intptr_t g_slide = 0;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

static void logf_(const char *fmt, ...) {
    pthread_mutex_lock(&g_lock);
    FILE *f = fopen("/tmp/aurora_probe.log", "a");
    if (f) {
        va_list ap; va_start(ap, fmt); vfprintf(f, fmt, ap); va_end(ap);
        fclose(f);
    }
    pthread_mutex_unlock(&g_lock);
}

// 判断一个指针看起来像不属于本镜像的堆/引擎对象：
// 同进程堆地址高字节与 dylib/主映像一致；0xd4... 这种是未初始化的垃圾。
static int plausible_ptr(const void *p) {
    uintptr_t v = (uintptr_t)p;
    if (v < 0x100000000UL) return 0;          // 过低
    if (v > 0x7fffffffffUL) return 0;         // 超出用户态常见范围
    if ((v & 0x7) != 0) return 0;             // 未对齐
    return 1;
}

// 安全读取：失败返回 0，不崩
static int safe_read(const void *addr, void *out, size_t len) {
    if (!addr) return 0;
    // 用 mach_vm_read_overwrite 读自己进程，越界返回失败而不是崩溃
    mach_vm_size_t got = 0;
    kern_return_t kr = mach_vm_read_overwrite(mach_task_self(),
        (mach_vm_address_t)addr, len, (mach_vm_address_t)out, &got);
    return (kr == KERN_SUCCESS && got == len);
}

// UE5 TUObjectArray（macOS arm64）
struct FChunkedFixedUObjectArray {
    void **Objects;
    void *PreAllocated;
    int MaxElements;
    int NumElements;
    int MaxChunks;
    int NumChunks;
};

static void *probe_thread(void *arg) {
    (void)arg;
    logf_("=== aurora_probe loaded pid=%d slide=0x%lx ===\n", getpid(), (unsigned long)g_slide);

    // 等引擎初始化：GEngine 非空且有响应
    void *engine = NULL;
    for (int i = 0; i < 600; i++) {
        void *p = (void *)((char *)OFF_GENGINE + g_slide);
        void *val = NULL;
        if (safe_read(p, &val, sizeof(val)) && val && plausible_ptr(val)) { engine = val; break; }
        usleep(500000); // 0.5s
    }
    if (!engine) { logf_("[!] 等待 GEngine 超时（5分钟），放弃\n"); return NULL; }
    logf_("GEngine @ %p 就绪（等待 %.1fs）\n", engine, 0.0);

    // 再等 GUObjectArray 有元素
    struct FChunkedFixedUObjectArray arr;
    int ready = 0;
    for (int i = 0; i < 240; i++) {
        if (safe_read((void *)((char *)OFF_GUOBJECTARRAY + g_slide), &arr, sizeof(arr))
            && arr.NumElements > 1000 && arr.NumElements < 20000000
            && arr.NumChunks > 0 && arr.NumChunks < 512
            && plausible_ptr(arr.Objects)) { ready = 1; break; }
        usleep(500000);
    }
    if (!ready) { logf_("[!] GUObjectArray 未就绪 NumElements=%d\n", arr.NumElements); return NULL; }
    logf_("GUObjectArray: NumElements=%d NumChunks=%d\n", arr.NumElements, arr.NumChunks);

    // 遍历对象，统计 vtable 分布
    const int CHUNK = 65536;
    int scanned = 0;
    for (int c = 0; c < arr.NumChunks && c < 64; c++) {
        void **chunk_ptr_slot = (void **)((char *)arr.Objects + c * sizeof(void *));
        void *chunk = NULL;
        if (!safe_read(chunk_ptr_slot, &chunk, sizeof(chunk)) || !chunk) continue;
        for (int i = 0; i < CHUNK; i++) {
            void *obj = NULL;
            if (!safe_read((char *)chunk + i * sizeof(void *), &obj, sizeof(obj))) continue;
            if (!obj) continue;
            scanned++;
            void *vt = NULL;
            if (!safe_read(obj, &vt, sizeof(vt)) || !vt) continue;
            // vtable 必须在同一镜像（高字节一致）
            if (((uintptr_t)vt >> 40) != ((uintptr_t)obj >> 40)) continue;
        }
        if (scanned > 3000000) break;
    }
    logf_("扫描完成: 对象=%d\n", scanned);
    return NULL;
}

__attribute__((constructor))
static void onload(void) {
    g_slide = _dyld_get_image_vmaddr_slide(0);
    // 只起线程，绝不在 constructor 里读引擎数据
    pthread_t t;
    pthread_create(&t, NULL, probe_thread, NULL);
    pthread_detach(t);
}
