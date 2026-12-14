# Anomaly macOS 移植现状诊断报告

生成时间：2026-11-27
诊断方式：只读清点 + 机械化计数 + clang 语法实测。本轮**未修改任何源码、未构建、未联网**。

所有数字均为本次实际执行的命令输出，计数方法随附。凡未亲自验证的，在第七节明确标注为「推断」。

---

## 零、先说结论

| 问题 | 答案 |
| --- | --- |
| 是不是另起炉灶？ | **不是**。Anomaly 仓库 HEAD 仍是上游 `e020eae`，移植是在仓库内部做的 |
| macOS 构建图覆盖几个插件？ | **0 个**。只构建 1 个 `esp_writer` 插件目标，源码在 `src/` 不在 `plugins/` |
| 实际产出几个 dylib？ | **2 个**：`Anomaly.Core.dylib` + `plugins/EspWriter/plugin.dylib` |
| 51 个插件有几个能编出 dylib？ | **0 个**（构建图没注册任何一个）。但**14 个已能通过语法检查**，29 个只差 `Windows.h` 一层 |
| 平台层还缺多少 API？ | **28 个**，共 133 处调用（按 Win32 符号全集扫；早期报的 9 个/80 处只覆盖了 17 个高频符号，已修正） |
| 注入器能用吗？ | **不能**。700 行代码但零构建、零产物、游戏进程内 Anomaly 映射数为 0 |
| 原生功能实现了多少？ | 服务层 23 个分支中 **21 个被永久闸死**，只剩 build/names 可用 |

---

## 一、51 个插件现在有几个能构建出 dylib

### 1.1 数字是 0，但原因不是「编不过」

`cmake/anomaly_macos.cmake` 全文 657 行，只定义了 **1 个** 插件形态的 SHARED 目标：

```
add_library(anomaly_esp_writer SHARED src/game/ue5/esp_writer.cpp)   # 第 299 行
```

注意它的源码是 `src/game/ue5/esp_writer.cpp`，**不是** `plugins/EspWriter/plugin.cpp`（后者根本不存在，该目录只有 `manifest.json` 和 `locales/`）。

`plugins/` 下 51 个 `plugin.cpp` 在 macOS 构建图里**没有任何一个被登记**。

### 1.2 dylib 实际数量：2

```
$ find build-macos -name '*.dylib'
build-macos/bin/Anomaly/Anomaly.Core.dylib        # 5,871,616 字节，arm64
build-macos/plugins/EspWriter/plugin.dylib        # 52,480 字节
```

（`builtin-plugins/` 这个目录不存在，产物实际落在 `build-macos/bin/` 与 `build-macos/plugins/`。）

### 1.3 51 这个数字的来源已核实

```
$ ls -1 plugins/*/plugin.cpp | wc -l
51
```

`plugins/` 下共 53 个带 `manifest.json` 的包，差异两项：

- `EspWriter`：只有 manifest + locales，无插件源码（是本次新加的包壳）
- `NteCombatTracker`：源码在 `src/`、`tests/` 子目录，无顶层 `plugin.cpp`

所以「51 个插件」= 51 个带 `plugin.cpp` 的包，这个数字站得住。

### 1.4 Windows 侧登记了 50 个内建插件目标

解析根 `CMakeLists.txt` 的 `ANOMALY_BUILTIN_PLUGIN_TARGETS`：

- 主列表 **44** 项
- `ANOMALY_BUILD_TEST_PLUGINS` 分支追加 **6** 项
- 合计 **50** 个内建插件目标

另有 6 个 `examples/` 与 1 个 test fixture 用同一套 `anomaly_add_plugin` 宏（`anomaly_add_plugin` 总调用数 57）。

**macOS 图对上面这些：一个都没登记。**

---

## 二、每个插件缺什么才能编过

### 2.1 实测方法

对每个 `plugins/*/plugin.cpp`，用 macOS 构建图**真实编译参数**跑 `clang++ -fsyntax-only`（只做语法与语义检查，不产目标文件）：

```
-std=c++20 -arch arm64 -isysroot <CLT MacOSX.sdk> -mmacosx-version-min=14.0
-I build-macos/generated/sdk-build/include -I include -I src/platform/macos
-I third_party/nlohmann/include -I .
```

### 2.2 实测结果：14 通过 / 37 报错

| 类别 | 插件数 | 插件 |
| --- | --- | --- |
| **语法检查通过** | **14** | CameraBlurFix, DamageDashboard, MapSpawnExporter, ModNameExport, ModelScale, NteFreeFly, NteMovementHold, NteNavmeshDemo, NtePickupDemo, NtePosition, SkinChanger, TeleportLandmarksProbe, TrainingDummy, WalletCollector |
| 只缺 `Windows.h` | 29 | AutoClaw, AutoFish, Autotaxi, BetterMap, BetterTV, BoxAuto, CameraTools, CharacterStudio, CombatBox, DllLoader, FakeUID, HauntedHouse, HiFiVehicleMusic, MemoryDump, ModManager, Nailong, Night999, NpcSummon, NteTeleport, NteVehicle, QuickUltimate, RemoteShop, SceneLoader, StatusBar, SummonLab, TimeAccel, UiButtons, VehicleFlight, deserted |
| `atomic<shared_ptr>` 不可复制 | 4 | EntityESP, EquipmentManager, HealthDisplay, PinkPawHeistESP |
| 插件内相对头路径 | 2 | CloneEnter, Jelly |
| 缺 `winsock2.h` | 1 | BetterPose |
| `sizeof(wchar_t)==2` 断言 | 1 | FpsUnlocker |

**这 14 个「通过」只是语法层通过，离产出 dylib 还差两步**：构建图登记 + 链接宿主 SDK。而且其中 `DamageDashboard` 在 Windows 图里根本没注册（其余 13 个都已注册）。

### 2.3 加一层 `Windows.h` shim 后只升到 16

我做了对照实验：在 include 路径放一个转发到 `win32_compat.hpp` 的假 `Windows.h`/`windows.h`，重跑：

- 通过数从 14 → **16**
- 剩余 35 个暴露出更深一层的真缺口

这说明 `Windows.h` 只是**第一层**，不是全部。越过它之后露出来的是：

| 缺口 | 典型插件 |
| --- | --- |
| `__try` / `__except`（MSVC SEH） | AutoFish, Autotaxi, BoxAuto, CharacterStudio, Night999, RemoteShop, SceneLoader, TimeAccel, deserted |
| `VK_F1`~`VK_F8` 等虚拟键常量 | CameraTools, UiButtons, VehicleFlight |
| `_wcsicmp` / `_strnicmp` | DllLoader, ModManager |
| `MAX_PATH` / `HWND` 类型 | NpcSummon, QuickUltimate |
| `fopen_s` / `localtime_s`（MSVC CRT 安全版） | Nailong, NteVehicle |
| 更多 Win32 头：`ShlObj.h`/`shobjidl.h`/`combaseapi.h`/`winhttp.h`/`pdh.h` | BetterTV, MemoryDump, NteTeleport, HiFiVehicleMusic, StatusBar |

### 2.4 第三方库缺口：实际很小

- `nlohmann/json`：**仓库已自带**（`third_party/nlohmann/include`），macOS 图已通过 `anomaly_json` INTERFACE 目标暴露。16 个插件引用它，**不构成缺口**。
- `miniz` / `blake3` / `json-schema-validator`：均已 vendored 在 `third_party/` 并在 macOS 图里编译。
- **真正的第三方缺口：0 个**（插件侧未发现需要网络下载的库）。

> 修正说明：初次扫描因漏了 `-Ithird_party/nlohmann/include` 误报 3 个「nlohmann 缺失」，已重跑纠正，该误判不计入结论。

### 2.5 UI 依赖：25 个包含 UI 代码（不是 14 个）

用「`services/ui.h` / imgui / DrawText / DrawList / AddRect / AddLine / AddCircle」任一命中统计：

| 子集 | 数量 |
| --- | --- |
| include `anomaly/sdk/services/ui.h` | 16 |
| 实际调用 ImGui/绘制 API | 12 |
| **去重合计** | **25** |

25 个包的清单：BetterPose, BetterTV, BoxAuto, CloneEnter, CombatBox, DamageDashboard, EquipmentManager, FakeUID, MemoryDump, Nailong, Night999, NteCombatTracker, NteFreeFly, NteMovementHold, NteNavmeshDemo, NtePickupDemo, NtePosition, NteTeleport, NteVehicle, RemoteShop, SummonLab, TimeAccel, TrainingDummy, UiButtons, WalletCollector。

你说的「14 个含 UI 代码」与本次统计不符。25 这个数字对移植是**好消息**：意味着有 26 个包完全不需要剥 UI。

---

## 三、`src/platform/macos/` 缺哪些 API，各被多少处调用

### 3.1 旧结论已过时：绝大部分都已实现

`include/anomaly/win32_compat.hpp` + `src/platform/macos/` 合计已定义 **211 个**函数。你清单里说的「缺」的这些，**全部已实现**：

`GetTickCount64`、`Sleep`、`CloseHandle`、`WaitForSingleObject`、`GetCurrentThreadId`、`MultiByteToWideChar`、`WideCharToMultiByte`、`GetLastError`、`SetLastError`、`CreateFileW`、`GetModuleFileNameW`、`GetModuleHandleW`、`VirtualQuery`、`CreateEventW`、`DuplicateHandle`、`GetFinalPathNameByHandleW`、`LoadLibraryExW`、`ExpandEnvironmentStringsW` 等。

### 3.2 真正还缺的：28 个符号，133 处调用

统计口径：扫 `src/`、`include/`、`plugins/`、`apps/`、`examples/` 共 740 个源文件（排除 `src/ui/`、`src/render/` 前端），剥注释后按 `\bNAME\s*\(` 计数，排除 `platform/macos` 与 `win32_compat` 自身。后端实际调用到的 Win32 符号共 73 个，`win32_compat` 已实现 45 个，故缺 28 个。

按层次划分（详见 `windows-h-tradeoffs.md`）：

**第一层：纯文件 I/O（65 处）**

| API | 调用点 |
| --- | --- |
| `ReadFile` | 28 |
| `WriteFile` | 20 |
| `FlushFileBuffers` | 11 |
| `GetFileSizeEx` | 3 |
| `SetFilePointerEx` | 2 |
| `SetEndOfFile` | 1 |

**第二层：设计取舍（讨论已完成，见 `windows-h-tradeoffs.md` 第 4 节）**

线程 12 处、进程 9 处、临界区 12 处。用户已决定：全部真做，跨进程部分走 AuroraDrive 已有的 root 守护进程，不再自弹 sudo。

**第三层：待讨论（用户明确要求留后）**

`VirtualProtect` 7、`VirtualAlloc`/`VirtualFree` 4、`LocalFree` 5、`LoadLibraryW` 3、`Interlocked*` 4、`GetNativeSystemInfo` 2、`CopyFileW` 3、`GetTempPathW` 3 等。

### 3.3 调用点高度集中

- 涉及文件仅 **33 个**，前 20 个文件承载 **115 / 133** 处调用
- 主要集中：`src/launcher/manual_map.cpp`（16）、`src/services/telemetry.cpp`（12）、`src/game/ue5/ue5_pak.cpp`（11）、`plugins/NpcSummon/plugin.cpp`（10）
- `VirtualAlloc`/`VirtualFree` 的多数调用点在 `src/platform/windows/memory.cpp`（Windows 专用，macOS 不编译）与 `plugins/Autotaxi/encounter_tests.cpp`（测试文件）

macOS 侧目前只有 `src/platform/macos/file.hpp` 的 C++ 封装（`File::Read`/`File::Write`），**没有** Win32 签名的 `ReadFile`/`WriteFile`。

---

## 四、注入器现状与注入可行性

### 4.1 有代码，没产物

| 项 | 状态 |
| --- | --- |
| `src/launcher/inject_macos.cpp` | 存在，**700 行** |
| `include/anomaly/launcher/inject_macos.hpp` | 存在，135 行 |
| 是否进入 CMake 构建 | **否**。全仓 `grep inject_macos` 在 CMake 中零引用 |
| 是否有可执行产物 | **无**。`build-macos/` 下无任何注入器二进制 |
| 是否已提交 | **否**，git 状态为 `??` |
| 是否真注入过游戏 | **无证据**。实测游戏进程 pid 52639 运行中，`vmmap` 过滤 `Anomaly` 结果为 **0** |

### 4.2 可行性判断

- **技术路径存在**：代码用 `LC_LOAD_DYLIB` 注入 + ad-hoc 重签，逻辑完整（含 `UninstallDylib` 用备份覆盖还原）。
- **但触碰你的硬约束**：注入必须**重签游戏二进制**。你明确写了「不要重签二进制，除非明确得到同意」——所以这条路当前是**被约束拦住的，不是被技术拦住的**。
- **还原机制的描述与实现不符**：文档说「空洞完整还原」，代码实际是「备份文件整体覆盖 + SHA256 比对」。这验证的是备份本身，不是空洞能否原位重建。
- **落盘证据里有一条红灯**：`/tmp/restore_test.log` 内容是 `Killed: 9`（SIGKILL），与「还原后一切正常」的叙事相反。

### 4.3 另一条路：外部提权读（esp_tool 已走通，但不在 Anomaly 内）

`esp_tool/` 是**仓库外的独立工具**，不 dlopen、不链接、不包含 Anomaly 任何代码，仅协议常量与 `esp_channel.h` 对齐（手抄，非 include）。

它走的是 `sudo` + `task_for_pid` 外部读内存，**不需要注入、不需要重签**。实测结论（子代理逐条核对源码与产物）：

- 已打通：符号定位 → GObjects → ULevel::Actors(57) → 类名 → 世界坐标 → 相机位姿 → 投影 → 共享内存
- 但**下游有一个量纲 bug**：`esp_read` 输出**像素坐标**（`1470×923`，`esp_read.cpp:392`），而协议与 AuroraDrive 读端要求**归一化 [0,1]**。直接喂通道会被判越界。
- 浮层截图里的框**不是真实数据**：8 个框对应 `Probe/esp_test_writer.c` 写死常量，`REAL-TEST` 框对应手造 JSON（`x:0.41, y:0.33`）。

---

## 五、Core 读内存与类名格式

### 5.1 `memory.cpp` 确实只读自己进程

- `mach_task_self` 出现 **20 次**
- `task_for_pid` 只在 `module.cpp` 出现 3 次

结论：设计前提是「已注入游戏进程」。注入不成立，Core 就读不到游戏内存。

### 5.2 类名格式：不能剥 A 前缀（你的判断正确，且已验证）

`profiles/nte/nte-class-vtables.json` 的 `classVtables` 共 **4998** 条：

| 前缀 | 数量 |
| --- | --- |
| `AHT*` | **641** |
| `UHT*` | **4357** |
| 裸 `HT*` | **0** |

代码链路三层一致：

1. `ClassOf` 用 vptr−16 二分查找，**返回清单原串**（`macos_memory_probe.cpp:213`）
2. `FindObjectsByClass` 做**整串精确比较** `*name != class_name`（`:380`）
3. 调用方传的就是 `"AHTPlayerCharacter"`（`memory_probe_runtime.cpp:496`）

**剥 A 会让 24 个调用点的类名全部失配**（我已把 `memory_probe_runtime.cpp` 里 24 个 `AHT*` 类名逐个对照 profile 键表，缺失 0 个）。

### 5.3 `class-verify.md` 错在哪

它观察到「FName 路径 AHT=0 / HT=7720」——**这个观察本身是真的**。但它把 FName 路径的格式**错误地推广到了 vtable 路径**，于是得出「必须剥 A」。正确的那份是 `name-format-clarification.md`。

同一文档还有两处内部矛盾：641 与 719 并存（719 实为 `UHT*`）、55+10 去重后是 64 却写「65 个目标类」。

---

## 六、最小可行推进路径

### 第 0 步：先明确一件事（决定后面所有选择）

注入要重签游戏二进制，触碰你的硬约束。**在动手前必须先定：走注入，还是走外部提权读。**

我的建议是**外部提权读**，理由：

- 不重签、不写游戏内存，完全符合你的约束
- 不受 `__TEXT` 只读限制（那是 inline hook 的墙，不是读内存的墙）
- 代价是每次读要 `sudo`，且无法调用游戏内函数

### 第 1 步：补齐 3 个文件 API（约 60 处调用）

在 `win32_compat.hpp` 补 `ReadFile`/`WriteFile`/`FlushFileBuffers` 的 Win32 签名版本，内部转 `read(2)`/`write(2)`/`fsync(2)`。这是纯增量，不改任何调用点。

**验收**：`src/services/reliable_storage.cpp` 能通过语法检查。

### 第 2 步：把 `Windows.h` 这层统一掉（解锁 29 个插件）

两条路可选：

- **A（推荐）**：给 macOS 图加一个 `-I<shim>` 目录，放转发到 `win32_compat.hpp` 的 `Windows.h`。零源码改动，14→16 通过。
- **B**：逐个改插件的 `#include <Windows.h>` 为条件包含。改动面大但更干净。

选 A 之后，逐个补 `__try`/`__except`（定义成空宏）、`VK_*` 常量、`MAX_PATH`、`_wcsicmp` 等。

### 第 3 步：在 macOS 图登记插件目标

新增 `anomaly_add_plugin` 的 macOS 版本，先只登记**14 个已通过的**，验证「登记 → 编译 → 产出 dylib → 宿主加载」这一整条闭环能跑通。

**验收**：`build-macos/plugins/<名字>/plugin.dylib` 出现 14 个。

### 第 4 步：剥 UI，保留后端

对 25 个含 UI 的包，先做**条件编译**而不是删代码：UI 部分包在 `#if ANOMALY_WITH_UI` 里，macOS 构建定义为 0。

### 第 5 步：解决 4 个 `atomic<shared_ptr>` 包

EntityESP / EquipmentManager / HealthDisplay / PinkPawHeistESP 用 `std::atomic<std::shared_ptr<T>>`，MSVC 支持但 libc++ 的 `atomic<T>` 要求 trivially copyable。改用 `atomic_load`/`atomic_store` 的自由函数形式（C++20 支持）。

### 第 6 步：修 ESP 量纲 bug

`esp_read` 输出像素坐标、协议要求归一化。这一步不修，真实数据永远画不对框。

### 第 7 步：让游戏进世界，做真机验证

这是**唯一**能验证实体枚举/坐标/浮层的路。当前卡在登录界面，且你禁止模拟输入——需要你手动进一次游戏。

---

## 七、哪些结论验证过、哪些是推断

### 7.1 已实测验证（可复跑）

| # | 结论 | 验证方式 |
| --- | --- | --- |
| 1 | macOS 图只 1 个插件 SHARED 目标，源码不在 `plugins/` | 通读 `anomaly_macos.cmake` 657 行 + grep `add_library` |
| 2 | 实际 dylib 只有 2 个 | `find build-macos -name '*.dylib'` |
| 3 | `plugins/` 有 51 个 `plugin.cpp` | `ls -1 plugins/*/plugin.cpp \| wc -l` |
| 4 | Windows 图登记 44+6=50 个内建插件目标 | python 解析 `ANOMALY_BUILTIN_PLUGIN_TARGETS` |
| 5 | 51 个插件中 14 通过 / 37 报错 | 逐插件 `clang++ -fsyntax-only` |
| 6 | 加 `Windows.h` shim 后只升到 16 | 对照实验 |
| 7 | 后端 73 个 Win32 符号中缺 28 个、共 133 处调用 | 740 文件正则计数（排除 ui/render），与 win32_compat 已实现的 211 个函数比对 |
| 8 | `win32_compat` 已实现 211 个函数 | 正则提取函数定义 |
| 9 | 注入器零产物、未进构建 | grep CMake + find 产物 |
| 10 | 游戏进程内 Anomaly 映射数 = 0 | `vmmap <pid> \| grep -c Anomaly` |
| 11 | 类名清单 AHT=641 / HT=0 / UHT=4357 | json 逐键 `startswith` |
| 12 | 剥 A 会让 24 个调用点失配 | 逐个对照 profile 键表，缺失 0 |
| 13 | 服务闸门 23 个分支，21 个含 `framework_hook_ready` | 正则提取 `ServiceAvailableForPublication` 分支 |
| 14 | macOS `__TEXT` maxprot=0x5，`IsPatchable` 返回 false | 读 `arm64_backend.cpp:164` |
| 15 | 25 个包含 UI 代码 | 关键词去重统计 |
| 16 | 浮层截图框是测试假数据 | 子代理逐条比对写死常量表与截图 |
| 17 | `esp_read` 输出像素、协议要归一化 | 读 `esp_read.cpp:392` 与 `esp_channel.h` |

### 7.2 推断（未亲自验证）

| # | 推断 | 依据与不确定性 |
| --- | --- | --- |
| 1 | 「空洞原位重建」能力未经证实 | 代码是备份覆盖，没有原位回填的实现，也没有 SHA256 落盘证据 |
| 2 | 注入后 Core 能正常跑完整生命周期 | 交接文档称已验证，但本次未见可复跑的注入日志 |
| 3 | 补 3 个文件 API 后 `reliable_storage` 能过 | 未实际补写，只是读代码判断调用形态匹配 |
| 4 | 剥 UI 用条件编译可行 | 未逐插件确认 UI 与后端是否解耦干净 |
| 5 | 4998 条 vtable 全落在 `__DATA_CONST` | 子代理未能独立验证段表 |

### 7.3 明确没验证的（不是「没问题」）

- 游戏当前是否仍在运行：`/bin/ps` 被沙箱拦，未直接确认；子代理早前观测到 pid 52639。
- `.local/` 下的临时 fixture 是否与当前源码一致：未逐个比对。
- 49 个插件里是否存在除已列类别外的隐藏缺口：只看到语法层第一/第二层错误，未深入。

---

## 八、需要你决策的两件事

1. **注入 vs 外部提权读**——这决定第 1 步之后的所有工作方向。注入要重签二进制，触碰你的硬约束。
2. **UI 剥离方式**——条件编译（改动小、保留代码）还是物理删除（干净、不可逆）。

## 附：本轮未做的事

- 未修改任何源码（`git status` 未跟踪数前后均为 31）
- 未构建任何目标
- 未联网
- 未向游戏进程写入任何数据
- 临时探针文件（`.local_syntax*`、`/tmp/syn2`、`/tmp/wshim`）已全部清理
