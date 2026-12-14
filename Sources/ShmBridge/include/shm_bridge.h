// ============================================================================
//  shm_bridge.h — POSIX shm_open 的固定参数 C 桥
//
//  【为什么必须有这个 C 文件，而不是在 Swift 里 @_silgen_name】
//  `shm_open` 在 C 里声明为：
//      int shm_open(const char* name, int oflag, ... /* mode_t mode */);
//  第三个参数是**可变参数**。C 调用方传 mode_t 时，编译器按 ABI 规则把它
//  提升为 int 放进通用寄存器/栈；而 Swift 用 `@_silgen_name` 声明成
//  `(UnsafePointer<CChar>, Int32, mode_t)` 时，mode_t 是 **UInt16（2 字节）**，
//  Swift 只写低 16 位，高 16/48 位是未初始化的残值。libc 从 varargs 按
//  int/64 位读取时拿到错位的值 → 创建出的 shm 对象权限变成 0
//  （实测 fstat 显示 mode=0o0），于是**连创建者自己都打不开**（EACCES）。
//
//  2026-11-27 实测记录（这就是本文件存在的全部理由）：
//    · C 程序创建 → C 程序读取：OK
//    · Swift（@_silgen_name 桥接）创建 → C 程序读取：EACCES
//    · 同一 Swift 进程创建后立即 O_RDONLY 重开：EACCES
//    · fstat 该对象：mode=0o0、uid 正常
//  结论：`@_silgen_name` 不能用于桥接**可变参数**的 shm_open。
//
//  【本桥的做法】
//  在 C 侧写死三参数签名，由 C 编译器负责正确提升 mode_t；Swift 调这个
//  普通固定参数函数即可。与项目里 `Vendor/OpenCVFlow/flow_bridge.cpp`
//  「Swift 不能直接 import C++，用一层薄 C 桥」是同一个思路。
// ============================================================================

#pragma once

#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 创建/打开 POSIX 共享内存对象（shm_open 的固定参数包装）。
///
/// - Parameters:
///   - name: 以 `/` 开头的 POSIX 名字（如 `/aurora_esp_v1`）
///   - oflag: 与 shm_open 相同的标志位
///   - mode: 权限位（仅当 oflag 含 O_CREAT 时生效）
/// - Returns: 文件描述符；失败时返回 -1 并设置 errno
int aurora_shm_open(const char* name, int oflag, mode_t mode);

/// shm_unlink 的包装（同样是为了让 Swift 侧只有一处系统调用入口）。
int aurora_shm_unlink(const char* name);

#ifdef __cplusplus
}
#endif