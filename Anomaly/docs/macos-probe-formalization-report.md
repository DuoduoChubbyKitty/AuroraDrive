# macOS 内存探测模块正式化 —— 交付报告

日期：2026-11-27
范围：废弃一次性 probe，把内存读写模块并入正式构建；统一 CLT 工具链；登记 ESP 写端

---

## 一、结论

| 项目 | 结果 |
| --- | --- |
| selftest 正式 target | 已产出 `build-macos/anomaly_probe_selftest`（149KB） |
| 9/9 PASS | **真实跑通**，输出见下方 |
| ABI 统一 | 全部目标文件与可执行文件均为 `B9nqe220106` |
| ESP 写端登记 | 已产出 `build-macos/plugins/EspWriter/plugin.dylib`（52KB） |
| 工具链根因 | 已定位并修复（见第二节） |

---

## 二、ABI 崩溃根因与修复

### 2.1 实测确认的差异

同一个源文件，两个编译器产出的 ABI 标记不同：

| 编译器 | 命令 | ABI 标记 |
| --- | --- | --- |
| Xcode clang | `/usr/bin/clang++` | `B9nqe210106` |
| CLT clang + CLT SDK | `CommandLineTools/usr/bin/clang++ -isysroot .../MacOSX.sdk` | `B9nqe220106` |

`B9nqe` 后面这串是 `std::string` 的 ABI 标签，两者不兼容。静态库用 `220106` 编译、调用方用 `210106` 编译时，`std::string` 布局不一致，实测在 `std::sort` 阶段 SIGBUS —— 与 lead 的判断一致。

### 2.2 为什么之前会自动混用

本机 `xcode-select` 曾指向一个位于外部卷的 `Xcode.app`（路径含中文，CMake 写配置时会因非 ASCII 转义失败，这是 preset 注释里已记录的问题）。

`/usr/bin/c++` 是个 **wrapper**，随 `DEVELOPER_DIR` 变化：

```
$ /usr/bin/c++ --version                        → clang 21.0.0 (2100.1.1.101)  → ABI 210106
$ DEVELOPER_DIR=...CommandLineTools /usr/bin/c++ --version → clang 21.0.0 (2100.4.1.1) → ABI 220106
```

我第一次 configure 时 CMake 缓存里记录的是 `CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/c++` —— 这只是 wrapper 路径。**下一次构建若环境变量丢失，就会静默换回 Xcode clang**，故障与构建时机相关、极难排查。

### 2.3 修复方式

在 `CMakePresets.json` 的 `macos-arm64` preset 里显式钉死绝对路径：

```json
"CMAKE_C_COMPILER": "/Library/Developer/CommandLineTools/usr/bin/clang",
"CMAKE_CXX_COMPILER": "/Library/Developer/CommandLineTools/usr/bin/clang++",
"CMAKE_OSX_SYSROOT": "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
```

并在 `cmake/anomaly_macos.cmake` 开头加了工具链存在性检查（FATAL_ERROR 明确报出缺失路径）+ 可覆盖变量 `ANOMALY_MACOS_TOOLCHAIN_DIR`，把「环境决定」变成「配置决定」。

验证：configure 后缓存里是

```
CMAKE_CXX_COMPILER:STRING=/Library/Developer/CommandLineTools/usr/bin/clang++
CMAKE_OSX_SYSROOT:PATH=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk
```

不再是 wrapper 路径。

---

## 三、selftest 正式化

### 3.1 文件位置

从 `.local/probe_selftest.cpp`（不提交）移到 **`apps/macos_probe_selftest/main.cpp`**（正式目录，随仓库提交）。

`apps/` 下已有 `cli`、`test_host`、`launcher`、`injector` 等子项目，新目录遵循同样约定。

### 3.2 CMake target

```cmake
add_executable(anomaly_probe_selftest apps/macos_probe_selftest/main.cpp)
target_include_directories(anomaly_probe_selftest PRIVATE
    include "${CMAKE_CURRENT_SOURCE_DIR}/src/platform/macos")
target_compile_options(anomaly_probe_selftest PRIVATE -Wall -Wextra -Werror)
set_target_properties(anomaly_probe_selftest PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
target_link_libraries(anomaly_probe_selftest PRIVATE
    anomaly_macos_memory_probe ue5mem_memory)
target_link_options(anomaly_probe_selftest PRIVATE
    "-isysroot${ANOMALY_MACOS_SYSROOT}")
```

顺带修了一个链接错误：原先 `anomaly_macos_memory_probe` 链了 `rt`，macOS 没有独立 `librt`（`shm_open`/`mmap` 在 libSystem 里），会报 `library 'rt' not found`。已移除。

### 3.3 真实构建与运行输出

```
$ DEVELOPER_DIR=/Library/Developer/CommandLineTools cmake --build build-macos --target anomaly_probe_selftest
[1/11] Building CXX object CMakeFiles/anomaly_probe_selftest.dir/apps/macos_probe_selftest/main.cpp.o
...
[11/11] Linking CXX executable anomaly_probe_selftest

$ ./build-macos/anomaly_probe_selftest
1 initialize=1 (expect 1)
2 object_count=2 (expect 2)
3 AHTPlayerCharacter found=1 addr=0x77bb400b20 (expect 1, 0x77bb400b20)
4 AHTVehicle010Pawn found=1 (expect 1)
5 Velocity offset=0x40 (expect 0x40)
6 Velocity=12.500000 (expect 12.5)
7 write=1 readback=99.500000 (expect 1, 99.5)
8 vehicle Velocity=-3.250000 (expect -3.25)
9 inherit Speed offset=0x48 (expect 0x48)
9 inherit Speed value=55.000000 (expect 55.0)
9 tally=2 classes
   AHTPlayerCharacter x1
   AHTVehicle010Pawn x1

SELFTEST PASS
[exit=0]
```

9 项全部符合预期，退出码 0。

### 3.4 ABI 一致性验证

```
anomaly_probe_selftest（main.cpp.o）    B9nqe220106
ue5mem_memory（memory.cpp.o）           B9nqe220106
ue5mem_memory（pattern.cpp.o）          B9nqe220106
anomaly_ue5_rtti                        B9nqe220106
anomaly_macos_memory_probe              B9nqe220106
anomaly_probe_selftest（可执行文件）      B9nqe220106
```

**没有一个 `210106` 混入**，SIGBUS 根因已消除。

---

## 四、Anomaly 本体怎么调用内存读写模块

### 4.1 链接

Core（`anomaly_core`）或未来的注入 dylib 链接：

```cmake
target_link_libraries(<目标> PRIVATE anomaly_macos_memory_probe)
```

会自动带上传递依赖 `ue5mem_memory`、`anomaly_ue5_rtti`。

### 4.2 使用步骤

模块是两段式：**先初始化（需要 Profile + 符号定位），再查询**。

```cpp
#include "anomaly/macos_memory_probe.hpp"

// ① 从 Profile 读布局。不要硬编码偏移（AGENTS.md 要求）。
auto loaded = anomaly::LoadBuildProfile("profiles/nte/nte-mac-arm64.json");
if (!loaded.profile.has_value()) {
    // 记录诊断并停用功能
    return;
}
const auto& profile = *loaded.profile;

anomaly::macos::ProbeConfig config;
config.image_slide = _dyld_get_image_vmaddr_slide(0);

// ② 符号定位：用 ue5.GObjects 的 pattern + addend 在 __text 里扫描
//    （参考 apps/macos_probe_selftest/main.cpp 的 LocateMainText + ScanPattern）
config.gobjects_address = <扫描命中的地址 + resolve.addend>;

// ③ 布局：从 profile 的 layout 段填入（18 个键，缺项则 Initialize 失败）
config.objects.items_offset        = *ReadLayout(profile, "objects.itemsOffset");
config.objects.count_offset        = *ReadLayout(profile, "objects.countOffset");
config.objects.chunk_size          = *ReadLayout(profile, "objects.chunkSize");
config.objects.item_stride         = *ReadLayout(profile, "objects.itemStride");
config.reflection.ustruct_super_struct  = *ReadLayout(profile, "ustruct.superStruct");
config.reflection.ustruct_property_link = *ReadLayout(profile, "ustruct.propertyLink");
config.reflection.ffield_next           = *ReadLayout(profile, "ffield.next");
config.reflection.ffield_name           = *ReadLayout(profile, "ffield.name");
config.reflection.fproperty_offset_internal = *ReadLayout(profile, "fproperty.offsetInternal");
// ... 其余见 apps/macos_probe_selftest/main.cpp 的 require_uptr 列表

// ④ vtable 表：类名识别用
config.class_vtables = <从 vtable_table.txt 加载，地址 + slide>;

anomaly::macos::MemoryProbe probe(std::move(config));

// ⑤ 等引擎就绪（不要假设立即可用）
while (!probe.Initialize()) { sleep(5); /* 超时则停用 */ }

// ⑥ 使用
auto players = probe.FindObjectsByClass("AHTPlayerCharacter");
for (const auto& p : players) {
    auto velocity = probe.ReadProperty(p.address, "Velocity");
    // velocity.kind / velocity.float_value
}
```

### 4.3 写属性

```cpp
anomaly::macos::PropertyValue value;
value.kind = anomaly::macos::PropertyValue::Kind::kFloat;
value.float_value = 99.5f;
if (!probe.WriteProperty(player_address, "Health", value)) {
    // 失败原因有两种：属性不存在，或目标页 max_protection 不含写。
    // 后者是硬边界（__TEXT 不可写），不是可重试的错误。
}
```

### 4.4 关键契约（调用方必须知道）

1. **必须先 `Initialize()`**，它校验布局并确认对象数组可读。返回 false 表示「引擎未就绪」或「布局配置缺失」。
2. **属性名精确匹配**（区分大小写，与 UE FName 语义一致）。
3. **读属性默认按 float 解释**。类型尚未解析（见「还差什么」），复杂类型需调用方按 `EnumerateProperties` 的 `element_size` 自行判断。
4. **写属性只写数据段**。`__TEXT` 的 `max_protection` 不含写，一律拒绝——这是避免 Bus error 的硬边界。
5. **线程安全**：`MemoryProbe` 内部有 mutex 保护类表与 hook 表，但遍历 9.5 万对象是耗时操作，建议不要在 UE 的 Game 线程调用。

---

## 五、ESP 写端登记

### 5.1 已登记的 target

```cmake
add_library(anomaly_esp_writer SHARED src/game/ue5/esp_writer.cpp)
target_include_directories(anomaly_esp_writer PRIVATE include)
target_compile_options(anomaly_esp_writer PRIVATE -Wall -Wextra -Werror)
set_target_properties(anomaly_esp_writer PROPERTIES
    OUTPUT_NAME "plugin"
    PREFIX ""
    SUFFIX ".dylib"
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/plugins/EspWriter")
```

产物：`build-macos/plugins/EspWriter/plugin.dylib`（52,544 字节）。

输出目录特意写成 `plugins/EspWriter`：`plugins/EspWriter/manifest.json` 里 `"entry": "plugin.dylib"`，宿主按包名目录查找，路径必须与包名一致。

### 5.2 导出符号验证

```
$ nm -gU build-macos/plugins/EspWriter/plugin.dylib | grep Anomaly
0000000000001160 T __Z20AnomalyPluginEntryV1P25AnomalyPluginDescriptorV1
```

符合 SDK 约定的插件入口。ABI 标记为空是**正确现象**：插件只用纯 C ABI（`AnomalyPluginDescriptorV1` + 函数指针），不含 `std::string` 跨边界，因此不携带 C++ ABI 标签——这正是插件边界设计的意图。

### 5.3 补了 locales

`plugins/EspWriter/locales/` 原本是空目录。AGENTS.md 强制要求带用户可见文本的插件必须有 `locales/zh-CN.json`（manifest 的 name/description 会被宿主渲染）。已补：

```json
{
  "schemaVersion": 1,
  "locale": "zh-CN",
  "messages": {
    "window.title": "ESP 共享内存写端",
    "plugin.description": "把 NTE 实体的屏幕坐标写入 AuroraDrive 的共享内存通道，由浮层窗口绘制。"
  }
}
```

---

## 六、还差什么

### 6.1 未接入 Core（需要你定接线位置）

`anomaly_macos_memory_probe` 目前是独立静态库，**没有链进 `anomaly_core`**。原因：探测能力只在「已注入游戏进程」上下文有意义，而 Core 是 Runtime 主体。接线有两种选择，需要你决定：

- **A**：Core 直接链接，由 Core 提供 IPC 服务供外部查询（改动小，但把探测塞进了 Runtime）
- **B**：保持独立，由注入 dylib 链接（职责更清，但需要 dylib 侧的入口）

我倾向 B，但这涉及 platform-layer 正在做的注入链路，需要协调。

### 6.2 未真机验证

所有验证都在构造布局上完成。真机验证需要注入游戏，会改二进制、重签、触发 TCC 弹窗——按硬约束必须先请示用户。

未真机确认的项：
- Profile 锚点在本版本游戏上是否命中
- FNamePool 的 `entryStride=2` 寻址（见 6.3）
- 9.5 万对象遍历的实际耗时

### 6.3 FNamePool 疑点已基本解除

上一版报告里我标记 `entryStride=2` 存疑。本轮用独立数据验证了正确语义：**UE5 的 FNameEntryId 低位是「块内字节偏移 ÷ 2」，不是顺序序号**。

我构造了真实布局的 block（entry 紧排），用偏移编码 id 验证：

```
Velocity 在字节偏移 2  → id = 2/2 = 1  → entry(1) = block+2    ✓ 命中
Health   在字节偏移 12 → id = 12/2 = 6 → entry(6) = block+12   ✓ 命中
header 解析出 len=8 text='Velocity' / len=6 text='Health'
VERDICT: STRIDE-2-WITH-OFFSET-ID 正确
```

所以 `entry = block + entry_index * entryStride` 这个算法是对的。之前测试通不过，是因为我的 fixture 用了顺序 id（1、2）而不是偏移 id。**按名字读属性在真机上的风险大幅降低**，但仍需真机最终确认。

### 6.4 其他未做

1. `ReadWorldLocation` 仍返回 false —— `RootComponent` 偏移不在 profile 里，我没有猜。ESP 若要世界坐标需先补这个 layout 键（`esp_writer.cpp` 用的是 `bounds_center` 服务，不依赖它）。
2. 属性类型未解析 —— `ReadProperty` 按 float 解释，未按 FField 的 class 指针判断 bool/int/FVector。
3. 性能未测。

---

## 六五、构建过程中的并行冲突（已解决）

接入时发现 `cmake/anomaly_macos.cmake` 里 `anomaly_hook_macos` 被定义了两次（第 260 行与第 453 行）：我在上一轮加过一份，另一位 agent 在扩充该文件时也加了一份。CMake 报 `add_library cannot create target ... already exists`。

处理：删掉我那份，保留结构更合理的版本。最终形态是：

- `anomaly_hook_manager`（独立 target）包含 `src/hook/hook_manager.cpp`
- `anomaly_hook_macos` 包含三个 macOS 后端源文件，`target_link_libraries(... anomaly_hook_manager ...)`
- 我把 `-Wall -Wextra -Werror` 保留在 `anomaly_hook_macos` 上

这比另一位 agent 原先把 `hook_manager.cpp` 同时塞进两个 target 更正确——后者会导致符号重复定义。configure 已验证通过。

另外有一次 `ninja` 报 `premature end of file; recovering`，原因同样是并行 agent 同时在写 `build-macos` 目录（当时有另一个 `ninja anomaly_core` 进程在跑）。等对方结束后重新 configure + 构建，干净通过，**不是代码问题**。我没有强删那个目录，避免破坏对方构建。

---

## 七、文件清单

新增：

- `Anomaly/apps/macos_probe_selftest/main.cpp`（正式自检程序）
- `Anomaly/plugins/EspWriter/locales/zh-CN.json`

修改：

- `Anomaly/CMakePresets.json`（钉死 CLT 编译器绝对路径）
- `Anomaly/cmake/anomaly_macos.cmake`（工具链检查 + selftest target + esp_writer target + 移除 rt）

验证产物（`build-macos/`，不提交）：

- `build-macos/anomaly_probe_selftest`（149KB）
- `build-macos/plugins/EspWriter/plugin.dylib`（52KB）