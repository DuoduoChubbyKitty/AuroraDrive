// 第二版：不用 mach_vm_read_overwrite，直接解引用（在同一进程内，地址合法就能读）
// 且只在 dyld 初始化阶段读少量字节，避免任何重调用。
#include <stdio.h>
#include <unistd.h>
#include <stdint.h>
#include <mach-o/dyld.h>

#define OFF_GUOBJECTARRAY  0x12755b60UL
#define OFF_GWORLD         0x1279a8b0UL
#define OFF_GENGINE        0x1279ba68UL
#define OFF_GFRAMECOUNTER  0x12720508UL

static void dump(const char *name, unsigned long off, intptr_t slide) {
    volatile unsigned char *p = (volatile unsigned char *)(off + slide);
    FILE *f = fopen("/tmp/addr_probe2.log", "a");
    if (!f) return;
    fprintf(f, "%-16s @%p  ", name, (void *)p);
    for (int i = 0; i < 16; i++) fprintf(f, "%02x", p[i]);
    fprintf(f, "\n");
    fclose(f);
}

__attribute__((constructor))
static void onload(void) {
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    FILE *f = fopen("/tmp/addr_probe2.log", "a");
    if (f) { fprintf(f, "=== pid=%d slide=%#lx ===\n", getpid(), (unsigned long)slide); fclose(f); }
    dump("GUObjectArray", OFF_GUOBJECTARRAY, slide);
    dump("GWorld",        OFF_GWORLD, slide);
    dump("GEngine",       OFF_GENGINE, slide);
    dump("GFrameCounter", OFF_GFRAMECOUNTER, slide);
}
