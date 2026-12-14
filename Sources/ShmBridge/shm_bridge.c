// ============================================================================
//  shm_bridge.c — shm_open / shm_unlink 的固定参数包装（实现）
//
//  为什么需要这个文件而不是在 Swift 里 @_silgen_name：见 shm_bridge.h 头注释
//  （可变参数 + mode_t 位宽不匹配 → 创建出的对象权限为 0 → EACCES）。
// ============================================================================

#include "shm_bridge.h"

#include <fcntl.h>
#include <sys/mman.h>

int aurora_shm_open(const char* name, int oflag, mode_t mode) {
    // 这里 mode 是**具名参数**，由 C 编译器按 shm_open 的 varargs 规则正确提升。
    // 不要改成宏或内联到 Swift：那样又会回到可变参数桥接的老问题。
    return shm_open(name, oflag, mode);
}

int aurora_shm_unlink(const char* name) {
    return shm_unlink(name);
}