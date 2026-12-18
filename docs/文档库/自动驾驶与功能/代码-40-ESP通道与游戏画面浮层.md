# 代码-40-ESP通道与游戏画面浮层（Anomaly 后端桥接）

> 本文记录「在游戏画面上实时显示框框」这条链路的**完整契约**：共享内存布局、
> 坐标约定、碰撞三态语义、降级行为。写端（Anomaly C++）与读端（AuroraDrive Swift）
> 都以此为准；两侧源码里的注释均回指本文。
>
> 相关实现：
> - 读端 + 布局常量：`Sources/AuroraDrive/Core/EspIpc.swift`
> - 浮层窗口 + 绘制：`Sources/AuroraDrive/App/ESPOverlayWindow.swift`
> - 自检：`Sources/AuroraDrive/Core/EspSelfTest.swift`（`--esp-selftest`）
> - 写端 C++ 契约：`Anomaly/include/anomaly/esp_channel.h`

---

## 1. 为什么是这条链路（架构决策）

用户的核心要求是「**框框画在游戏屏幕上，不是画在 AuroraDrive 的预览框里**」。
这决定了整体形态：

```
  游戏进程（异环）
  ┌─────────────────────────────────────┐
  │  Anomaly Runtime（注入的 dylib）     │
  │    · UE5 反射 → 实体包围盒            │
  │    · 相机投影 → 屏幕归一化坐标         │
  │    · 写 /aurora_esp_v1 共享内存       │
  └──────────────┬──────────────────────┘
                 │ POSIX 共享内存（20KB 定长）
                 ▼
  AuroraDrive UI 进程
  ┌─────────────────────────────────────┐
  │  EspChannelReader（主线程 tick 读）   │
  │  ESPOverlayWindow（整屏透明窗口）      │
  │    level = .screenSaver               │  ← 压过全屏游戏
  │    .fullScreenAuxiliary               │  ← 跟随游戏全屏 Space
  │    ignoresMouseEvents = true          │  ← 不拦游戏操作
  │    backgroundColor = .clear           │  ← 绝不遮蔽画面
  └─────────────────────────────────────┘
```

**为什么不让 Anomaly 自己画**：Anomaly 原带 DX12 渲染层（`src/render/dx12/`）与
GUI（`src/ui/`），这两个已在架构决策中取消 —— AuroraDrive 已有 SwiftUI + Metal
+ 抓屏，渲染归它；Anomaly 只做纯后端（Runtime + 插件宿主 + UE5 反射 + IPC）。
把框画在游戏窗口"内部"需要 hook Present 并注入渲染，代价远高于一个透明浮层窗口，
且与「不移植渲染层」的决策直接冲突。

**为什么不复用 `/aurora_frame_v1`**：帧通道是「引擎 → UI」的单向大对象流
（75MB 像素 + 检测 + 掩码），写端是 AuroraDrive 引擎进程；ESP 的写端在**游戏进程内**，
数据是几十条 64B 记录。硬塞进去会让两个协议互相污染 `protocolVersion` 语义，
并迫使 Anomaly 理解整条帧布局。故独立通道、独立版本号。

---

## 2. 共享内存布局

通道名 `/aurora_esp_v1`，协议版本 `1`，魔数 `0x41455350`（"AESP"）。

```
偏移      大小            字段
────────────────────────────────────────────────────────
0         4096            头部（下面的字段都在这一区）
  +0      u32             magic         = 0x41455350
  +4      u32             version       = 1
  +8      u32             headerSize    = 4096
  +12     u32             capacity      = 256
  +16     u32             stride        = 64
  +20     u32             flags         见 §4
  +24     u32             count         本帧实体数（≤ capacity）
  +28     u32             writerPid     写端 PID（诊断）
  +32     u64             seq           世代号（偶=稳定，奇=写入中）
  +40     f64             heartbeat     写端心跳（mach 绝对秒）
  +48     u32             collision     碰撞三态，见 §5
  +52                  （保留，全 0）
────────────────────────────────────────────────────────
4096      256×64          实体记录区
  每条记录（64B）：
  +0      f32   x           归一化左上原点，[0,1]
  +4      f32   y           向下为正（UE/Slate 习惯）
  +8      f32   width
  +12     f32   height
  +16     u8    r / g / b / a      （+16/+17/+18/+19）
  +20     u8    category          0=未知 1=载具 2=行人 3=道具 4=自车 5=危险
  +21     u8    labelLen          含 NUL 的字节数，0=无标签
  +24     char[40] label         UTF-8
```

**总大小 20480 字节**（4096 + 256×64）。30Hz 满帧写入 <600KB/s，可忽略。

### 2.1 对齐（硬性，违反会崩溃）

Swift 读端用 `load(fromByteOffset:as:)`，**未对齐访问是运行时 fatalError**
（不是编译错误）。约束：

- `u64` / `f64` 字段必须落在 **8 字节边界**；
- 实体区起点 4096、步长 64 —— 天然 8 字节对齐；
- 头部前 8 个 `u32` 正好占满 0~31，8 字节字段从 32 起，故 `seq=32`、`heartbeat=40`。

两侧都用编译期/自检断言钉死：Swift 侧 `EspChannelLayout.selfCheck()`，
C++ 侧 `static_assert`。**改偏移时两边会立刻报错，不会拖到运行时。**

> 实测教训（2026-11-26）：初版把 `seq` 放在偏移 20，自检一到 B 组就
> `Fatal error: load from misaligned raw pointer`。这就是为什么现在有对齐断言。

### 2.2 macOS 特有：shm 对象按 16KB 页取整

`ftruncate(fd, 20480)` 之后 `fstat` 报的是 **32768**。读端的尺寸校验因此
只能要求 `size >= 总大小`，不能要求精确相等 —— 否则读端永远连不上。
真正的布局一致性由 **magic + version + stride** 三项保证（它们才是
"字段语义是否对齐"的判据，尺寸只防越界）。

---

## 3. 一致性：seq 世代号

写端发布一帧的协议：

```
seq += 1        // 变奇：开始写
写 flags / collision / heartbeat / count / 实体区
seq += 1        // 变偶：稳定，可读
```

读端：

```
读 seqBefore → OSMemoryBarrier() → 必须是偶数，否则本帧作废
读 heartbeat / flags / collision / count / 实体
OSMemoryBarrier()
读 seqAfter  → 必须等于 seqBefore，否则本帧作废
```

代价是读端多两次 `load`，收益是**永远不会画出半新半旧的框**（那种画面比不画还糟）。

> ⚠️ **两处容易写错的地方**（`EspChannelReader.readFrame` 的现行实现）：
> 1. **心跳必须在 seq 稳定窗口之内读**。写端先写 `heartbeat`、最后才把 `seq` 恢复成偶数；若先读心跳再读 `seq`，可能拿到「上一帧的心跳 + 这一帧的数据」。把 seq 检查放到最前面，读前后 seq 一致才能保证 `heartbeat` / `flags` / `collision` / 实体都属于同一帧。
> 2. **ARM64 是弱内存序，读端也要屏障**。写端已在 seq 奇偶两侧加 release 屏障（`esp_protocol.h` 的 `ChannelWriter.Publish`），但读端若不加 acquire 屏障，CPU 可把后面的数据 load 重排到 seq 检查之前。故读前读后各一次 `OSMemoryBarrier()`——极少成本、每帧一次。

---

## 4. 头部 flags

| 位 | 名称 | 语义 |
|---|---|---|
| 0 | `invalid` | 写端认为本帧坐标不可信（暂停/场景切换/反射未就绪）。读端**清空浮层**，不保留上一帧。 |
| 1 | `reflectionReady` | 写端已连上 UE5 反射（即使 count=0 也说明通道健康）。 |

`invalid` 与 `count=0` 的区别很重要：

- `count=0` → 「这一帧确实没有实体」（正常，浮层画空）
- `invalid` → 「这一帧的坐标不可信」（浮层必须清空，不能拿旧数据顶上）

---

## 5. 碰撞三态（RL reward 的唯一碰撞口径）

头部 `collision` 字段取三个值，与 Swift 的 `Bool?` 一一对应：

| 值 | Swift | 含义 | RL 行为 |
|---|---|---|---|
| 0 `unknown` | `nil` | 无可靠观测 | **回落到**「按油门但速度骤降」推断（改动前行为） |
| 1 `clear` | `false` | 明确没撞 | **抑制**速度骤降推断 |
| 2 `hit` | `true` | 明确撞了 | **直接采信** |

**为什么必须区分 `unknown` 和 `clear`**：`OnlineTrainingRuntime.process()` 里原有的
碰撞推断会把「高速过弯的断崖掉速」误判成碰撞，发出错误的 `-5` 惩罚。有可靠观测时
应当覆盖它；但**没有观测时必须保持原行为** —— 用 `Bool` 无法表达这个区别。

代码落点：

- `FrameSignals.externalCollision: Bool?`（`Sources/AuroraDrive/RL/OnlineTrainingRuntime.swift`）
- 判定收敛在一处：`process()` 里的 `collisionDetected` 闭包（`if let external = ... { return external }`）
- DriveState 侧：`espCollisionObservation` ← `ESPOverlayWindow.collisionObservation` ← 通道字段

**写端必须显式写 `unknown`（而不是 `clear`）**：没接碰撞信号时写 0，
否则读端会误以为"观测到没撞"从而抑制推断。

---

## 6. 坐标约定

写端给的是**游戏视口内的归一化坐标，左上原点、y 向下**（UE5/Slate 习惯）。

读端转换到 macOS 屏幕坐标（左下原点、y 向上）只有一处：

```swift
// Sources/AuroraDrive/App/ESPOverlayWindow.swift → ESPOverlayGeometry.screenRect
flippedY = size.height - py - ph        // py = y * size.height
```

**为什么用归一化而不是像素/世界坐标**：

- 世界坐标 → 屏幕需要相机矩阵；写端能拿到，读端拿不到也不该懂；
- 像素坐标需要读端先告诉写端屏幕分辨率，多一次跨进程同步；
- 归一化后，读端用 `CGDisplayBounds(CGMainDisplayID())` 自己换算，彻底解耦。

**为什么必须用 CGDisplayBounds 而不是 NSScreen**：app 未激活 / 从 shell 启动时
`NSScreen.main` 会返回异常值（本项目已两次踩坑，见 `GameHUDWindow` 与
`AuroraDriveApp` 的注释）。

自检 C 组把翻转钉死：顶部（normY=0）必须贴屏幕顶边，底部贴底边，x 不翻转。

---

## 7. 浮层窗口（红线）

`ESPOverlayWindow` 复用 `GameHUDWindow` 的层级技巧，但**不能复用它的半透明黑底**：

| 属性 | GameHUDWindow | ESPOverlayWindow | 为什么 |
|---|---|---|---|
| `level` | `.screenSaver` | `.screenSaver` | 压过全屏游戏窗口 |
| `collectionBehavior` | 含 `.fullScreenAuxiliary` | 同 | 跟随游戏进入全屏 Space |
| `ignoresMouseEvents` | `true` | `true` | 绝不拦截游戏操作 |
| `isOpaque` | `false` | `false` | — |
| `backgroundColor` | 黑 28% | **`.clear`** | HUD 只占 168×46；本窗口是**整屏尺寸**，铺底色等于遮蔽屏幕 |
| 默认开启 | 是 | **否**（`AURORA_ESP_OVERLAY=1`） | 见下 |

**红线**：项目有过一次「layer=125 的全屏不透明黑窗盖住用户两块屏幕」的事故。
故本窗口必须同时满足 `isOpaque=false` + `backgroundColor=.clear` + `ignoresMouseEvents=true`
+ **默认关**，四条缺一不可。任何人改这里前先读 `ESPOverlayWindow.swift` 文件头。

**性能**：`.screenSaver` 层级的窗口会让 WindowServer 每个合成帧都重新叠加一次
（HUD 的 ABBA 实测：WindowServer 负载 50% → 79%）。故：

- 默认不创建（零开销）；
- 创建后刷新按 `AURORA_ESP_REFRESH_HZ` 限频（默认 30）；
- 数据未变化时不增加 `revision`，Canvas 不重绘（`ESPOverlayModel.update` 先比后写）。

---

## 8. 降级矩阵（没有后端时会发生什么）

| 情况 | 读端行为 | RL 行为 |
|---|---|---|
| `AURORA_ESP_OVERLAY` 未开（默认） | 不建窗口、不映射 shm | `externalCollision = nil` → 原推断 |
| 引擎进程（`--engine`） | 不建窗口（无 NSApp，建窗会崩） | 不适用 |
| 游戏未开 / Anomaly 未注入 | `attachIfNeeded` 失败（1s 退避重试），浮层不画 | `nil` → 原推断 |
| 通道版本/魔数不匹配 | 拒绝映射并记日志（不猜布局） | `nil` → 原推断 |
| 写端崩溃（shm 残留） | `seq` 停在奇数或数据过期 → 超过 `AURORA_ESP_STALE_S`（0.5s）清空 | `nil` → 原推断 |

**核心保证**：ESP 链路任何一环失败，AuroraDrive 都回到改动前的行为，不会卡死、
不会残留框、不会污染 RL 口径。

---

## 9. 开关

| 环境变量 | 默认 | 作用 |
|---|---|---|
| `AURORA_ESP_OVERLAY` | `0` | 浮层总开关（**默认关**：全屏尺寸窗口不默认建） |
| `AURORA_ESP_DIAG` | `0` | 通道诊断日志（连接/版本失配/丢弃原因） |
| `AURORA_ESP_STALE_S` | `0.5` | 数据新鲜度上限，超过清空浮层 |
| `AURORA_ESP_REFRESH_HZ` | `30` | 浮层刷新限频（0 = 每 tick 刷） |

---

## 10. 验证

```bash
# 全量构建
swift build

# ESP 链路自检（不需要游戏、不需要 Anomaly 注入）
AURORA_UI_LOCAL=1 ./.build/debug/AuroraDrive --esp-selftest

# 看开关是否登记进全表
AURORA_UI_LOCAL=1 ./.build/debug/AuroraDrive --flags-help | grep ESP
```

自检覆盖 4 组共 32 项：

| 组 | 内容 |
|---|---|
| A（3） | 布局自洽：字段不重叠、标签不越界、总大小 = 头 + 槽位×stride |
| B（15） | 写→读往返：包围盒逐字段、中文标签 UTF-8 边界截断、invalid 帧、count=0、坏实体丢弃、碰撞三态 |
| C（6） | 坐标：全屏框、顶/底贴边（y 翻转）、x 不翻转、过小框过滤 |
| D（8） | 降级：未映射返回 nil、revision 先比后写、开关默认关 |

**已知未覆盖**（需要真机/游戏）：实机全屏 Space 下的窗口可见性、真实 UE5 投影精度、
多显示器场景。

---

## 11. 写端（本轮已实现）

### 11.1 游戏内写端：`Anomaly/src/game/ue5/esp_writer.cpp`

插件形态（导出 `AnomalyPluginEntryV1`），数据流：

```
anomaly.nte.entities.frame()   → 当前帧世代号 + 完整性标记
anomaly.nte.entities.page()    → 分页实体快照（含 bounds_center / bounds_extent 世界坐标）
anomaly.ue5.ahud 的 draw 回调  → frame->project() 把 8 个角投影成屏幕像素
                               → 取包围盒 → 归一化 → 写共享内存
```

**为什么在 AHUD 的 draw 回调里采数据**：`page()` 与 `project()` 都只能在 UE 的
Game 线程域调用，而 draw 回调正由宿主在该域串行触发。这样投影用的相机矩阵
一定对应当前帧，不会出现「用上一帧相机矩阵投影这一帧实体」的错位。

**校验项**（缺一项就会画错）：
- 世代号非 0，且 `frame.flags` 含 `VALID`、不含 `PARTIAL`
- 每条实体 `handle.generation` 与帧世代一致
- 包围盒三个轴都是有限值且 extent ≥ 0
- 投影后的屏幕包围盒宽/高 ≥ 1px，且与视口有交集

**碰撞字段恒写 `unknown`**：本插件没有可靠的碰撞观测源（需要 hook UE 碰撞事件）。
写 `clear` 会让 AuroraDrive 的 RL 抑制掉它自己的「速度骤降」推断，反而丢掉信号。

### 11.2 投影返回值语义（实测踩坑）

`frame->project()` **返回 0 表示失败，非 0 表示成功**。初版写成「`!= 0` 就跳过」，
结果所有投影成功的角点都被丢掉、一个框都画不出来。这个 bug 由
`Probe/esp_writer_test.cpp` 抓到（17 项断言里 5 项失败），单靠编译发现不了。

### 11.3 写端逻辑的离线验证

`Probe/esp_writer_test.cpp` 直接 `#include` 写端源文件，伪造 AHUD 与实体服务
两个接口，驱动真实的 `OnAhudFrame`，再检查共享内存里出现的数据：

```bash
c++ -std=c++20 -O2 -I Anomaly/include -I Anomaly/src \
    -I Anomaly/build-macos/generated/sdk-build/include \
    -D ANOMALY_USE_CONFIGURED_VERSION=1 \
    Probe/esp_writer_test.cpp -o /tmp/esp_writer_test
/tmp/esp_writer_test          # 17 项断言
/tmp/esp_writer_test --keep   # 保留通道并持续刷新，供浮层端到端验证
```

覆盖：头部字段、归一化坐标（与手算逐项比对）、自车类别、无服务降级、
PARTIAL 快照拒绝发布。

---

## 12. 一个必须知道的 macOS 陷阱：`shm_open` 不能从 Swift 桥接

`Swift` 侧最初用 `@_silgen_name("shm_open")` 桥接，**能编译、能创建对象，但
创建出的共享内存权限恒为 `0o0`**，连创建者自己都打不开（EACCES）。原因：
`shm_open` 是可变参数函数，`mode_t` 在 Swift 里是 2 字节，而 C 的 varargs
按 int 提升 —— 位宽不匹配导致 mode 传成垃圾值。

实测对照：

| 创建方 | 读取方 | 结果 |
|---|---|---|
| C | C | OK |
| Swift（`@_silgen_name`） | C | EACCES |
| Swift（`@_silgen_name`） | Swift（同进程 O_RDONLY） | EACCES |

修复：新增 `Sources/ShmBridge`（一个 3 行的 C target）提供固定参数包装
`aurora_shm_open` / `aurora_shm_unlink`，Swift 调它。细节见
`Sources/ShmBridge/include/shm_bridge.h`。

> 注意：**读端不受影响**。读端只做 `O_RDONLY`，不创建对象，所以接真实
> 写端（C/C++ 创建）一直是正常的 —— 这个 bug 只在自检自己创建通道时暴露。

---

## 13. 尚未完成（交给后续）

1. **写端插件的 CMake 登记**：`Anomaly/src/game/ue5/esp_writer.cpp` 与
   `Anomaly/plugins/EspWriter/manifest.json` 已就绪并通过离线验证，但还没登记
   进 `CMakeLists.txt` 的 `anomaly_add_plugin` + `ANOMALY_BUILTIN_PLUGIN_TARGETS`
   （那属于插件宿主移植的写域，避免与本轮其他工作撞车）。登记后即可随
   Anomaly Runtime 一起加载。
2. **实机验证**：需要 UE 引擎初始化完成 + Anomaly Runtime 注入（`task-5`）。
   本轮受限于游戏实例反复重启、屏幕锁定，未能完成真机取数。
3. **多显示器**：当前读端始终用 `CGMainDisplayID()`。游戏跑到副屏时需要按
   游戏窗口所在屏选择 display。
4. **碰撞信号采集**：Anomaly 需要 hook 或轮询 UE5 的碰撞事件才能写 `hit`。
   在此之前写端应保持 `unknown`。