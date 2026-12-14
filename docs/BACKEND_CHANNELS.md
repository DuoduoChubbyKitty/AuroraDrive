# 后端数据通道接入索引（AuroraDrive 前端入口文档）

> 面向：**外部前端智能体 / 前端开发者**（第一次接触本项目，未参与后端实现）
> 后端：Anomaly（macOS，注入游戏进程的原生 dylib）+ AuroraDrive（Swift，读端）
> 本文件最后核实：**2026-12-03 00:28 (Asia/Shanghai)**，全部结论来自当场实测，不是回忆

---

## 0. 先读这一段（决定你今天能干什么）

当前**只有一条通道是真实可用的**：

| 通道 | 现在能不能读 | 为什么 |
|---|---|---|
| `/aurora_equip_v1` | ✅ **能，立刻能** | 插件侧写端已热重载进游戏进程（gen14），本次实测读到 115 条 |
| `/aurora_ui_v1` | ❌ **不能** | 写端代码已编译进 Core，但**运行中的游戏进程加载的是旧 Core**，通道尚未创建 |
| `/aurora_esp_v1` | ❌ **不能** | 写端插件（EspWriter）未加载进游戏进程，通道未创建 |

> **这三条的差别不是「成熟度」，而是「部署状态」。** `/aurora_ui_v1` 的代码、协议、验收都是完成的，
> 只是那一份编译产物还没进到正在跑的游戏里。
>
> 如果你照着文档写 `/aurora_ui_v1` 读端却读不到数据，**不是你的代码错**，是通道不存在。
> 请先按本文 §4 的顺序干活。

---

## 1. 总表

| 通道名 | 用途 | 当前状态 | 规格文档 | 现有读取端 |
|---|---|---|---|---|
| `/aurora_equip_v1` | 装备库存快照（115 条，含属性/棋盘位/品质/等级） | **可用**（实测 EXISTS，count=115，心跳 0.2s） | `Anomaly/.local/equip-shm-interface.md`（1354 行） | `Sources/AuroraDrive/Core/EquipIpc.swift` → `EquipChannelReader.readSnapshot(now:)` |
| `/aurora_ui_v1` | 插件 UI 状态（窗口 / 控件 / 标签 / 当前值） | **代码就绪，未部署进游戏进程**（实测 NOT_YET / ENOENT） | `Anomaly/.local/ui-channel-spec.md`（653 行，含完整偏移表/伪代码/速查）+ `Anomaly/include/anomaly/ui_channel.h`（265 行） | 参考实现 `Anomaly/.local/ui_channel_reader.c`（272 行，纯 C，可直接翻写） |
| `/aurora_esp_v1` | ESP 实体数据（屏幕归一化包围盒 / 类别 / 颜色 / 碰撞三态） | **代码就绪，写端未加载**（实测 NOT_YET / ENOENT） | `Sources/AuroraDrive/Core/EspIpc.swift`（头部常量即事实源，712 行）+ `Anomaly/include/anomaly/esp_channel.h`（127 行） | `Sources/AuroraDrive/Core/EspIpc.swift` → `EspChannelReader.readFrame(now:)` |

**读取方式统一**：macOS POSIX 共享内存，`shm_open(name, O_RDONLY, 0)` + `mmap(PROT_READ)`。
三通道全部**只读**，前端**没有任何写权限**（也不该有）。

**为什么不写 `/dev/shm` 或 `/var/tmp`**：macOS 的 POSIX shm 对象**不出现在任何目录列表里**，
挂在进程的 PSXSHM 句柄上，只能按名字 `shm_open`。所以 `ls` 永远看不到它们，别用 `ls` 判断死活。

---

## 2. 每个通道一段

### 2.1 `/aurora_equip_v1` — 装备库存（**唯一当前可用**）

**提供什么**：游戏内装备/模块的完整库存快照。每条 512 字节，含：

- 身份：`uid_slot`/`uid_serial`、`item_key`（uint64）
- 文本：`name`、`suit`（套装名）、`shape`（形状标识）——均为「arena 偏移 + 长度」，UTF-8
- 分类：`item_type`、`kind`（core/module）、`quality`（游戏枚举下标）
- 等级：`level`/`max_level`/`breakthrough`/`experience`
- 棋盘：`board_row`/`board_column`/`board_slot`（1..5，0 = 未放置）、`shape_mask`（25 位）+ 锚点
- 属性：主属性 2 条、副属性 8 条（每条 24 字节：attr_id + 值 + 是否百分比）
- 归属：`owner_slot`/`owner_serial`（0 = 未穿戴）

**更新频率**：发布 **1 Hz**；心跳**每秒一次且与发布解耦**（发布失败也照写心跳）。
来源是游戏侧 `inventory-notify` 事件，会合并到下一个发布周期（一键换装可能触发几十条通知，不会写几十遍）。

**典型数据量**：整块映射 `2,101,248` 字节（头 4096 + 4096 槽 × 512）。
本次实测 `count=115`，有效载荷 `115 × 512 = 58,880` 字节。容量上限 4096 条。

**已知限制**：

- 单写者单读者模型；**读端不是线程安全的**，一个 `EquipChannelReader` 实例只能由一个所有者串行调用
- 判活两档：心跳超 **2s** → `STALE`（继续显示旧数据 + 标"已过期"）；超 **5s** → `WRITER_GONE`（清空）
- `generation` 变化（换角色 / 重进场景）意味着**整份快照作废重读**，不要逐条合并新旧数据
- 容量不足时写端截断并置 `TRUNCATED`，同时 `dropped_items` 给出丢弃数
- **`EquipChannelReader` 目前在 `Sources/AuroraDrive` 内没有任何调用点**——它是已实现、已验收的后端类型，但还没接到任何界面上。你要用就自己接。

**状态位（`flags`，偏移 20）**：`0x1 INVALID`（整份不可信）/ `0x2 READY`（就绪，count 才有意义）/
`0x4 TRUNCATED` / `0x8 STATS_PARTIAL` / `0x10 EMPTY`（确认空库存 ≠ 未就绪）。

**本次实测**：`flags=0x2`（READY）、`count=115`、`payload_bytes=58880`、`error_code=0`、`seq=2`（偶）、
心跳 age 两次采样分别为 `0.200s` / `0.282s`（均在 2s 阈值内，写端活跃）。

---

### 2.2 `/aurora_ui_v1` — 插件 UI 状态（**代码就绪，未部署**）

**提供什么**：Anomaly 在 macOS 上是纯后端，不画任何像素；但插件仍按 ABI 每帧调用
`begin_window` / `text` / `button` / `checkbox` / `slider` 等。这些调用被**原样记录**成
「有哪些窗口、每个窗口有哪些控件、控件当前是什么值」，写进共享内存。

**你读到的是数据，不是像素。** 你的任务是把它渲染成真界面。

**关键性质：你不需要认识任何插件。** 协议里只有「插件 ID + 窗口 + 控件类型 + 标签 + 值」，
没有 `ModelScale`/`WalletCollector` 这类专用字段。任何插件（包括明天才写的）只要按控件接口
描述界面，你的界面**不改一行代码**就能渲染。

**更新频率**：两处来源不一致，需注意——`ui-channel-spec.md` §8.2 写「约 **50Hz**」，
而 `cmake/anomaly_macos.cmake:908` 的构建注释写「按 **30Hz** 发布」。
对读端逻辑**没有影响**（读端是「每帧全量读 + seq 校验」，不依赖固定频率），
但如果你要做刷新率/性能预算，请按 **30–50Hz** 区间估计，并以后端实测为准。

**典型数据量**：`421,888` 字节 = 头 4096 + 控件区 2048×192（偏移 4096）+ 窗口区 64×384（偏移 397312）。
控件类型 1..12（Text / Button / Checkbox / SliderFloat / InputText / ColorEdit4 …），未知类型**必须跳过而不是崩**。

**为什么现在读不到（可核实的事实）**：

- 写端代码 `Anomaly/src/ui/ui_channel_writer_macos.cpp`、`headless_ui_channel_runtime.cpp` 确实存在并编入 `anomaly_core`（`cmake/anomaly_macos.cmake:1011` 链接 `anomaly_headless_ui_service`）
- 磁盘上的 `Anomaly/build-macos/bin/Anomaly/Anomaly.Core.dylib` 里已含 `"/aurora_ui_v1"` 字符串，构建于 **2026-12-03 00:09:49**
- 但游戏进程 **PID 49110 启动于 2026-12-01 21:53:40**，比 Core 产物早约 26 小时 → 进程内是**旧 Core 的旧映射**
- 实测 `shm_open("/aurora_ui_v1", O_RDONLY)` → `errno=2 ENOENT`

**结论**：通道要出现，必须**重编 Core 并重新注入游戏进程**。这一步尚未执行（属于后端部署动作，不在前端职责内）。

**已知限制（部署后依然存在）**：

- **第一阶段纯只读**。点击/拖动/输入**不会回传给插件**：写端对交互类函数一律返回"未交互"
  （`button` 返回 0、`checkbox` 返回 0、`slider` 返回 0）。请把按钮渲染成**只读态**（置灰）或点击时提示"当前版本仅支持查看"
- `window_index` 是**索引不是 ID**，窗口数组顺序**不稳定**。**按 `plugin_id` 分组**，不要按数组下标做长期映射
- 字符串是「偏移 + 长度」，**不是** NUL 结尾
- `display_name` 当前版本**恒为空字符串**，别指望它
- 头部偏移 100/104/108（`input_area_offset`/`input_area_bytes`/`input_protocol`）**恒为 0**，是第二阶段回传区预留位，第一阶段不要基于它们实现任何行为

---

### 2.3 `/aurora_esp_v1` — ESP 实体数据（**代码就绪，写端未加载**）

**提供什么**：自车视野内的实体列表（载具 / 行人 / 道具 / 自车 / 危险），每条含
**屏幕归一化包围盒**（左上原点 `[0,1]`，可越界，读端自行裁）、RGBA 颜色、类别、标签、以及
**整帧碰撞三态**（unknown / 有碰撞 / 无碰撞）。

**更新频率**：写端每帧发布；消费侧（浮层绘制 + RL 碰撞信号）按 30 Hz 主循环读取。

**典型数据量**：`4096 + 256 × 64 = 20,480` 字节（头 4096 + 256 槽 × 64 B）。一次写满 < 20KB。

**为什么现在读不到**：

- 写端插件 `EspWriter` 有构建产物（`build-macos/bin/Anomaly/plugins/EspWriter/plugin.dylib`），但**本次实测未出现在 PID 49110 的已加载 dylib 列表里**（进程内与本项目相关的只有 `bootstrap.dylib`（注入器）+ `Anomaly.Core.dylib` + `anomaly.equipment-manager/14/plugin.dylib`）
- 实测 `shm_open("/aurora_esp_v1", O_RDONLY)` → `errno=2 ENOENT`

**已知限制**：

- 坐标是**游戏视口内归一化坐标**（原点左上、y 向下，UE5/Slate 习惯），与 macOS 屏幕坐标（原点左下、y 向上）相反，转换只有一行但**必须做**
- 不要用 `NSScreen.main` 取屏幕几何（进程未激活时会给出异常值，项目里已踩过两次），用 `CGDisplayBounds(CGMainDisplayID())`
- **ESP 读端当前不消费 `heartbeat` 做判活**：`EspIpc.swift` 里 `offHeartbeat` 只出现在布局常量、字段布局表和写方法参数中，`readFrame` 只用 `seq` 奇偶 + `stride` 校验。所以 ESP 的"写端已死"目前无法靠心跳发现——这是已知缺口，不是你能在前端补的
- 同一通道有两个写端历史上都写过（`src/game/ue5/esp_writer.cpp` 与 `src/game/ue5/macos_memory_probe.cpp`），两者的时钟基准缺陷**均已修复**：本次 grep 确认两处都用 `mach_absolute_time()`（`macos_memory_probe.cpp:1436`、`esp_writer.cpp:86`），且都保留了跨基准自检

---

## 3. 能力边界

### 3.1 能读（等你接）

- 装备库存全字段（115 条 / 上限 4096）
- 插件 UI 树（窗口 + 控件 + 当前值），**部署后**
- ESP 实体帧 + 碰撞三态，**写端加载后**

### 3.2 不能写（永远不该由前端做）

- ❌ 不能写共享内存。三通道都是 `O_RDONLY` 语义，写会破坏 `seq` 协议并让真实读端读到撕裂帧
- ❌ 不能 `shm_unlink` / `ftruncate` / 改名。**自检/测试必须用独立通道名**（如 `/aurora_equip_selftest_v1`），
  用生产名跑一次 `destroy()` 会把运行中的真实通道删掉——表现为"界面突然没数据，重启写端才恢复"。这是实测踩过的真实事故
- ❌ 不能改 `enablement`、不能触发热重载、不能重启游戏或 Core

### 3.3 第二阶段才有（现在别做）

- **UI 交互回传**：点击/勾选/拖动/输入 → 插件。协议头已预留 `input_*` 三个字段（当前恒 0），
  届时协议 `version` 会 +1 并出配套说明书。设计难点是 ImGui 立即模式的同帧语义，跨进程需接受 1–2 帧（16–33ms）延迟
- **字体/纹理服务**（`anomaly.font` / `anomaly.texture`）：不做
- **游戏画面叠加层**（ESP 框 / overlay 图元）：不走 UI 通道，走 `/aurora_esp_v1`
- **真实可见渲染**：Anomaly 不画任何像素，画面**全部由前端负责**

---

## 4. 快速开始（建议按这个顺序，别跳）

### 第 1 步：先跑通装备通道（今天就能看到真数据）

1. 先读 `Anomaly/.local/equip-shm-interface.md` 的 **§0 一页纸结论 + §3.1 偏移表 + §4 记录结构**（约 15 分钟，不用通读 1354 行）
2. 用最小探针确认通道活着（只读，不影响生产）：
   ```bash
   # 只读探测，不创建、不写入
   cat > /tmp/probe.c <<'EOF'
   #include <stdio.h>
   #include <stdint.h>
   #include <fcntl.h>
   #include <unistd.h>
   #include <sys/mman.h>
   #include <sys/stat.h>
   int main(void){
     int fd = shm_open("/aurora_equip_v1", O_RDONLY, 0);
     if (fd < 0) { perror("shm_open"); return 1; }
     struct stat st; fstat(fd, &st);
     void *b = mmap(0, st.st_size, PROT_READ, MAP_SHARED, fd, 0);
     uint32_t *p = (uint32_t *)b;
     printf("size=%lld magic=0x%08X ver=%u count=%u flags=0x%X\n",
            (long long)st.st_size, p[0], p[1], p[6], p[5]);
     return 0;
   }
   EOF
   clang -O1 -o /tmp/probe /tmp/probe.c && /tmp/probe
   ```
   期望输出形如：`size=2113536 magic=0x41455150 ver=1 count=115 flags=0x2`
3. 再把 `Sources/AuroraDrive/Core/EquipIpc.swift` 当**参考实现**读一遍（1130 行，读 `EquipChannelLayout` + `readSnapshot` 即可），
   你会看到校验顺序：**尺寸 ≥ 所需 → 魔数 → 版本 → header_size → capacity → stride**，任何一项不匹配都拒绝映射
4. 然后写你自己的读端（Swift / Rust / TS 都行）

### 第 2 步：对着规格写 UI 读端，但**先别指望能读到数据**

- 读 `Anomaly/.local/ui-channel-spec.md`——这份文档**设计上就是给外部前端独立使用的**（653 行，从偏移表到伪代码到速查全有），
  目标是让你完全脱离实现代码也能写出读端。⚠️ 但请注意：它的「自包含性」目前正由另一路独立冷读测试（task-15）验证中，
  **尚未拿到正式结论**。如果你在只读该文档时发现某处必须去看 C 代码才能写对，请记下来并按 §6 反馈——那正是需要补的缺口。
- 想验证解析逻辑对不对，用参考读端 `Anomaly/.local/ui_channel_reader.c` 的做法：**用你自己的测试通道**
  （`/aurora_ui_demo` 或任何非生产名）造数据，不要碰 `/aurora_ui_v1`
- ⚠️ 真通道要等后端重编 Core 并重新注入游戏进程。**在那之前，`shm_open` 会一直返回 ENOENT，这是预期行为**

### 第 3 步：ESP 只做设计预留

- `Sources/AuroraDrive/Core/EspIpc.swift` 与 `Anomaly/include/anomaly/esp_channel.h` 是完整协议
- 但写端未加载，现在接只能对着文档写，无法联调

---

## 5. 已知陷阱清单（都是真踩过的，不是理论风险）

### 5.1 macOS shm 名字上限 **31 字节**

含前导 `/` 共 31 字符可用；**32 字符直接 `ENAMETOOLONG`**。本次实测：

```
len=31  errno=2  ENOENT          ← 可用于查找
len=32  errno=63 ENAMETOOLONG    ← 连查找都不让
```

命名前请数一遍。现有三通道都远低于上限（`/aurora_equip_v1` 16 字符、`/aurora_ui_v1` 13 字符、`/aurora_esp_v1` 14 字符），新增通道时别踩。

### 5.2 16 KiB 页对齐：`fstat` 尺寸**大于**声明尺寸，校验必须用 `>=`

macOS 按 16 KiB 页向上取整。本次实测：
`/aurora_equip_v1` 声明 `2,101,248`，`fstat` 报 **`2,113,536`（+12,288）**。

- ✅ `st.st_size >= 布局所需` → 通过
- ❌ `st.st_size == 布局所需` → **永远失败，你会以为通道坏了**

UI 通道同理：声明 `421,888`，`fstat` 会报 `425,984`。

### 5.3 heartbeat 必须用 `mach_absolute_time` / `CLOCK_UPTIME_RAW`，**绝不能用 `CLOCK_MONOTONIC`**

这是本项目出过的 **P0 级缺陷**。Darwin 的 `CLOCK_MONOTONIC` **把系统休眠计入**，
`mach_absolute_time()` **不计入**。本次实测（同一时刻三次采样）：

```
mach vs uptime_raw 差值 = 0.000000000 / -0.000000124 / -0.000000125   → PASS（同一基准）
mach vs monotonic  差值 = -2.419723 / -2.419725 / -2.419728           → FAIL
```

即 `CLOCK_MONOTONIC` 比 mach **快约 2.42 秒**。

该偏差**不是固定值，会随累计休眠增长**。项目内另有记录（`esp_writer.cpp:73` 注释，2026-12-02 两进程实测）
当时测得 **1.877220 秒**。两个数字都真实，只是取数时刻不同——所以任何代码里都**不要**把它当常数，
唯一正确的做法是统一用 mach / `CLOCK_UPTIME_RAW`，不要混基准。

后果：读端按 `now(mach) - heartbeat` 算 age 会得到**负数**，负数被当成"来自未来 = fresh"，
于是**判活永久失效**：游戏崩了前端还在显示旧数据。机器休眠越久越严重。

**读端怎么写对**：你只负责**读**，用 `mach_absolute_time() × timebase` 或 `CLOCK_UPTIME_RAW` 取 now；
不要在写端/测试端用 `CLOCK_MONOTONIC` 造心跳，否则你自己造的测试数据会被自己的读端判成"未来"。

### 5.4 seq 奇偶协议：读前偶数、读完再读**必须不变**

写端 `seq+1`（变奇）→ 写数据 → `seq+1`（变偶）。读端规则：

```
1. 读 seq_before；若为奇数 → 写端正写，丢弃本次
2. 读头部 + 记录
3. 再读 seq_after；若 seq_after != seq_before → 读的过程中被写，丢弃本次
4. 只有「偶数 + 前后一致」才采信
```

代价是多一次 load，收益是永远不会渲染半新半旧的数据（那种画面比不渲染更糟）。

### 5.5 字符串是「偏移 + 长度」，**不是** C 字符串

所有文本字段都是 `(off, len)` 指向记录内 arena 的 UTF-8 切片，**没有 NUL 结尾**。

- ❌ `strlen()` / `String(cString:)` → 读到垃圾或越界
- ✅ 严格按 `len` 截取；还要做 UTF-8 边界修复（截断可能落在多字节字符中间，参考 `EquipIpc.swift` 里"已做 UTF-8 边界修复"的实现）

### 5.6 UI 通道的 `window_index` 是**索引不是 ID**

窗口数组顺序**不稳定**，同一插件下次可能换位置。

- ❌ 用数组下标做长期映射 / 缓存 key
- ✅ **按窗口记录偏移 24 的 `plugin_id` 分组**
- ✅ 读取时仍要校验 `first + count <= control_count`，越界就跳过该窗口；`window_index >= window_count` 的控件记录直接丢弃

### 5.7 其它会咬人的点

- **对齐**：`UInt64`/`Double` 必须 8 字节对齐。Swift 的 `load(fromByteOffset:as:)` 在未对齐时是**运行时崩溃**而不是编译错误
- **自检通道名必须独立**：`destroy()` 会 `shm_unlink`。用生产名跑自检 = 删掉真实通道
- **`now` 由调用方传入**：现有读端 API 都是 `readSnapshot(now:)` / `readFrame(now:)`，不内部取时——这是为了让一个 tick 内的判活口径一致，别自己改成内部取时
- **重连退避**：写端可能比读端晚起或重启，`shm_open` 每秒试一次足够，别每帧试（白烧 syscall）

---

## 6. 遇到问题怎么反馈（升级路径）

前端**不要自己改后端**。按这个顺序：

1. **先自证环境**：贴出你的 `shm_open` 返回码（`ENOENT` = 通道不存在；`EACCES` = 权限/创建方 mode 问题）
   和 `fstat` 的 `st_size`。这两条能区分 80% 的"读不到"
2. **区分三类问题**：
   - **通道不存在** → 后端部署问题（如当前 `/aurora_ui_v1`），不是你的 bug
   - **通道存在但校验失败**（magic/version/stride 不匹配）→ 协议不一致，**后端问题**，请贴期望值 vs 实际值
   - **通道存在、校验通过、字段值不对** → 先对照规格 §3.1 偏移表自查对齐与长度，再报
3. **写到哪里**：在仓库 `Anomaly/.local/` 下新建 `frontend-issues-<日期>.md`（该目录已被 `.gitignore` 忽略，适合放临时沟通记录），
   一条问题一段，包含：通道名 / 你的期望 / 实际值 / 复现命令 / 你已排除的可能
4. **需要后端动的动作**（重编 Core、重新注入、热重载插件、改 enablement）：**明确列出请求，不要自己执行**。
   这些动作会打断正在运行的游戏进程（PID 49110），必须由后端统一安排

**响应口径**：协议类问题以 `Anomaly/.local/ui-channel-spec.md` 与 `Anomaly/.local/equip-shm-interface.md` 为准；
文档与实现冲突时**以实现+实测为准**，并把冲突记进上面那个 issues 文件，由后端修文档。

---

## 7. 本次核实记录（原始输出，可复现）

探针只做 `shm_open(O_RDONLY)` + `mmap(PROT_READ)`，不创建、不写入、不 unlink，未触碰游戏进程。

```
== 探针开始  now(mach)=610868.782114 ==

--- /aurora_equip_v1  (期望 magic=0x41455150, 声明大小=2101248) ---
[open] EXISTS  fd=3
[fstat] st_size=2113536  声明=2101248  差值=+12288  校验(>=)=通过  校验(==)=失败
[hdr] magic=0x41455150 OK | version=1 | header_size=4096 | capacity=4096 | stride=512
[hdr] flags=0x2  count=115  writer_pid=49110
[seq] before=2 (偶/稳定)  heartbeat=610868.500008  age=0.282s
[equip] generation=1 payload_bytes=58880 (期望 count*stride=58880) error_code=0
[seq] after=2  一致→可采信

--- /aurora_ui_v1  (期望 magic=0x41554930, 声明大小=421888) ---
[open] NOT_YET  errno=2 (No such file or directory)

--- /aurora_esp_v1  (期望 magic=0x41455350, 声明大小=0) ---
[open] NOT_YET  errno=2 (No such file or directory)

== 探针结束 ==
```

补充核实：

| 项 | 结果 |
|---|---|
| 游戏进程 | `PID 49110` 存活，启动于 `Tue Dec 1 21:53:40 2026` |
| 进程内已加载 dylib | `Anomaly.Core.dylib`、`plugins/.cache/49110/packages/anomaly.equipment-manager/14/plugin.dylib`、`bootstrap.dylib` |
| 进程内是否加载 EspWriter | **否**（这解释了 `/aurora_esp_v1` 为何不存在） |
| 磁盘 Core 产物 | `Anomaly/build-macos/bin/Anomaly/Anomaly.Core.dylib`，mtime `Dec 3 00:09:49`，含 `"/aurora_ui_v1"` 字符串 |
| 规格文档 | `equip-shm-interface.md` 1354 行 / `ui-channel-spec.md` 653 行 / `ui_channel_reader.c` 272 行 —— 均在 `Anomaly/.local/` |
| 读取端代码 | `EquipIpc.swift`（1130 行，`readSnapshot` 在 803 行）、`EspIpc.swift`（712 行，`readFrame` 在 439 行） |
| shm 名字上限 | 31 字符 OK / 32 字符 `ENAMETOOLONG`(63) |
| 时钟基准 | mach vs `CLOCK_UPTIME_RAW` 差 < 1.3e-7s；mach vs `CLOCK_MONOTONIC` 差 **-2.42s** |

> 读取耗时：本轮未给出可信的微秒级数字（探针被编译器优化，测得 0µs 不可信；任务描述中的 71.6µs 在仓库内未找到出处，故不引用）。可复现口径见 `Anomaly/.local/shm-e2e/main.swift` 里已有的耗时打印逻辑。

---

## 8. 文档地图（按需深读）

| 想了解 | 去看 |
|---|---|
| 装备通道全量协议（含 C 头、伪代码、设计取舍） | `Anomaly/.local/equip-shm-interface.md` |
| UI 通道全量协议（面向外部前端编写，含偏移表/伪代码/速查；自包含性正由冷读测试验证中） | `Anomaly/.local/ui-channel-spec.md` |
| UI 通道协议头（编译期断言） | `Anomaly/include/anomaly/ui_channel.h` |
| UI 通道参考读端（纯 C） | `Anomaly/.local/ui_channel_reader.c` |
| ESP 通道协议与读端（常量即事实源） | `Sources/AuroraDrive/Core/EspIpc.swift` + `Anomaly/include/anomaly/esp_channel.h` |
| 装备通道读端实现（Swift，含全部校验与错误码） | `Sources/AuroraDrive/Core/EquipIpc.swift` |
| shm 打开的正确姿势（避开 mode 0o0 / EACCES） | `Sources/ShmBridge/include/shm_bridge.h` |
| UI 通道为什么还没部署（macOS 移植全貌） | `Anomaly/.local/ui-macos-plan.md` |

---

## 9. 关于本文件的位置（为什么在 `docs/` 而不是 `.local/`）

`Anomaly/.local/` 已被 `Anomaly/.gitignore:11` 的 `/.local/` 规则忽略，**不入库**。
本文作为**入口索引**放在根仓库 `docs/`，因为它需要满足两个条件：

1. **能从 git 仓库直接拿到**（前端智能体可能在不同机器/工作区，`git clone` 后必须能读到入口文档）
2. **在仓库里最容易被第一次来的人找到**

代价是：本文引用的**规格原文仍在 `Anomaly/.local/`（不入库）**。这是一个既存事实，不是本文的选择。
若你从 git 取代码后发现规格文件缺失，请向**后端**索取该目录副本，或确认你与后端在同机同一工作区。
（如果你确实在同机作业，直接读 `Anomaly/.local/` 下的原文即可，权限通常没问题。）

---

*本文只描述后端已有能力与部署状态，不包含任何前端实现代码。所有"可用/不可用"结论均为 2026-12-03 00:28 实测，通道状态会随后端部署动作变化，请以最新实测为准。*
