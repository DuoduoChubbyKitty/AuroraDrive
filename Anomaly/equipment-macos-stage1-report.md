# EquipmentManager macOS arm64 阶段一报告

报告位置：**Anomaly 子仓库根**，完整路径为 `/Users/dupi/Desktop/自动驾驶系统/Anomaly/equipment-macos-stage1-report.md`，不在父仓库根。父仓库 `自动驾驶系统` 只把 `Anomaly/` 视为未跟踪目录（`git status --short -- Anomaly/` 输出 `?? Anomaly/`）；本报告的代码状态与 diff 均以 Anomaly 子仓库为准。

日期：2026-11-30。执行范围以本会话最新授权为准：profile 平台选择、arm64 注册表解析、现有字符串语义验证、Web 判空、拒绝符号链接，以及构建和离线测试。没有提交或 push。

本次只读复核修订仅修改报告文字，不修改生产代码或 profile，不重跑构建，不 attach 游戏 PID 24241，不启动、重启或关闭游戏，不写内存，不调用写 RPC，不 commit/push。下文“本轮实现”指此前的代码适配轮次。

## 结果

代码适配、Core 回归构建、EquipmentManager 构建及离线测试已完成。装备插件产物为 arm64 Mach-O；离线测试共 **114 通过、0 失败**。

运行期验收未完成。当前 macOS profile 仍只有 38 个 layout 键，阻塞不止此前列出的 7 项：Load 的短路校验首先缺 `mapSize`；后续 `ValidateLayouts()` 直接需要的 27 个配置键当前全部缺失，详见“剩余阻塞与补齐路径”。本轮实现未请求宿主扫描、加载或热重载插件，未 attach、重启游戏或重新注入 Core，未调用写 RPC，未生成库存快照。Core 的 `profile.state=ready` 不能作为装备插件配置已加载的证据。

## 已有改动与本轮新增

开始时工作区已有 9 个已修改文件和未跟踪的 macOS profile、`macos-port/`。已执行 `git status --short --branch` 和 `git diff --stat` 确认现场；没有回退这些改动。

已有实现，本轮保留并验证：

- CMake 装备插件 target、manifest 的 optional UI/Web、SQLite/CommonCrypto/Security 分支、WinHTTP 不支持平台 stub。
- `avatar_export.hpp` 的 `char16_t` / UTF-8 参数边界，以及 `avatar_images.cpp` 的路径转换。
- `game_bridge.cpp` 的 UTF-16/UTF-8 转换、移除 Windows include、拆开两条不同类型的声明。
- `plugin.cpp` 的 `ProgressMailbox`。

本轮新增生产改动仅在以下 3 个文件；没有重复修改 CMake、manifest、存储层、avatar 头文件或算法：

| 文件 / 函数 | 本轮改动与原因 |
| --- | --- |
| `plugins/EquipmentManager/game_bridge.cpp` / `GameBridge::Load` | 编译期选择 macOS profile 和 UTF-8 module；保留 Windows 文件名、module、RIP 解码以及原 known_entries/layout_symbol 参数。失败诊断包含文件名和期望 module；SDK 加载失败时，经现有 `LoadProfile` 路径读取实际 module（可读取时）。 |
| 同文件 / `DecodeArm64Registry` | 独立的 ADRP+ADD 解码；检查 64 位 ADD immediate 编码、寄存器一致性、对齐、输入长度和地址范围。ADRP 做 21 位符号扩展，以乘 4096 避免对负数左移；ADD 移位从指令位域读取。没有沿用 Windows 的 subtract，也没有新增猜测布局键。 |
| 同文件 / `ReadableMemory`、`ReadBytes` | macOS 用 `mach_vm_region` 检查整个读取跨度的可读性，再调用现有 Core `read_memory`；没有直接解引用游戏指针，没有扩 SDK ABI。 |
| 同文件 / Load 的 macOS 分支 | 连续读取入口 8 字节，与选中 profile candidate 的 entry 比较后才解码。解码地址的成员读取受区域检查；注册表 count 必须为正且等于 `objects->count()`，并检查 chunks 指针及首个 chunk 的可读性。现有 `Pointer()` 的 serial/index 校验保留。 |
| 同文件 / `Dispatch`、`ExportAvatar` | macOS 明确返回 rejected 和“not enabled”诊断，阻断装备写操作及当前阶段的头像创建/导出；Windows 实现保留。 |
| `plugins/EquipmentManager/plugin.cpp` / `Load`、`Start`、`CloseApplications`、`WebRequest` | Web 为可选服务；缺失或服务表不完整时停用。无 Web 时跳过注册、清空 URL、记录明确诊断；清理判空，请求返回 UNAVAILABLE 和说明。有 Web 时保留注册、URL 和请求流程。macOS Start 排队一次只读同步，避免依赖不会触发的 UI 操作。 |
| `plugins/EquipmentManager/recommended_weights.cpp` / `LoadRecommendedWeightsFile` | macOS 改用 `symlink_status`，拒绝普通链接、悬空链接、循环链接及非普通文件；不跟随最后一个路径分量的链接。保留既有错误文本和 Windows 分支。 |

完整工作区 diff 可用以下命令审查；它包含前序实现，不应全部归为本轮成果：

```sh
git diff -- plugins/EquipmentManager/game_bridge.cpp plugins/EquipmentManager/plugin.cpp plugins/EquipmentManager/recommended_weights.cpp
```

## 主路径差异

可回放的 HEAD 基线中，profile 调用位于 `game_bridge.cpp:2132`。此前记录的“本轮开始时 2192 行”来自加入前序改动后的中间态，比 HEAD 多 60 行；该中间态已被覆盖、未保存，**不可回放**，不能作为 HEAD 原行号。新增平台选择如下，调用的其余参数保持不变：

```cpp
#if defined(__APPLE__)
    constexpr const char* kProfileFile = "compatibility.macos-arm64.profile.json";
    constexpr const char* kProfileModule = "异环";
#else
    constexpr const char* kProfileFile = "compatibility.profile.json";
    constexpr const char* kProfileModule = "HTGame.exe";
#endif
```

```diff
-        if (!self.profile.Load(api, "compatibility.profile.json", {"nte", "HTGame.exe", ".text", "equipment-manager-v1"},
+        if (!self.profile.Load(api, kProfileFile, {"nte", kProfileModule, ".text", "equipment-manager-v1"},
```

可回放的 HEAD 基线中，注册表位移读取与计算位于 2138–2139 行。此前记录的“本轮开始时 2198–2199 行”同属多 60 行的已覆盖中间态，**不可回放**。原计算现置于 Windows 分支，macOS 使用以下分支：

```cpp
const auto instruction = self.profile.Address("object-registry");
#if defined(__APPLE__)
const auto entry = self.Block(instruction, 8);
const auto* candidate = self.profile.Selected("object-registry");
if (!candidate || candidate->entry != entry)
    Fail("The object registry entry does not match the selected Profile");
self.registry = DecodeArm64Registry(instruction, entry);
#else
const auto displacement = self.ReadValue<std::int32_t>(instruction + self.V("registryRipOffset"));
self.registry = instruction + self.V("registryInstructionSize") + displacement - self.V("registrySubtract");
#endif
```

没有修改 profile 的任何数值或添加结构键。候选 entry 与 `profiles/nte/nte-mac-arm64.json` 的 `ue5.GObjects.pattern` 前 8 字节一致：

```text
16 BB 08 B0 D6 82 2D 91
ADRP: 0xb008bb16
ADD:  0x912d82d6
registers: 22 22 22
```

离线验证用源 profile 的 anchor `0xff4eb8`，预期值独立取其既有 resolver 的 `anchor + addend`；解码结果同为 `0x12755b60`。这是文件数据与算法的交叉检查，不是当前游戏进程中虚拟地址的实测。

## 构建与语法验证

执行命令：

```sh
cmake --preset macos-arm64
cmake --build --preset macos-arm64 --target anomaly_core --parallel 8
cmake --build --preset macos-arm64 --target anomaly_builtin_equipment_manager --parallel 8
```

此前记录配置成功；以下逐字控制台输出**未留档、不可复核**，仅保留为当时的执行记录，不作为本次复核取得的原始日志：

```text
-- Configuring done (0.6s)
-- Generating done (0.1s)
-- Build files have been written to: /Users/dupi/Desktop/自动驾驶系统/Anomaly/build-macos
```

此前记录 Core 回归成功，末尾控制台输出如下；该逐字输出**未留档、不可复核**：

```text
[3/3] Linking CXX shared library bin/Anomaly/Anomaly.Core.dylib
```

此前记录装备插件按修改分块构建均成功；最后一次控制台输出如下，逐字内容及其中 warning 条数均**未留档、不可复核**：

```text
[1/2] Building CXX object CMakeFiles/anomaly_builtin_equipment_manager.dir/plugins/EquipmentManager/game_bridge.cpp.o
3 warnings generated.
[2/2] Linking CXX shared library bin/Anomaly/plugins/EquipmentManager/plugin.dylib; Staging EquipmentManager manifest (entry -> plugin.dylib)
```

此前将“3 warnings”归因为既有 SDK 快照聚合初始化，并记录 `plugin.cpp` 聚合初始化、Core 的 `__fastcall` 和重复静态库链接 warning；这些构建控制台原文及准确条数**未留档、不可复核**，不能据此认定本次复核重现了 warning 数量或归因。本次未重跑构建。

通过 `ninja -C build-macos -t commands anomaly_builtin_equipment_manager` 检查实际 game_bridge 编译命令：

```text
compiler: /Library/Developer/CommandLineTools/usr/bin/clang++
-arch: arm64
-isysroot: /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk
-mmacosx-version-min=14.0
```

三份修改过的 TU 分别执行以下语法检查，均退出 0、无错误；`SOURCE` 依次是 `game_bridge.cpp`、`plugin.cpp`、`recommended_weights.cpp`：

```sh
/Library/Developer/CommandLineTools/usr/bin/clang++ -std=c++20 -fsyntax-only \
  -isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk \
  -I plugins/EquipmentManager -I include -I third_party/nlohmann/include -I build-macos/generated \
  plugins/EquipmentManager/SOURCE
```

这是语法验证，不是链接验证，也不证明 ABI。另已执行上面的实际 target 链接验证；链接成功同样不证明与目标 UE 版本的 ABI 一致。

## 产物检查

命令：

```sh
ls -l build-macos/bin/Anomaly/plugins/EquipmentManager/plugin.dylib
file build-macos/bin/Anomaly/plugins/EquipmentManager/plugin.dylib
otool -L build-macos/bin/Anomaly/plugins/EquipmentManager/plugin.dylib
```

结果：

```text
-rwxr-xr-x@ 1 dupi staff 3221792 Nov 30 22:50 build-macos/bin/Anomaly/plugins/EquipmentManager/plugin.dylib
Mach-O 64-bit dynamically linked shared library arm64
@rpath/plugin.dylib
/usr/lib/libsqlite3.dylib
/System/Library/Frameworks/Security.framework/Versions/A/Security
/usr/lib/libc++.1.dylib
/usr/lib/libSystem.B.dylib
```

动态依赖只有允许的系统库；没有新增第三方依赖。

## 离线测试

测试源码及二进制在 `.local/`，未加入 CMake 或版本控制。测试驱动提取当前生产函数体，使用独立的指令向量、Unicode 无效序列、FIPS 哈希向量和文件系统行为作断言；不复制解码算法来生成预期值。Web 生命周期测试使用最小服务驱动，不代表真实宿主已加载插件。

| 测试 | 结果 | 范围 |
| --- | --- | --- |
| main-path | 32 通过 / 0 失败 | ADRP 正负极值、页对齐、ADD 的 0/12 移位、错误编码/寄存器/长度/地址范围；源 profile 交叉检查；UTF-8 module 精确匹配；本地映射可读与不可读跨度。 |
| strings/avatar | 44 通过 / 0 失败 | 实际 GameString/GameUtf8String 函数体的 ASCII、中文、emoji、最大码点、空串、2 字节读取量、孤立代理、未终止、数组边界、overlong、截断、嵌入 NUL；现有 avatar UTF-8 转 UTF-16。 |
| crypto | 3 通过 / 0 失败 | 现有 macOS Sha256 的空串、abc、多块 FIPS 向量。没有运行 Windows BCrypt 二进制测试。 |
| web/read-only | 26 通过 / 0 失败 | 无 Web 的启动/清理/错误返回，有 Web 的原注册/URL/请求/清理，macOS 一次同步请求，装备写入口和头像导出拒绝。 |
| files/network | 9 通过 / 0 失败 | 合法普通文件、普通/悬空/循环链接、目录、缺失文件，现有网络 stub 的明确错误和取消。 |
| 合计 | **114 通过 / 0 失败** | 离线行为验证；不等于真实引擎 ABI 验证。 |

可重现命令：

```sh
/Library/Developer/CommandLineTools/usr/bin/clang++ -std=c++20 \
  -isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk -I include \
  .local/equipment-stage1-main-path-test.cpp -o .local/equipment-stage1-main-path-test
.local/equipment-stage1-main-path-test

/Library/Developer/CommandLineTools/usr/bin/clang++ -std=c++20 \
  -isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk -I plugins/EquipmentManager \
  .local/equipment-stage1-strings-crypto-test.cpp -o .local/equipment-stage1-strings-crypto-test
.local/equipment-stage1-strings-crypto-test

/Library/Developer/CommandLineTools/usr/bin/clang++ -std=c++20 \
  -isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk \
  -I plugins/EquipmentManager -I include -I third_party/nlohmann/include \
  .local/equipment-stage1-platform-test.cpp plugins/EquipmentManager/recommended_weights.cpp \
  -o .local/equipment-stage1-platform-test
.local/equipment-stage1-platform-test
```

真实末次输出：

```text
main-path: 32 passed, 0 failed
strings/avatar: 44 passed, 0 failed
crypto: 3 passed, 0 failed
web/read-only: 26 passed, 0 failed
files/network: 9 passed, 0 failed
```

测试驱动调试记录：首次平台测试编译缺少 SDK C++ helper include，并使用了未声明的 mkdtemp；修正测试 include、改用标准 filesystem 创建本地夹具后编译通过。随后普通文件用例因使用的内置默认 catalog 的 characters 为空而失败，输出 `files/network: 8 passed, 1 failed`；改为含角色记录的合法测试 JSON 后全部通过，未修改生产解析器或业务数据。

`anomaly_win32_compat_contract_test` 存在。**该 target 不在 `ninja -t targets` 默认列表内，本轮未重跑。** 此前据默认列表写成“未配置”是错误的。`cmake/anomaly_macos.cmake:390` 有定义，`build.ninja` 有构建规则，`ninja -C build-macos -t targets all` 可见编译及链接规则；只读复核提供的 `.ninja_log` 记录还表明它在 11-28、11-29 已实际编译链接。历史编译链接记录不等于本轮执行了该测试，也不证明其运行通过；本次未修改 CMake 选项或重跑测试。

## 剩余阻塞与补齐路径

使用 Python `jsonschema.Draft7Validator` 按磁盘上的 `schemas/plugin-profile.schema.json` 验证 macOS profile：PASS，layout 数量仍为 38。`module.pattern` 为 `^[^\x00-\x1F\x7F]+$`；没有修改 schema。`gameDataCharacterTable=9224`：**来源待核对**。

**Load 当前首先会因缺 `mapSize` 失败，不会一次报告全部缺项。** 该路径只有一处布局合同的短路 `||` 校验：

```cpp
registryChunkSize == 0 || mapSize < sizeof(Array) || gridMaximum != 5 || gridMinimum != 1
```

其中每项实际由 `V()` 读取，`sizeof(Array)==16`。现有 `registryChunkSize=65536` 使第一项为 false；若前面的服务查询、profile 与入口解析均成功，接着读取缺失的 `mapSize` 时，`V()` 就抛出 `Missing Profile layout field: mapSize`，不会继续求值 `gridMaximum`、`gridMinimum`。这是代码路径分析，并非本轮执行 Load 得到的日志。

此前七项中的另外四项——`structProperties`、`structSize`、`playerStateInventory`、`inventoryContainerMap`——属于后续 `EnsureContext()` → `ValidateLayouts()` 及其反射辅助函数的运行期路径，不是该 Load 校验主动检查的字段。

**`ValidateLayouts()` 直接需要 27 个 layout 键，macOS profile 当前提供 0 个。** 这里的“直接”包括其 `StructSize` / `MemoryProperty` 传入的布局键和 `V("mapSize")`，不包含辅助函数间接读取的 `structSize`、`structProperties` 等通用反射基线。此前七项中只有 `mapSize`、`playerStateInventory`、`inventoryContainerMap` 在这 27 项内，其余 24 个缺项如下：

| 类别 | 另外缺失的键 |
| --- | --- |
| 物品（7） | `itemSize`、`itemId`、`itemUid`、`itemAmount`、`itemTemporary`、`itemRandomBase`、`itemRandom` |
| 装备（6） | `equipmentSize`、`equipmentLevel`、`equipmentExperience`、`equipmentCharacter`、`equipmentLocked`、`equipmentDiscarded` |
| 角色（3） | `characterSize`、`characterSlots`、`characterCoreSlots` |
| 槽位（6） | `slotSize`、`slotState`、`slotUid`、`slotAnchor`、`slotRow`、`slotColumn` |
| 行（2） | `rowSize`、`rowSlots` |

以上 24 项均为 `unconfirmed: true`，缺少对应 macOS 对象/记录的尺寸或字段偏移证据。即便此前七项全部补齐，后续在类定位和基线读取成功的前提下，`ValidateLayouts()` 的第一个 `StructSize(item, "itemSize")` 仍会因缺少 `itemSize` 而失败，不能宣称“只差 7 个布局键”。再往后的容器、物品内容、静态表和只读函数入口同样需要核验；当前 symbols 仍只有 object-registry。

此前七项应分为可离线补齐的五项和需只读实测的两项，而不是笼统标为全部必须 attach：

| 键 | 补齐路径与证据状态 |
| --- | --- |
| gridMinimum | **可离线确认：1**。由代码 `gridMinimum != 1` 的硬性合同唯一确定，不需要从 Windows profile 取值。 |
| gridMaximum | **可离线确认：5**。由代码 `gridMaximum != 5` 的硬性合同唯一确定，不需要从 Windows profile 取值。 |
| structProperties | **可离线推导：80，需一次交叉验证**。按本次只读复核提供的 UE5 UStruct 固定布局关系，结合 macOS 已实测基线 `ustruct.superStruct=64`、`ustruct.children=72` 推导；尚不能标成独立实测值。 |
| structSize | **可离线推导：88，需一次交叉验证**。使用同一 macOS UStruct 基线与固定布局关系；尚不能标成独立实测值。 |
| mapSize | **可离线补齐路径：80，有同构支撑，仍需核对具体布局**。macOS profile 的 `assets.setSize=80` 提供 TSet 同构证据，应离线交叉核对当前 TMap/TSet 的成员组成与分配器布局一致性，不直接照抄 Windows 数字。 |
| playerStateInventory | `unconfirmed: true`。据本次只读复核，相关反射 UPROPERTY 已被 strip，不能靠现存反射表离线取得偏移；后续必须另行授权一次只读 attach 实测 HTPlayerState → InventoryComponent。 |
| inventoryContainerMap | `unconfirmed: true`。据同一复核，相关反射 UPROPERTY 已被 strip；后续必须另行授权一次只读 attach 实测库存组件 → InventoryContainerMap。 |

该表记录后续补齐路径，不代表五项已写入 profile 或两项已实测。本次仅改报告，保持生产配置原值；禁止照抄 Windows 数值。本次不得 attach PID 24241，不能在本轮执行表中的后续实测。

## 既有运行期观察与未验证项

本轮实现只读取既有诊断和日志，没有触发加载。此前记录的 state=5、Core 状态、宿主计数及快照存在性如下；它们不能证明装备插件加载成功：

```text
pid=24241 monitor poll=1 state=5 last_error=0 generation=1
game PID: 24241
runtimeState: running
profile.state: ready
profile.tickHookReady: True
repository.plugins count: 0
pid=24241 plugin_host=ready count=7
inventory snapshot exists: False
```

PID 来自此前查询，没有写进实现。这里 profile.state 是 Core 的状态，`repository.plugins=0` 是诊断仓库列表计数，不能替代宿主的 `plugin_host=ready count=7`。**未获得运行期加载证据，插件加载未验证。** 此前报告中的启动标记加“NO MATCH”是查询结果说明，不是运行日志原文，现已删除；按本次只读复核，该启动标记在 `/tmp/anomaly-core-inject-logs/anomaly-runtime.log` 及 `.jsonl*` 中均零命中，仅在 `.local/codex-equipment-prompt.md` 的待执行 grep 清单中出现。也没有实际执行 GameBridge::Load 后取得的失败日志。

未验证：宿主发现/激活 EquipmentManager、游戏内入口 8 字节与解码地址、注册表计数和对象指针实测、真实 HTPlayerState/库存容器/物品、游戏内反向观察。快照目标路径 `build-macos/bin/Anomaly/state/equipment-readonly-snapshot.json` 当前不存在，本轮未创建占位文件。

## 回归与交付状态

- `git diff --check` 通过。没有暂存、commit 或 push；构建产物和 `.local/` 测试未进入版本控制。
- Windows profile 的 `git diff` 为空；用 HEAD 对照确认原 RIP displacement 和 registry 计算两行保留。Windows 文件属性检查分支保留，有 Web 服务时原注册流程经离线服务驱动验证。Windows 原生构建未验证。
- SDK ABI、ue5.h、schema、CMake、manifest、算法和存储层均无本轮新增改动。已有前序变更仍保留。
- 停止位置是插件加载与运行期验收，阻塞原因是实测配置缺失；代码适配、构建和上述离线验证已经完成。
- 本次报告修订只更改 `Anomaly/equipment-macos-stage1-report.md` 的文字；没有修改生产代码、profile 或构建配置，也没有操作目标进程或提交 Git 变更。
