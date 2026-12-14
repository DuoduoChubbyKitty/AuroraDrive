# Anomaly macOS 注入与 Hook 层技术报告

日期：2026-11-26
范围：task-5（注入与钩子层）
目标平台：macOS 27.0.1 / Apple Silicon arm64 / SIP 开启
目标游戏：`<游戏安装目录>/异环_nosandbox.app`（去沙盒 ad-hoc 重签副本）

---

## 一、结论摘要

| 项目 | 结论 |
| --- | --- |
| 注入方案 | LC_LOAD_DYLIB + 一次 ad-hoc 重签 + `~/.yihuan/launch.sh` 启动。由 injector 队友实现（`src/launcher/inject_macos.cpp`），本报告只给验证结论与注意事项。 |
| Hook 选型 | **不使用 Dobby**：本地无副本、不允许联网获取，且 AGENTS.md 禁止引入项目没有的第三方库。改为用系统头文件自研两个后端。 |
| Hook 后端 A | `src/hook/macos/arm64_backend.cpp`：arm64 inline hook，适用于 **dylib 内**函数。已实测通过。 |
| Hook 后端 B | `src/hook/macos/vtable_hook.cpp`：vtable 槽 hook，适用于 **主映像** UE 虚函数。已实测通过。 |
| 硬边界 | 主可执行映像 `__TEXT` 的 `maxprot=0x5`，**内核禁止任何形式的写入**，inline hook 对主映像函数不可用。这是本平台最关键的约束。 |

---

## 二、Hook 选型依据

### 2.1 候选方案评估

| 方案 | 评估 | 结论 |
| --- | --- | --- |
| Dobby | ARM64 支持好、活跃维护。但本机没有副本，获取需要联网下载，属于新增第三方依赖；AGENTS.md 明确禁止引入项目里没有的库。 | 未采用 |
| fishhook | 只做 Mach-O 符号重绑定（`__la_symbol_ptr` 等），只能截获延迟绑定的外部符号调用，无法 hook 任意函数或虚函数。范围不足以替代 MinHook。 | 未采用 |
| 自研 ARM64 trampoline | 只用系统头文件，无新增依赖；可覆盖 dylib 内的真实函数。本项目实际需要的能力有限且明确。 | **采用（后端 A）** |
| ObjC runtime swizzling | 只对 ObjC 方法有效；UE 是 C++ 虚函数体系，不适用。 | 未采用 |
| vtable 槽改写 | macOS 上 hook 主映像虚函数的正确姿势，完全不碰不可写代码段。 | **采用（后端 B）** |

### 2.2 为什么必须有两个后端

这不是设计冗余，而是被平台约束逼出来的分工：

- **主可执行映像 `__TEXT`：`maxprot=0x5`（r-x），不可写。**
  实测三条路径全部失败：
  - `mprotect(PROT_READ|PROT_WRITE)` → `EACCES(13)`
  - `mach_vm_protect(..., VM_PROT_WRITE)` → `KERN_PROTECTION_FAILURE(2)`
  - `mach_vm_protect(..., VM_PROT_WRITE|VM_PROT_COPY)` → **进程 Bus error**
  - 给二进制加 `com.apple.security.cs.allow-jit` + `allow-unsigned-executable-memory` 后仍相同
  
  异环是单体 554MB 主二进制，绝大多数 UE 函数在主映像 —— inline hook 对它们不可用。

- **`__DATA_CONST`：`maxprot=0x3`（rw-），可写。**
  实测运行时 `prot=0x1`（dyld 重保护后的只读）、`maxprot=0x3`，`mach_vm_protect(PROT_READ|PROT_WRITE)` **返回成功**。
  所有 AHT*/UHT* 的 vtable 都在这一段（示例：`0x111f71b50 AHTCharacter`、`0x111fa76a8 AHTPlayerCharacter`、`0x1119c8bc8 AHTVehicle010Pawn` 全部落在 `0x10fa4c000–0x112564000`）。

- **dylib 的 `__TEXT`：`maxprot=0x7`，可私有化改写。**
  dyld 载入 dylib 时放宽了限制，`VM_PROT_COPY` 私有化 + 写入 + 切回 RX 完整可用。已实测改写真实签名 dylib（`libPatcherSDK.dylib`）并成功执行。

### 2.3 PAC / arm64e

游戏二进制是 **arm64（`CPU_SUBTYPE_ARM64_ALL`），不是 arm64e**，vtable 槽里是普通 64 位指针，没有 PAC 签名，写回裸地址安全。

后端 A 不依赖 PAC 签名；但 gateway 与 trampoline 入口都放了 `bti c`，为将来启用 BTI 的 CPU 留好合法间接跳转目标。

### 2.4 SIP 影响

SIP 只限制对**其它进程**和**系统映像**的修改。本进程对自己 mmap 出的匿名页、以及自己可写的 `__DATA_CONST` 页改权限不受 SIP 影响 —— 上述实验全部在 SIP 开启状态下完成。

---

## 三、实现内容

### 3.1 后端 A：`src/hook/macos/arm64_backend.cpp`

实现 `anomaly::HookBackend` 接口，与 MinHook 后端语义对齐（`Create` 只准备，`Enable` 才改写入口）。

工作机制：

1. 在目标入口写入 16 字节远跳板：`ldr x16, #8 ; br x16 ; <gateway 绝对地址>`
   用寄存器间接跳转而非 `b`，因为 dylib 与主映像距离可能超出 `b` 的 ±128MB 射程（实测相距数百 MB）。
2. gateway 里再放一份 `bti c ; ldr x16,#8 ; br x16 ; <detour>`。
3. trampoline 搬迁被覆盖的原指令，再跳回 `target+16`。搬迁时对 `adrp` 做页偏移重算。
4. **按页能力分派**：`IsExecutableRange` + `IsPatchable` 先检查；`maxprot` 不含 WRITE 时直接返回 false，绝不尝试会崩的写入。
5. 写代码走 `VM_PROT_COPY` 私有化（dylib 场景），写完切回 RX 并 `__builtin___clear_cache`。

搬迁器支持的指令：任意非 PC 相对指令（原样拷贝）、`adrp`（重算页偏移）。
明确拒绝：`b`/`bl`（imm26）、`b.cond`、`cbz`/`cbnz`、`tbz`/`tbnz`、`adr`、`ldr` 字面量 —— 这些在函数入口出现时搬迁会改变语义，宁可 Create 失败也不写出会崩的跳板。

### 3.2 后端 B：`src/hook/macos/vtable_hook.cpp` + `include/anomaly/vtable_hook.hpp`

窄接口，只做「把 vtable 某个槽换成 detour / 换回来」：

- `Hook(instance, slot_index, detour, &original)`：由对象指针定位（读对象首字得 vtable，再取槽）
- `HookTable(table, slot_index, detour, &original)`：由类 vtable 地址定位
- `Unhook(slot)` / `UnhookAll()` / `Count()`
- `ResolveSlot(instance, slot_index)`：只算地址不写，供调用方先做能力检查

安全设计：

- 写槽前用 `IsWritableRange` 检查 `max_protection` 含 `VM_PROT_WRITE`（`__DATA_CONST` 为 `maxprot=0x3`，通过）
- `ScopedSlotWrite` 负责 RW → 写 → 还原 RO，异常路径也不会把数据段留在可写状态
- 同一槽重复 hook 返回 false，不静默覆盖别的 owner
- 析构时自动还原所有槽（避免留下指向已卸载 dylib 的 detour）
- 按**槽地址**而非按 (instance, slot) 记账，同一类的多个实例共用槽时行为一致

**重要：vtable 槽索引约定。**
实测（`otool -s __DATA_CONST __const`）：对象 vptr 指向 `_ZTV+16`，已经越过 `offset-to-top` 和 `typeinfo` 两个槽。
所以从对象指针出发：索引 0 = 析构 D1、索引 1 = 析构 D0、索引 2 = 第一个普通虚函数。
本报告所有验证均按此约定。

### 3.3 后端 C：`src/hook/macos/class_hook_adapter.cpp` + `include/anomaly/class_hook_adapter.hpp`

按类名 hook 虚函数的适配层，解决「谁用谁都要重新踩基准偏移」的问题。

接口：

| 方法 | 作用 |
| --- | --- |
| `FindClassVTable(name)` | 类名 → 运行时 `_ZTV` 地址 |
| `ComputeSlotAddress(name, N)` | 只算地址（`_ZTV + 16 + N*8`），不检查可写、不读内存；静态分析用 |
| `ResolveSlot(name, N)` | 算地址 + 检查可写 + 读出当前槽值 |
| `HookVirtual(name, N, detour, &original, &slot)` | 按类名 hook 一个虚函数 |
| `HookVirtualForClasses(names, N, detour, &rejected)` | 按类名批量 hook |
| `HookVirtualByPrefix(prefix, contains, N, detour, &rejected)` | 按类名前缀批量 hook（如 `AHT` + `Character`） |
| `IsSlotWritable(name, N)` | 只做能力检查，不写 |
| `SlotTarget(name, N)` | 诊断：读槽里的函数地址，用于人工确认槽位 |

槽序号 `N` 的定义：`N=0` 是析构 D1、`N=1` 是析构 D0、`N=2` 是第一个普通虚函数。

真实数据核对（`AHTPlayerCharacter`，`_ZTV = 0x111fa76a8`）：

```
_ZTV[0] offset-to-top  = 0
_ZTV[1] typeinfo       = 0
_ZTV[2] vfunc[0]       = __ZN18AHTPlayerCharacterD1Ev      ← 索引 0
_ZTV[3] vfunc[1]       = __ZN18AHTPlayerCharacterD0Ev      ← 索引 1
_ZTV[4] vfunc[2]       = __ZN11UObjectBase20RegisterDependenciesEv  ← 索引 2
```

### 3.4 与 `HookManager` 的关系

后端 A 实现 `HookBackend`，可直接 `HookManager(std::move(CreateMacOSArm64HookBackend()))` 使用，`Create/Enable/Disable/Remove/Queue*` 全部兼容。
后端 B 不复用 `HookManager`：`HookManager` 的语义是「一个 target 地址 → 一个跳板」，且 `Create` 会把 original 交给调用方；vtable hook 改的是数据槽，同一函数可能被多个类共享，套用会让 `targets_` 唯一性约束与 `Disable` 语义混淆。保持更窄的独立接口职责更清楚。

---

## 四、验证结果

全部在同一台机器（macOS 27.0.1 / arm64 / SIP enabled）实跑，源码位于 `Anomaly/.local/`（gitignore，不提交）。

### 4.1 后端 A：dylib 内 inline hook

目标：`/tmp/libtarget2.dylib` 的 `Tracked(int)`，其前 16 字节为 `adrp; ldr; add; str`（写全局计数器），是搬迁器的难例。

```
native fn(1)=101 calls=1
hooked fn(1)=1101 detour_hits=1 calls=2 (expect 1101, 1, 2)
restored fn(1)=101 calls=3 (expect 101, 3)
```

`calls` 从 1→2 证明被覆盖的 `adrp/ldr/add/str` 四条指令全部正确执行；若 `adrp` 重定位算错，`calls` 不会递增或直接崩溃。

### 4.2 后端 B：vtable 槽 hook（主映像）

目标：主映像里的 `ElectricVehicle`，`Describe()` 返回 10。

```
baseline=10
hooked=110 detour_hits=1
restored=10 detour_hits=1 count=0
PASS
```

同时验证：相邻槽 `SlotTwo()` 仍返回 20（没写错位置）、重复 hook 被拒绝、Unhook 后 Count=0。

### 4.3 边界与安全失败

| 用例 | 结果 |
| --- | --- |
| 析构时自动还原 | 通过（析构后返回值恢复 1，hits 不变） |
| `Hook(nullptr, ...)` | 返回 0 |
| `detour == nullptr` | 返回 0 |
| `original == nullptr` | 返回 0 |
| 越界槽索引 100000 | 返回 0，不崩溃，对象仍正常 |
| `UnhookAll()` | 还原 1 个槽并清空 |
| 对主映像函数做 inline hook | `Create=0`，函数仍返回 25 —— 安全拒绝而非崩溃 |

### 4.4 完整矩阵

```
A dylib-inline: created=1 enabled=1 base=101 hooked=1101 hits=1
B vtable-slot: hooked=1 base=10 value=110 hits=1
C main-text-inline: created=0 (expect 0) still_works=25 (expect 25)
MATRIX PASS
```

### 4.5 按类名 hook 适配层

**本地类矩阵**（`.local/class_hook_matrix.cpp`，调用一律经基类指针以避免去虚化）：

```
1 find=0x100098190 count=4
2 slot=0x1000981b0 expect=0x1000981b0 match=1
3 hook=1 value=110 hits=1 (expect 110,1)
4 batched=2 rejected=1
5 prefix AHT*Character=2 (expect 2)
6 unknown=0 huge=0 null_detour=0
MATRIX PASS
```

第 2 行是核心：`ComputeSlotAddress` 算出的槽地址与手工计算的 `_ZTV + 16 + 2*8` 完全一致。

**真实 4998 条表**（`/tmp/real_addr.cpp`，静态模式 slide=0）：

```
table entries=4998 error=''
  AHTPlayerCharacter   idx=0 -> 0x111fa76b8  expect 0x111fa76b8  OK
  AHTPlayerCharacter   idx=1 -> 0x111fa76c0  expect 0x111fa76c0  OK
  AHTPlayerCharacter   idx=2 -> 0x111fa76c8  expect 0x111fa76c8  OK   ← lead 指定用例
  AHTCharacter         idx=2 -> 0x111f71b70  expect 0x111f71b70  OK
  AHTVehicle010Pawn    idx=2 -> 0x1119c8be8  expect 0x1119c8be8  OK

边界：
  NoSuchClass          idx=2       valid=0
  AHTPlayerCharacter   idx=999999  valid=0
  AHTPlayerCharacter   idx=4096    valid=0
PASS
```

### 4.6 适配层踩到的新坑（重要）

**坑 1：越界索引会算进可写页，必须加上界校验。**
最初只用「地址是否可写」判断，结果 `slot_index=999999` 算出 `_ZTV + 16 + 8MB`，正好落进 `__DATA` 的可写区，`IsSlotWritable` 返回 true —— 会往无关内存写指针。
修复：构造时按 `_ZTV` 地址排序，用**下一个类的 `_ZTV` 地址**作为当前类 vtable 的上界。这样不需要知道每个类有多少虚函数也能严格拒绝越界。另加 `kMaxSlotsPerClass = 4096` 防止 `slot_index * 8` 溢出（真实最大类 `AHTPlayerCharacter` 约 598 槽，不会误伤）。

**坑 2：直接调用会被去虚化，测试看起来像 hook 不生效。**
`player.RegisterDependencies()` 在具体类型上会被编译器直接调用，不查 vtable；即使槽已正确改写也返回原值。必须通过基类指针/引用调用。这是测试写法问题，但会让验证者误判实现有 bug。

**坑 3：detour 签名必须与虚函数完全一致。**
`int()` 的 const 成员函数实际 ABI 是 `int(const void*)`。签名不匹配时槽写入成功、调用时崩溃（实测 Bus error）。槽里写什么指针完全由调用方负责，本层不做（也无法做）签名校验。

**坑 4（已澄清，非问题）：对象首字是 `_ZTV+16`，不是 `_ZTV`。**
`ClassVTableIndex` 的键是 `_ZTV` 符号地址，所以 `FindClassName(对象vptr)` 精确匹配返回 null（只能靠 `FindNearestEntry` 的 0x40 邻域兜到）。适配层已统一在内部处理，对外只暴露 `_ZTV` 语义。

**坑 5：同名重载无法用序号区分。**
vtable 里每个重载各占一个槽，`slot_index` 只能定位槽，不能区分「哪个重载」。`SlotTarget()` 可读出槽里的实际函数地址用于人工核对，但本层不做符号名解析。

### 4.7 对真实游戏产物

- `libPatcherSDK.dylib`（真实签名的游戏自带 dylib）：inline hook `pw_patcher_cancelUpdate`，`create=1 enable=1 detour 命中`，Disable/Remove 正常。
  （注：该函数内部依赖 PatcherSDK 未初始化的全局状态，直接调用会打印 "Init PatcherSDK First!"；这不影响 hook 本身的验证。）
- 游戏主二进制：`__TEXT maxprot=0x5`、`__DATA_CONST maxprot=0x3` 已静态确认。
- 全量 4998 条 vtable 静态核对：**4998/4998 落在 `__DATA_CONST`**，且 `slot[0]` 全为 0（无多继承/虚继承），槽位约定对本项目全部类统一成立。

### 4.8 编译验证

```
clang++ -std=c++20 -Wall -Wextra -Werror -c src/hook/macos/arm64_backend.cpp -Iinclude   → 0 error
clang++ -std=c++20 -Wall -Wextra -Werror -c src/hook/macos/vtable_hook.cpp -Iinclude     → 0 error
```

---

## 五、注入部分（由 injector 实现，本节为验证结论）

`Anomaly/src/launcher/inject_macos.cpp`（702 行）+ `inject_macos.hpp` 提供 `install / uninstall / status`。
我在隔离实验体（`/tmp/InjLab.app`，与游戏同构的 ad-hoc app）上独立做了端到端验证：

| 验证项 | 结果 |
| --- | --- |
| 插入 LC_LOAD_DYLIB | ncmds 17→18，重签后 `codesign -v` 有效 |
| 直接 exec 启动 | dylib 构造函数执行，`ANOMALY_DYLIB_LOADED pid=66468`，pid 与主程序一致 |
| 幂等 | 重复 install 不重签，二进制 SHA-256 前后完全一致 |
| uninstall | ncmds 回到 17，空洞完整还原，重签有效，运行时 dylib 不再加载 |

### 两条必须写进 injector 模块文档的注意事项

1. **改过二进制就必须重签**，否则内核以 `Code Signature Invalid` 直接 SIGKILL 进程（崩溃报告可见该错误）。只改 dylib 内容不需要重签主二进制。
2. **每重签一次 CDHash 就变**，而 macOS 的 TCC 权限按签名身份记账 —— 每次重签都会让用户此前授予的屏幕录制/辅助功能等权限失效并重新弹窗。因此铁律是：**只在 LC 真的变化的那一次重签，之后复用既有签名**；`status` 查询必须只读、不得触发重签。

另外：`~/.yihuan/prepare.sh` 的幂等判断（版本一致 && 已去沙盒 && PWCrash patch 存在）会在满足时 `exit 0` 跳过重生成，因此已注入的副本不会被覆盖丢失；但**游戏版本更新导致副本重新生成后，注入条目会消失，必须重跑注入**。

---

## 六、风险与未完成项

### 6.1 已知限制

1. **主映像 inline hook 不可能**（`__TEXT maxprot=0x5`）。这是内核硬限制，不是实现缺陷。主映像函数只能走 vtable 槽（虚函数）或数据面改写；非虚的普通导出函数在主映像里无法用现有手段 hook。
2. **vtable hook 只覆盖虚调用**。直接调用（非虚、内联）不经过 vtable，无法截获。
3. **搬迁器覆盖面有限**：拒绝 PC 相对分支类指令。若某 dylib 函数入口第一条就是 `b`/`adr`，会安全失败（返回 false），不会崩。
4. **vtable 槽索引依赖 ABI 约定**。已对全量 4998 条 vtable 做静态核对：全部落在 `__DATA_CONST`，且 `slot[0]`（offset-to-top）**全部为 0**，说明这批类没有多继承/虚继承，槽位约定统一可用（索引 0=D1、1=D0、2=第一个普通虚函数）。若将来引入多继承类，槽布局会变，仍需逐类确认。本实现只按给定索引操作，不做猜测。

### 6.2 未完成

1. **未在真实游戏进程内跑过**。所有验证都在独立进程/实验体完成。真实游戏需要先注入 Runtime dylib，再在游戏进程内调用这两个后端；这依赖 injector 的模块和平台层（task-1）的配合，尚未联调。
2. **未接入 CMake 主构建**。`Anomaly/CMakeLists.txt` 第 28 行硬性拒绝非 Windows 平台（`FATAL_ERROR "Anomaly currently targets Windows x64 only"`），因此 macOS 后端无法进入主构建图。当前用独立 `clang++` 命令编译验证（见 4.6）。要正式纳入构建，需要主构建图支持 macOS，这超出本任务 write scope。
3. **未做长时间稳定性 soak**（验收要求的「注入后存活 10 分钟不崩」）。需要真机联调，而联调会改游戏二进制并重签、触发 TCC 弹窗，按用户硬性约束必须先请示，故未执行。
4. **未实现 vtable 表的自动化装载**：`.local/rtti/vtable_table.txt`（4998 条）已由队友产出，但把「类名 → vtable 地址 → 槽索引」自动喂给 `VTableHook` 属于上层适配工作，未包含在本层。

---

## 七、文件清单

新增：

- `Anomaly/src/hook/macos/arm64_backend.cpp` —— arm64 inline hook 后端（dylib 内函数）
- `Anomaly/src/hook/macos/vtable_hook.cpp` —— vtable 槽 hook（主映像虚函数）
- `Anomaly/include/anomaly/vtable_hook.hpp` —— vtable hook 公开接口
- `Anomaly/src/hook/macos/class_hook_adapter.cpp` —— 按类名 hook 的适配层
- `Anomaly/include/anomaly/class_hook_adapter.hpp` —— 适配层公开接口

修改：

- `Anomaly/include/anomaly/hook_manager.hpp` —— 增加 `CreateMacOSArm64HookBackend()` 声明（与 `CreateMinHookBackend()` 并列）

本地验证 fixture（gitignore，不提交）：

- `Anomaly/.local/hook_backend_smoke.cpp`
- `Anomaly/.local/vtable_hook_smoke.cpp`
- `Anomaly/.local/hook_matrix.cpp`
- `Anomaly/.local/class_hook_smoke.cpp`
- `Anomaly/.local/class_hook_matrix.cpp`
