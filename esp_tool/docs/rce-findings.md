# macOS 远程代码执行验证结果（2026-11-27）

## 结论：可行

在**不注入 dylib、不重签二进制**的前提下，通过 `task_for_pid` 能在目标进程内执行代码。

## 实测证据

```
执行前 CPU: 0.0%
执行后 CPU: 92.5%      ← 注入的自旋线程在跑
目标线程数: 2          ← 1 → 2
```

## 关键技术点

1. **macOS 强制 W^X，但不是完全禁止可执行内存**
   - `mach_vm_allocate` 得到 RW
   - `mach_vm_protect(RX)` **成功**（kr=0）
   - `mach_vm_protect(RWX)` 失败（kr=2 KERN_PROTECTION_FAILURE）
   - 正确顺序：allocate(RW) → write(code) → protect(RX) → thread_create_running

2. **thread_create_running 需要完整的 arm_thread_state64_t**
   - `__pc` = 代码地址
   - `__sp` = 单独分配的栈顶（必须另分配，不能复用代码页）
   - 必须传 `ARM_THREAD_STATE64_COUNT`

3. **测试进程本身是 adhoc linker-signed、无 hardened runtime**
   - 即使这样也受 W^X 约束
   - 说明这不是签名问题，是内核级策略

## 对游戏的意义

这条路能触发游戏内的蓝图函数（如 `ExecuteUbergraph_Updater_P`），
且不需要：
- 重签游戏二进制
- 落盘写任何文件
- 加载额外 dylib

但它**仍然是往目标进程写内存 + 执行代码**，反作弊会检测到异常线程。

## 踩过的坑

- 符号名带下划线前缀：`nm` 里是 `_g_marker` 不是 `g_marker`
- 基址计算：`nm` 给的是静态 vmaddr（0x1000...），需减去 0x100000000 再加运行时基址
