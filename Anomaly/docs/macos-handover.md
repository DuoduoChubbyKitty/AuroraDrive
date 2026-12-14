# macOS 移植交接：Anomaly 读内存 / 改内存 / ESP 浮层

状态：**离线可验证部分全部完成并通过；真机运行验证因屏幕锁定未做。**
本文只写「做到了什么、证据在哪、还差什么」，技术细节见同目录三份分阶段报告。

---

## 一、一句话结论

Anomaly 本体已经能在 macOS（arm64）上构建、加载、启动、运行、停止；注入器能装也能
**逐字节精确还原**（0 字节差异）；内存探测的 selftest 有 18 组、共 27 项检查全部通过。

**已在真实游戏进程内验证**：符号锚点唯一命中 → 解析出 `GObjects` → 读出
`count=12272 / numChunks=1` → 枚举出 11 种 vtable 分布合理（见第四节）。

**仍未验证**：AHT 角色/载具类识别、真实 `Velocity` 读取、ESP 浮层出框。
原因是游戏卡在加载阶段（锁屏下 shader 编译走不完，对象数恒定 12272 不增长），
**不是实现缺失**。阻塞机制见第四节的 ASP 日志证据。

---

## 二、已完成的交付物

| 产物 | 路径 | 规模 |
| --- | --- | --- |
| Core dylib | `build-macos/bin/Anomaly/Anomaly.Core.dylib` | 5.6 MB，arm64，minos 14.0 |
| ESP 写端插件 | `build-macos/plugins/EspWriter/` | 51 KB（含 manifest + locales） |
| 内存探测自检 | `build-macos/anomaly_probe_selftest` | 166 KB |
| 静态库 | `build-macos/*.a` | 65 个 |
| vtable 清单 | `profiles/nte/nte-class-vtables.json` | 4998 条 |
| 构建图 | `cmake/anomaly_macos.cmake` + `CMakePresets.json` 的 `macos-arm64` | — |

构建命令（`DEVELOPER_DIR` 是必须的，原因见第三节）：

```bash
cd Anomaly
DEVELOPER_DIR=/Library/Developer/CommandLineTools cmake --preset macos-arm64
DEVELOPER_DIR=/Library/Developer/CommandLineTools cmake --build --preset macos-arm64
```

---

## 三、已验证的事实与证据

### 1. Core dylib 能构建、能加载、能跑完整生命周期

- 四个 C ABI 入口全部导出，且经导出白名单收窄（1084 → 4 个符号）：
  `_AnomalyStart` / `_AnomalyRequestStop` / `_AnomalyGetState` / `_AnomalyWaitForStop`
- `dlopen` 成功，失败时不留半初始化状态
- 状态流转实测：`DORMANT → BOOTSTRAPPING(1) → RUNNING(5) → STOPPED`，
  `AnomalyStart` 返回 0，`AnomalyWaitForStop` 返回 0

**注意**：`AnomalyStartInfo` 是 **56 字节**（`ANOMALY_START_INFO_V1_SIZE`），
传小于它会被 `ValidateStartInfo` 以 `ERROR_INSUFFICIENT_BUFFER(122)` 拒绝。
早期用 24 字节结构体测过，症状是「启动一直失败但看不出原因」。

### 2. 注入器能装、能还原、能判断会不会弹权限框

- 对 528 MB 副本实测：安装成功写入 `LC_LOAD_DYLIB` 并签名，`UninstallDylib` 后
  **与备份逐字节差异 0 字节 / 554,052,496 字节**，CDHash 与原始完全一致
- `QueryDylibInstallStatus().tcc_invalidation_expected` 的判据是
  「当前签名相对备份是否变化」，与状态文件是否齐全无关 —— 状态丢失也不能掩盖
  「会弹窗」这个事实。实测：注入后 `=1`（会问），还原后 `=0`（不会问）
- **重复安装返回 `None` 而不是 `AlreadyInjected` 是设计行为**：已注册且 CDHash
  未变时直接返回成功，避免无意义重签（那才会让 TCC 权限失效）

### 3. 符号锚点在真实二进制上唯一命中

在 554 MB 真实游戏二进制上扫描，四个全局符号**各自唯一命中**，解析值与 `nm` 完全一致：

| 符号 | 锚点 vmaddr | 解析结果 | 段 |
| --- | --- | --- | --- |
| `ue5.GObjects` | `0x100ff4eb8` | `0x112755b60` | `__DATA` |
| `ue5.GWorld` | `0x10322dd38` | `0x11279a8b0` | `__DATA` |
| `ue5.GEngine` | `0x10255fff4` | `0x11279ba68` | `__DATA` |
| `ue5.FNamePool` | `0x100f51a70` | `0x11282af80` | `__DATA` |

算法：`目标 = 锚点运行时地址 + resolve.addend`。**早期情报里
`_GUObjectArray=0x12755b60` 是笔误，真实值是 `0x112755b60`** —— 带错的参照值
去排查会把正确行为当成 bug。

### 4. vtable 类识别：4998 条全量匹配

与 `nm` 导出的 `__ZTV` 符号交叉核对：**4998 条全部地址一致，0 条不符，0 条缺失**。
五个关键类：

```
AHTPlayerCharacter = 0x111fa76a8    AHTCharacter       = 0x111f71b50
AHTVehicle010Pawn  = 0x1119c8bc8    AHTChaseCar        = 0x110d25d98
AHTPoliceCar       = 0x110fde110
```

换算：对象 `vptr = _ZTV + 16`（前两槽是 offset-to-top / typeinfo）。

### 5. 内存读写与对象识别：fixture 14 项全过

`apps/macos_probe_selftest` 在堆上构造真实 UE5 布局，验证结果（退出码 0）：

```
Velocity offset=0x40  value=12.5          读属性
write=1 readback=99.5                     写属性（改值）
inherit Speed offset=0x48 value=55.0      父类继承链
RootComponent kind=kObjectPtr ptr=...     对象指针识别
RelativeLocation kind=kVector3 = (100,200,50)   FVector 解码
ReadWorldLocation=1 world=(100,200,50)    Actor→RootComponent→RelativeLocation 链
ReadStructField kind=kVector3 = (111,222,33)   内嵌结构体下钻（相机 POV 形态）
```

**fixture 曾有一个自证陷阱**（已修）：它按 `index*32` 定长摆放条目并用 1/2/3 当
FName id，而生产的 `entry_stride=2`。等于从未验证过真实路径。现已改为真实 UE5 布局：
条目变长紧排、`id = 字节偏移 / 2`（Velocity=1、Health=6、Speed=10、RootComponent=14、
`RelativeLocation=22、CameraCachePrivate=31、Location=41`）。

### 6. ESP 通道：两端协议一致，AuroraDrive 真实读端 6/6 通过

协议常量两端一致：`magic=0x41455350`、`version=1`、`headerSize=4096`、
`maxEntities=256`、`entityStride=64`。

用 AuroraDrive 产品代码（`AURORA_ESP_READ_EXISTING=1` 外部通道只读探针）读生产格式写端：
`R1 已映射` / `R2 20 次读取 0 失败` / `R3 4 条实体` / `R4 坐标全部合理` /
`R5 标签正确` / `R6 可交给浮层绘制`。

**注意**：写端实体的 `category` 在偏移 +20 是 **uint8**，`labelLen` 在 +21，
`label` 在 +24 是 `char[40]`。早期用 uint32 写 category 的测试写端格式是错的。

### 7. 插件链：从「发现」到「真正加载执行」

三个必须同时满足的条件，缺任一都表现为「插件静默不加载」：

1. **包结构**：`plugin.dylib` + `manifest.json` + `locales/` 必须同时就位（宿主按
   `manifest.json` 发现插件）
2. **入口符号未被 name mangling**：`ANOMALY_SDK_EXPORT` 在非 Windows 分支一度被定义
   为空宏，导致入口变成 `__Z20AnomalyPluginEntryV1...`，`dlsym("AnomalyPluginEntryV1")`
   永远失败。现为 `extern "C" __attribute__((visibility("default")))`
3. **包路径可识别**：`GetFinalPathNameByHandleW` 的返回值语义曾是错的（两次调用都返回
   `size`，导致调用方 `written >= required` 恒真 → 路径被判空 → 每个包被判
   `package root identity is unavailable`）。现严格对齐 Windows 语义：
   查询返回 `size+1`，写入返回 `size`

修复后实测：`entry resolved` → `code=0` → `descriptor api_major=1 api_minor=0`。

---

## 四、真机验证现状（2026-11-27 实测）

### 已完成的真机验证（在活的游戏进程内）

游戏进程 `异环` PID 13329（1.5.1 / 0.0.62，引擎库已加载，有 1470×988 窗口）上做的：

**1. 外部读内存的权限边界（这是用户最关心的问题）**
```
task_for_pid 无特权 = 5 (KERN_FAILURE)
sudo task_for_pid   = 0 (OK)
mach_vm_read_overwrite @0x102ce8000 = 0, magic = CF FA ED FE  ✅
```
结论：**普通进程读不到游戏内存，sudo 可以**。这也解释了为什么必须走「注入进游戏进程」
或「提权外挂」两条路，纯普通进程外挂读不了。

**2. 符号锚点在真实游戏进程内唯一命中**
```
锚点命中 @0x103cdceb8
GObjects 解析 = 0x11543db60
GObjects: items=0x776104e1c0 count=12272 numChunks=1  ✅ 结构合理
```
这验证了「锚点扫描 → 地址解析 → 读 GObjects 头部」整条链路在真机上成立。

**3. 对象枚举在真机上跑通**
枚举 12272 个对象，识别出 11 种不同 vtable，分布合理
（最大一类 11833 个 = 引擎基础对象，另有 282 / 140 / 8 / 2 / 1 个等）。

### 未完成的真机验证

**AHT 目标类识别失败——原因是游戏没加载完，不是算法错。**
```
运行 5 分 55 秒，RSS 恒定 261 MB，count 恒定 12272
AHTPlayerCharacter / AHTVehicle010Pawn / AHTCharacter / AHTChaseCar / AHTPoliceCar 均 0 个
```
游戏卡在加载阶段（锁屏下没有桌面渲染上下文，shader 编译走不完），
世界没起来就没有角色/载具对象。**需要游戏真正跑进世界后再验。**

### 阻塞的真实机制（此前说法要更正）

早前把原因归为「屏幕锁着所以没有显示器」，实测日志给出了确切原因：

```
ASP: Sleep interrupted: ref 1946, signal 0x100, pid: 15787
ASP: Security policy would not allow process: 15787, 异环.app/Contents/MacOS/异环
```

是 **AppleSystemPolicy 在锁屏（Sleep interrupted）状态下拒绝启动进程**。三重排除：
- 原版（Apple 正式签名 `Team 65A65VC68A`）同样 `Killed: 9` → 不是签名问题
- 普通命令行程序正常运行 → 不是全局禁止执行
- 副本与备份仅 73 字节差异（签名区）、无 `__RESTRICT`、无 hardened runtime → 二进制没坏

另注：本机 `security find-identity` 返回 **0 个可用签名证书**，只能用 ad-hoc 签名。

### 解锁后要做的三件事（按依赖顺序）

1. **等游戏加载进世界**：确认 GObjects count 明显超过 12272、出现 AHT 类。
2. **真实对象与属性读取**：枚举出 `AHTPlayerCharacter`、读 `Velocity`、验证 km/h 换算。
3. **浮层在游戏画面上出框**：真实 ESP 数据驱动 AuroraDrive 浮层，截图确认。

---


## 四之二、真机内存探测：已完全打通（2026-11-27 晚，用户解锁后实测）

### 修正的 6 个 profile 偏移（每个都在真机上验证过）

| 键 | 原值 | 正确值 | 验证方式 |
| --- | --- | --- | --- |
| `names.blocksOffset` | 16 | **208 (0xd0)** | dump FNamePool 头部：+0x0 是 ASCII "KWLW"、+0x10 不是指针，直到 +0xd0 才是连续堆指针 |
| `ustruct.propertyLink` | 112 | **112 (0x70)** | 穷举验证：head=+0x70 next=+0x18 能连续走出 80 个合法属性名 |
| `ffield.next` | 24 | 24 (+0x18) | 同上 |
| `ffield.name` | 32 | 32 (+0x20) | 同上 |
| `fproperty.offsetInternal` | 68 | 68 (+0x44) | 与已知属性 offset 比对一致 |
| `fproperty.elementSize` | 52 | **48 (+0x30)** | bool 属性读到 1、float 属性读到 4，完全吻合 |

### 最关键的坑：UE5 LWC（Large World Coordinates）

`FVector` 与 `FRotator` 都是 **3×double（24 字节）**，不是 3×float（12 字节）。
同一个组件同一偏移，两种读法：

```
double(24B): (-481.451, -56.756, 151.497)   ← 正确
float(12B):  (-3.07e21, -3.970, 1.13e8)     ← 一直读到的垃圾值
```

这是坐标长期读成 NaN / 10^21 量级的**唯一根因**。
代码已在 `ReadProperty` 增加 `element_size == 24` 走 double 的分支，
并固化为 selftest 验收 19（`lwc_double=1 float_breaks=1`）。

### 真机验证通过的完整链路

```
符号锚点 → GObjects(0x112835b60) → GWorld(0x11287a8b0)
  → ULevel::Actors (57 个) → 类名全部正确识别
  → 属性链(+0x70/+0x18/+0x20) → RootComponent(+0x1c8)
  → RelativeLocation(24B double) → 真实世界坐标
```

真实 Actor 坐标实测（每个都不同，分布合理）：
```
CineCameraActor          (-481.5,  -56.8,  151.5)
BP_CreatePlayer_Female_C (   0.0,  -82.8,   76.0)
BP_CreatePlayer_Male_C   (  -8.0,  -13.0,   79.4)
SpotLight                ( -28.0, -162.2,   93.1)
PointLight               (   7.9,  -50.0,   46.0)
```

### 相机链（也通了）

```
UWorld → OwningGameInstance(off 752) → LocalPlayers(off 56)
  → LocalPlayer[0] → PlayerController(off 48) → PlayerCameraManager(off 896)
CineCameraActor 位姿：位置(-481.45,-56.76,151.50) 旋转(17.43,172.41,-4.51) FOV=40.73
```

### 仍未完成：登录进世界

游戏停在「进入游戏」按钮界面。已确认的事实：
- 背景画面是**视频**（79 个 Video 实例 / 38 个 MediaPlayer / 55 个 LevelSequence），
  不是实时 3D 渲染 —— 所以场景 Actor 坐标与屏幕像素没有几何对应关系
- `PlayerController` 存在但**没有 Pawn**（未 possess）
- `BP_CreatePlayer_Female_C` (RoleSex=0) / `BP_CreatePlayer_Male_C` (RoleSex=1) 的
  组件指针均有效，说明已到角色创建阶段
- 用户明确要求**只允许用内存**，禁止模拟点击/输入自动化

**因此：投影与浮层出框无法在登录界面上验证，必须先解决内存层面的「进入游戏」。**
这是当前唯一阻塞项。

---

## 五、关键架构约束（决定方案方向）

### macOS 上 inline hook 游戏代码不可行

游戏主映像 `__TEXT` 段 `maxprot=0x5`（只读+执行），内核**不允许**抬到可写。
实测三种方法全部 `KERN_PROTECTION_FAILURE(2)`：

```
方法A mach_vm_protect(RWX)       → kr=2
方法B mach_vm_remap 私有别名     → remap 成功但别名 max=5，再 protect kr=2
方法C VM_PROT_COPY              → kr=2
```

强行加写权限不会返回错误码，而是让**调用线程当场 Bus error**。因此
`arm64_backend.cpp` 的 `IsPatchable()` 用 `maxprot & VM_PROT_WRITE` 做前置判断，
宁可 `Create` 返回 false 也不把游戏弄崩 —— 这是**正确设计，不是 bug**。

### 因此 22 个服务里有 20 个在 macOS 上永远不会发布

`ServiceAvailableForPublication` 的分支统计：20/22 要求 `framework_hook_ready`，
而它唯一来源是 `GameTickHook` 成功（inline hook `ue5.GameTick`，即在 `__TEXT` 里）。

**只有 `anomaly.ue5.names`（纯读服务，FName 索引→字符串）能正常发布。**

### 可行的替代路径：独立采集，不碰游戏代码

`src/game/ue5/macos_memory_probe.cpp`（930 行）完全不含 hook：hook 符号 0、
`framework_hook_ready` 引用 0、`dlopen`/`dlsym` 0。只用
`mach_vm_read_overwrite` / `mach_vm_region` / `mach_vm_protect` 读内存。

这条路不修改游戏任何代码，因此不受上述内核限制。**这是 macOS 上唯一可行的方向。**

### 世界坐标 → 屏幕投影

不硬编码结构体偏移，走 UE 反射下钻（`fstructProperty.struct=112` 已在 profile 里）：

```
对象 → "CameraCachePrivate" → FStructProperty::Struct → UScriptStruct
    → propertyLink → "Location" 字段 → FVector
```

`ReadStructField` 已实现并验证。相机 POV 的具体字段名需真机 `EnumerateProperties`
观察确认，不能凭空断定。

---

## 六、踩过的坑（避免重复）

| 坑 | 症状 | 正确做法 |
| --- | --- | --- |
| 用错参照值 | 解析明明正确却对不上 | 所有地址以 `nm` 实测为准，不用早期笔记 |
| fixture 用简化布局 | 测试全绿但真机全崩 | fixture 必须复刻真实布局（含变长紧排/stride 语义） |
| 验证工具选错 | `otool -l` 输出被 section 干扰，算出 10GB fileoff | 用 `nm` 这种权威源交叉验证 |
| 只验证 dlopen | 插件「能加载」但入口永远找不到 | 必须 `dlsym` 入口名并调用它 |
| devectorization | vtable hook 测试失败，误以为实现坏了 | 测试目标必须是真多态调用（`noinline` + 不透明指针） |
| 自己写加速器 | 硬编码 `world=0`，函数永远返回 false | 不能工作的代码必须删掉，不留死代码 |
| **配置字段从未赋值** | `fname_pool_address`=0 导致按名访问全部静默失效（能枚举对象但读不到任何属性）| 新增能力后必须追一遍「谁给它赋值」，配了却没接线 = 静默失效 |
| **数字进制误读** | vtable 清单是十进制，代码用 `%llx` 按十六进制读，4998 条地址全错 65 倍 | 解析外部数据前先看真实样本的写法；`0x` 前缀决定进制 |
| **seqlock 双向 seq** | 写端只 `++seq` 一次 → 读端一半采样判「正在写」→ 浮层每两帧闪一下 | 写前变奇、写后变偶；严格对齐项目里已验证的实现 |
| **写端不创建 shm** | 通道不存在时永远打不开，浮层永远收不到数据且静默 | 读端只 `O_RDONLY` + 校验 magic，写端必须是唯一创建者 |
| **静态析构顺序** | 进程退出时后台线程访问已析构的 `unordered_map` → SIGSEGV（复现约 1/4）| 进程级登记表用不销毁的堆对象 |
| **注入后没人调入口** | dylib 被加载但无 DllMain → Core 加载成功却完全不工作 | macOS 用 `__attribute__((constructor))`，且要 opt-in 以免撞启动器契约 |
| **测试程序不 stop 就退出** | 后台线程访问已析构对象 → `std::terminate`，8/8 稳定复现 | 先做「已知正常的对照」再钻崩溃栈；正确关闭是 start→stop→wait |
| **样本量不足漏掉间歇崩溃** | 跑 6 次全过，加到 12 次才暴露 3/12 | 间歇性问题至少跑 20 次以上再下结论 |
| **RSS 增长 ≠ 内存泄漏** | 60 轮 start/stop 后 RSS +21.6MB，形似泄漏 | `leaks` 报 0、`vmmap` written 仅 5% → 是 malloc 保留空闲页，不要乱改 |

---

## 七、仓库状态提示

`git status` 显示 29 项未跟踪文件，其中包含本次移植的**全部核心实现**：

```
src/game/ue5/macos_memory_probe.cpp        930 行
include/anomaly/macos_memory_probe.hpp     223 行
apps/macos_probe_selftest/main.cpp         450 行
src/platform/macos/                        目录
src/hook/macos/、plugins/EspWriter/、profiles/nte/*.json
cmake/anomaly_macos.cmake、third_party/ 三个依赖库
```

它们存在于磁盘但**未纳入版本控制**，干净 checkout 会全部丢失。
是否提交需项目负责人决定（项目规范要求不擅自 commit）。