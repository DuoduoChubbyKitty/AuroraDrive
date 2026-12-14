// 最小验证：进入进程后立刻返回，不做任何内存读取
#include <stdio.h>
#include <unistd.h>
#include <mach-o/dyld.h>

__attribute__((constructor))
static void onload(void) {
    FILE *f = fopen("/tmp/min_probe.log", "a");
    if (f) {
        fprintf(f, "loaded pid=%d slide=0x%lx\n", getpid(), (unsigned long)_dyld_get_image_vmaddr_slide(0));
        fclose(f);
    }
}
