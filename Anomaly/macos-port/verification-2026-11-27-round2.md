# macOS 移植：第二轮只读复核（2026-11-27 夜）

本轮**未改任何源码、未构建、未联网、未碰游戏进程**，只跑只读命令复核交接文档的每个数字。

## 一、复核结论：交接文档全部成立

| 项 | 交接文档声称 | 本轮实测 | 判定 |
| --- | --- | --- | --- |
| git HEAD | `e020eae` | `e020eae` | ✓ |
| 修改/未跟踪 | 64 M / 31 ?? | 64 M / 31 ?? | ✓ |
| diff 规模 | 2733 增 / 156 删 | 2733 增 / 156 删 | ✓ |
| 缺失 Win32 符号 | 28 个 / 133 处 | **28 个 / 133 处** | ✓ |
| 扫描文件数 | 740 | 692（本轮口径：只算 .cpp/.hpp/.h/.cc/.mm） | 口径差，非矛盾 |
| 热点文件第 1 名 | `manual_map.cpp` 16 | `manual_map.cpp` 16 | ✓ |
| 28 个符号在 win32_compat 中 | 全部缺失 | 逐个 `grep -c` 全为 **0** | ✓ |
| dylib 数量 | 2 | 2（5,871,616 B + 52,480 B） | ✓ |
| Core 导出符号 | 4（白名单） | `nm -gU` = **4** | ✓ |
| `builtin-plugins/` | 不存在 | 不存在 | ✓ |
| 自检程序 | 172,056 B | 172,056 B | ✓ |
| macOS 图插件注册 | 0 个 | 68 个 `add_library` 全为 STATIC；`add_library(... SHARED)` 只有 2 处（esp_writer、core） | ✓ |
| `inject_macos` 进构建 | 否 | `grep inject_macos cmake/` 空 | ✓ |
| VTableHook 生产调用方 | 零 | `grep` 排除 `src/hook/macos/` 后为空 | ✓ |
| 游戏进程 | pid 52639 | `pgrep` = 52639 | ✓ |
| Aurora installScript 含 Anomaly 段 | 无 | 两个守护进程（bpf / priority），无 Anomaly | ✓ |

## 二、行数偏差（文档需更新的过时数字）

| 文件 | 交接文档写 | 实测 |
| --- | --- | --- |
| `src/game/ue5/macos_memory_probe.cpp` | 930 | **1176** |
| `src/hook/macos/arm64_backend.cpp` | 23239 B | 488 行 |
| `src/hook/macos/vtable_hook.cpp` | 9634 B | 235 行 |
| `src/hook/macos/class_hook_adapter.cpp` | 9699 B | 208 行 |
| `include/anomaly/ue5_rtti.hpp` | — | 273 行 |
| `include/anomaly/macos_memory_probe.hpp` | 223 | **258** |
| `src/game/ue5/esp_writer.cpp` | — | 432 行 |

`macos_memory_probe.cpp` 从 930 涨到 1176 行，说明**交接文档之后有人继续写过这个文件**（对应交接 R11 第 5 条「文档低估了 capability」，实测确实实现了 `ReadWorldLocation`）。

## 三、仍成立的技术地基（复核第十三/十六节）

- 游戏二进制 `file` = `Mach-O 64-bit executable arm64`（非 arm64e，无 PAC）
- `__TEXT` maxprot = 0x5 → inline hook 不可行
- `__DATA_CONST` maxprot = 0x3，flags = 0x10（非 SG_READ_ONLY）→ vtable 可写
- 五目标全虚函数；`bl` 全量扫描 0 处直接调用
- Core dylib `platform 1`（macOS）、`minos 14.0`

## 四、本轮未做的事

- 未修改任何源码（`git status` 前后均为 64 M / 31 ??）
- 未构建、未联网、未向游戏进程写入
- 未读 `.local/`
