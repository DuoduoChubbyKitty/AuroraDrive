// 保守探测：只读全局变量的原始字节，不做任何数组遍历。
// 目的：验证 偏移+slide 的地址换算正确，且不会弄挂游戏。
#include <stdio.h>
#include <unistd.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>

#define OFF_GUOBJECTARRAY  0x12755b60UL
#define OFF_GWORLD         0x1279a8b0UL
#define OFF_GENGINE        0x1279ba68UL
#define OFF_GFRAMECOUNTER  0x12720508UL

static void dump(const char *name, unsigned long off, intptr_t slide) {
    void *addr = (void *)(off + slide);
    unsigned char buf[32] = {0};
    mach_vm_size_t got = 0;
    kern_return_t kr = mach_vm_read_overwrite(mach_task_self(),
        (mach_vm_address_t)addr, sizeof(buf), (mach_vm_address_t)buf, &got);

    FILE *f = fopen("/tmp/addr_probe.log", "a");
    if (!f) return;
    if (kr != KERN_SUCCESS) {
        fprintf(f, "%-16s @%p  READ FAILED kr=%d\n", name, addr, kr);
        fclose(f); return;
    }
    fprintf(f, "%-16s @%p  ", name, addr);
    for (int i = 0; i < 16; i++) fprintf(f, "%02x", buf[i]);
    // 前 8 字节按指针解释
    unsigned long long as_ptr = 0;
    for (int i = 7; i >= 0; i--) as_ptr = (as_ptr << 8) | buf[i];
    fprintf(f, "  ptr=%#llx\n", as_ptr);
    fclose(f);
}

__attribute__((constructor))
static void onload(void) {
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    FILE *f = fopen("/tmp/addr_probe.log", "a");
    if (f) { fprintf(f, "=== addr_probe pid=%d slide=%#lx ===\n", getpid(), (unsigned long)slide); fclose(f); }

    // 构造函数里 GEngine 可能还没初始化，但读全局变量本身是安全的（不崩溃）
    dump("GUObjectArray", OFF_GUOBJECTARRAY, slide);
    dump("GWorld",        OFF_GWORLD, slide);
    dump("GEngine",       OFF_GENGINE, slide);
    dump("GFrameCounter", OFF_GFRAMECOUNTER, slide);
}
