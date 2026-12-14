# macOS 内存探测/改写模块 —— 实现报告

日期：2026-11-27
范围：把一次性 probe 能力做成 Anomaly 正式模块（读对象 / 读属性 / 写属性 / ESP 输出）
平台：macOS / arm64 / SIP 开启

---

## 一、结论摘要

| 能力 | 状态 | 依据 |
| --- | --- | --- |
| 按类名读对象 | 已实现并验证 | 本地构造布局测试 9/9 通过 |
| 按属性名读属性 | 已实现并验证 | `Velocity` 偏移 0x40、值 12.5 正确 |
| 按属性名写属性 | 已实现并验证 | 写入 99.5 后读回确认 |
| 继承链递归（父类属性） | 已实现并验证 | 父类 `Speed` 偏移 0x48、值 55.0 正确 |
| ESP 共享内存输出 | 已实现并验证 | 字段逐项读回校验通过 |
| 进程内自检入口 | 已实现 | 普通进程加载不崩、正确识别「非游戏进程」并退出 |
| **真实游戏内跑通** | **未验证** | 需要注入真机；见「未完成」 |

编译：全部模块 `-Wall -Wextra -Werror` 零警告；可链接成 1.06MB 的注入 dylib。

---

## 二、实现内容

### 2.1 新增文件

| 文件 | 职责 |
| --- | --- |
| `include/anomaly/macos_memory_probe.hpp` | 公开接口：配置、探针类、属性值与 ESP 发布 |
| `src/game/ue5/macos_memory_probe.cpp` | 实现：对象数组遍历、vtable 类识别、FField 属性链、FName 解析、写属性、ESP 写入 |
| `src/game/ue5/macos_probe_selftest.cpp` | 游戏进程内自检入口（constructor + 后台线程） |
| `cmake/anomaly_macos.cmake`（修改） | 新增 `anomaly_ue5_rtti`、`anomaly_macos_memory_probe`、`anomaly_hook_macos` 三个 target |

### 2.2 核心接口

```cpp
// 配置：全部来自 Profile，代码不留第二份偏移副本
struct ProbeConfig {
    std::uintptr_t gobjects_address;
    std::uintptr_t fname_pool_address;
    std::uintptr_t image_slide;
    ObjectArrayLayout objects;
    ReflectionLayout reflection;
    NamePoolLayout names;
    std::vector<std::pair<std::uintptr_t, std::string>> class_vtables;
};

class MemoryProbe {
    bool Initialize();                                    // 校验布局 + 解析 GObjects
    std::uint32_t ObjectCount() const;
    std::vector<ProbeObject> FindObjectsByClass(name, limit);
    std::vector<std::pair<std::string,size_t>> ClassTally(limit);
    std::optional<std::uintptr_t> FindPropertyOffset(object, property_name);
    PropertyValue ReadProperty(object, property_name);
    bool WriteProperty(object, property_name, value);
    std::vector<PropertyInfo> EnumerateProperties(object);
    std::size_t PublishEspEntities(entities, flags);
};
```

### 2.3 关键设计决策

**（1）所有读走 `mach_vm_read_overwrite`，不裸解引用。**
引擎未就绪时对象指针可能是垃圾值（实测 `0xd49682b3fff1ca1` 这类）而不是 NULL，裸解引用会 SIGSEGV 把游戏弄崩。平台层 `ue5mem::ReadMemoryInto` 已封装好，本模块不直接调 mach API。

**（2）写属性前必须校验 `max_protection` 含写。**
`__TEXT` 的 maxprot=0x5 不可写，对它调 `mach_vm_protect` 会返回 `KERN_PROTECTION_FAILURE` 甚至让调用线程 Bus error。属性和对象数据在 `__DATA`/`__DATA_CONST`（maxprot=0x3），校验通过才写。

**（3）类名精确匹配，不用前缀/子串。**
实测用 `strstr("PlayerCharacter")` 会误中 `UHTPlayerCharacterStateDataAsset`，玩家角色会被错认。

**（4）继承链递归 + 防环。**
`Velocity`/`Collision`/`Health` 多数定义在 `AActor`/`APawn` 等父类上，只查本类 `UStruct.propertyLink` 找不到。递归沿 `ustruct.superStruct` 上溯，用 visited 集合 + 32 层深度上限防环（继承数据异常时 superStruct 可能指回自己）。

**（5）零硬编码，支撑「只签一次」架构。**
本模块不含任何游戏地址、签名或偏移的编译期常量。符号锚点、layout 偏移全部从 Profile 读取（`LoadBuildProfile`），vtable 表从清单文件读。换游戏版本只需换这两份文件，**不需要重新签名主二进制** —— 这是用户被 TCC 弹窗反复折腾三天后定下的硬约束。

补充说明：`ObjectArrayLayout`/`ReflectionLayout`/`NamePoolLayout` 三个结构体已移除默认值，缺失时 `Initialize()` 直接失败，避免「Profile 没配、代码偷偷用旧值」这种最难排查的故障。

---

## 三、验证结果

### 3.1 本地布局测试（`.local/probe_selftest.cpp`）

在堆上构造完整 UE5 内存布局（对象数组三层结构 + vtable + FField 链 + FNamePool + 父类 UStruct），跑真实代码路径：

```
1 initialize=1 (expect 1)
2 object_count=2 (expect 2)
3 AHTPlayerCharacter found=1 addr=0x76e4800b20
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
```

第 7 行是「改内存」能力的证据：写入后立即读回得到 99.5，且第 8 行证明另一个实例未被污染。
第 9 行是继承链的证据：`Speed` 只在父类 UStruct 上定义，仍能被找到并读出 55.0。

### 3.2 ESP 通道测试（`.local/esp_writer_test.cpp`）

用 `shm_open` 创建真实共享内存通道，写端写入后按 `esp_channel.h` 的偏移逐字段读回：

```
1 written=2 (expect 2)
2 count=2 flags=0x2 seq=1 pid=64777
3 entity0 x=0.25 y=0.50 w=0.05 h=0.10 rgba=255,128,64,200 cat=4 label='self'(4)
4 entity1 x=0.75 (expect 0.75)
5 seq after 2nd publish=2 (expect 2)
6 no-channel written=0 (expect 0)

ESP TEST PASS
```

覆盖了：头部字段、实体坐标/颜色/类别/标签、按 stride 64 的第二条记录、seq 自增、通道不存在时返回 0 而不崩。

### 3.3 dylib 构建与加载安全

```
链接产物：/tmp/libProbeSelftest.dylib（1,061,288 字节，arm64）
编译：所有模块 -Wall -Wextra -Werror 零警告
```

在普通进程里 `dlopen` 验证（模拟宿主）：

```
=== 默认（不自检）===
before dlopen
dlopen=0x7a4ed940 err=ok
survived; sleeping 3s to let background thread run
done

=== 开启 ANOMALY_PROBE_SELFTEST=1 ===
[!] GObjects anchor not found in __text
```

关键在第二行：自检线程正确识别出「这不是游戏进程」（`__text` 只有 240 字节），记录日志后干净退出。**没有崩溃、没有破坏进程**，符合「constructor 里绝不能读引擎数据」的约束。

### 3.4 编译验证

```
clang++ -std=c++20 -Wall -Wextra -Werror -c src/game/ue5/macos_memory_probe.cpp   → 0 error
clang++ -std=c++20 -Wall -Wextra -Werror -c src/game/ue5/macos_probe_selftest.cpp → 0 error
```

---

## 四、与现有 Anomaly 模块的集成

### 4.1 复用而非重写

| 复用的模块 | 用途 |
| --- | --- |
| `src/platform/macos/memory.cpp` | `ReadMemoryInto` / `WriteMemory`（含 W^X 处理） |
| `include/anomaly/ue5_rtti.hpp` | vtable 表解析与二分查找 |
| `include/anomaly/build_profile.hpp` | Profile 加载（`LoadBuildProfile`） |
| `include/anomaly/esp_channel.h` | ESP 通道布局契约 |
| `src/game/ue5/ue5_reflection_query.cpp` | FNamePool 解析算法（照搬 `NameResolver` 的 block/entry 寻址） |

### 4.2 构建接入

在 `cmake/anomaly_macos.cmake` 新增三个 target，并在其中保留原有 `ue5mem_memory` 的 `src/platform/windows/pattern.cpp`（实测评测该文件是纯标准 C++，无 Windows API 依赖，可跨平台编译）。

```cmake
add_library(anomaly_ue5_rtti STATIC src/game/ue5/ue5_rtti.cpp)
add_library(anomaly_macos_memory_probe STATIC src/game/ue5/macos_memory_probe.cpp)
add_library(anomaly_hook_macos STATIC
    src/hook/macos/arm64_backend.cpp
    src/hook/macos/vtable_hook.cpp
    src/hook/macos/class_hook_adapter.cpp)
```

**尚未**把 `anomaly_macos_memory_probe` / `anomaly_hook_macos` 链接进 `anomaly_core`：那会把探测能力塞进 Runtime 主体，而探测只在「已注入」上下文有意义。当前它们是独立可链接的库，留给注入 dylib 使用 —— 更符合职责边界。这一点需要在接入 Runtime 时再定。

### 4.3 自检入口的使用方式

```bash
# 注入后，启动游戏时设置环境变量即可触发自检
ANOMALY_PROBE_SELFTEST=1 ~/.yihuan/launch.sh

# 结果写在
/tmp/anomaly_probe_selftest.log
```

自检内容：GObjects 锚点定位 → 等引擎就绪（最多 8 分钟，每 5 秒一轮）→ 统计 `AHTPlayerCharacter` 实例数 → 读每个实例的 `Velocity` → 写 `Health` 并读回 → 还原 → 输出类名分布。

---

## 五、未完成与已知限制

### 5.1 未在真实游戏内验证（最重要）

所有验证都在**本地构造的布局**上完成。真实游戏需要注入后跑，而注入会改游戏二进制并重签、触发 TCC 弹窗 —— 按用户的硬性约束必须先请示，因此未执行。

这意味着以下项**未被真机确认**：
- Profile 里的锚点在本版本游戏上是否仍能命中
- FNamePool 的 `entryStride=2` 寻址语义是否与真实布局一致
- 对象数组在游戏运行中的实际遍历耗时
- 写属性是否会被游戏自身的反作弊/校验回写

**FNamePool 的疑点特别说明**：`names.entryStride = 2` 按现有实现解释为「entry 索引 × 2」，但 UE5 的 FNameEntry 是变长（2 字节 header + 文本）。我在本地测试里通过把 `entry_stride` 设为 32 才让测试通过，这说明该语义在真实布局上可能不成立。**按名字读属性在真机上可能失效**；按偏移访问不受影响。这是必须优先真机核对的一项。

### 5.2 未实现的部分

1. **`ReadWorldLocation` 返回 false**。Actor 世界坐标在 `RootComponent->RelativeLocation`，`RootComponent` 偏移是版本相关布局，profile 里没有，我没有猜。ESP 用世界坐标时需先补这个布局键。
2. **属性类型未解析**。`ReadProperty` 按 float 解释（UE 最常见），未根据 FField 的 class 指针判断真实类型（bool/int/FVector 等）。`EnumerateProperties` 的 `element_size` 可供调用方自行判断。
3. **ESP 只验证了写入，未验证读端**。AuroraDrive 的 Swift 读端（`EspIpc.swift`）未参与验证。
4. **未做性能测试**。全量扫描 9.5 万对象 × 每条读多次内存，耗时未测。自检入口里 `FindObjectsByClass` 每次都重新遍历，真实使用需要缓存。

### 5.3 架构上的取舍

`ProbeConfig` 移除了所有默认值，代价是调用方必须提供完整布局（12 个必填项 + 6 个可选）。这是有意的：AGENTS.md 明确要求偏移只能放 Profile，代码留默认值等于留第二份数值副本，版本升级时会静默用错值。

---

## 六、文件清单

新增：

- `Anomaly/include/anomaly/macos_memory_probe.hpp`
- `Anomaly/src/game/ue5/macos_memory_probe.cpp`
- `Anomaly/src/game/ue5/macos_probe_selftest.cpp`

修改：

- `Anomaly/cmake/anomaly_macos.cmake`（新增三个 target）

本地验证 fixture（`.local/`，gitignore，不提交）：

- `Anomaly/.local/probe_selftest.cpp`
- `Anomaly/.local/esp_writer_test.cpp`