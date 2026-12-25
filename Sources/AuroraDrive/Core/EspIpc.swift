// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later

// ============================================================================
//  EspIpc.swift — ESP（游戏画面实时框框）跨进程通道
//
//  【为什么单独开一条通道，不复用 /aurora_frame_v1】
//  帧通道是「引擎 → UI」的**单向、定长、按页双缓冲**的大对象流（4096×2304×4
//  像素 + 检测区 + 掩码区，约 75MB）。ESP 数据的形状完全不同：
//    · 写端不是 AuroraDrive 引擎进程，而是**注入游戏进程内的 Anomaly Runtime**；
//    · 数据是「一小撮实体记录」，每帧数量可变（0~几十个），尺寸远小于一帧像素；
//    · 生命周期独立 —— 游戏没开 / Anomaly 没注入时，UI 侧必须能「没有通道」
//      地正常跑（RL 与 HUD 自动降级，见 AuroraFlags.espOverlay 的默认关）。
//  硬塞进帧通道会造成两个后果：① 帧通道的 version 语义被污染（协议升级要
//  同时考虑 ESP 兼容）；② Anomaly 进程得理解整条帧布局才能写自身那几个字段。
//  故独立 shm + 独立版本号，双边各自演进。
//
//  【布局原则：写端（C++）与读端（Swift）共用同一份常量表】
//  本文件是**唯一事实源**。C++ 侧 `include/anomaly/esp_channel.h` 逐字段镜像
//  这里，任何一处偏移变更都必须同步；两侧都有 `sizeof` / 偏移自检（见
//  `EspChannelLayout.selfCheck`，由 `--esp-selftest` 驱动）。
//
//  【坐标约定（最容易错的地方）】
//  写端（UE5）给的是「游戏视口内的归一化坐标」[0,1]，原点左上：
//    · x 向右、y 向下 —— 这是 UE5/Slate 的习惯，与 macOS 相反；
//    · 用**归一化**而不是像素，是因为写端拿不到 macOS 屏幕的像素几何，
//      而 UI 侧（本文件）能用 CGDisplayBounds 拿到真实全屏尺寸。
//  转换到 macOS 屏幕坐标（原点左下、y 向上）只有一行：
//      screenY = displayRect.maxY - vpRect.minY - (normY + normH) * vpRect.height
//  ⚠️ 不能直接用 NSScreen.main：本进程可能未激活（从 shell 启动时
//     NSScreen.main 会给出异常值，项目里已两次踩过，见 GameHUDWindow 与
//     AuroraDriveApp 的注释），一律用 CGDisplayBounds(CGMainDisplayID())。
// ============================================================================

import Foundation
import Darwin
import enum AuroraNextUI.NXChannelTiming
// POSIX shm_open 的固定参数 C 桥（原因见 Sources/ShmBridge/include/shm_bridge.h：
// @_silgen_name 桥接可变参数函数会让创建出的 shm 权限变成 0o0 → EACCES）。
import ShmBridge

// ============================================================================
// MARK: - 通道布局（C++ 侧镜像）
// ============================================================================

/// ESP 共享内存的定长布局。
///
/// 为什么所有表都是**定长容量**而不是变长序列化：
/// 共享内存跨进程读写没有内存分配器，变长结构必须自己做 arena 管理；
/// 而定长「头 + 固定槽位数组」用 seq 世代号保证一致性，读端跳过撕裂帧即可，
/// 复杂度和出错面都小一个量级（帧通道同款做法，见 `EngineFrameShm`）。
enum EspChannelLayout {

    /// 共享内存名。与帧通道 `/aurora_frame_v1` 同目录、同前缀，便于 `ls /dev/shm` 排查。
    static let name = "/aurora_esp_v1"

    /// 自检专用通道名。
    ///
    /// 【为什么自检必须用另一个名字 —— 这是一个已实测踩到的真实缺陷】
    /// 自检的流程是 `writer.create()` → 读 → `writer.destroy()`，而这两个方法
    /// 内部都会 `shm_unlink`。如果它们用生产名，那么只要用户/开发者在
    /// **真实写端（Anomaly 或测试写端）正在运行**时跑一次 `--esp-selftest`，
    /// 就会把生产通道 unlink 掉：写端继续往一个已脱离名字的旧映射里写，
    /// 而读端 `shm_open` 报 ENOENT —— 表现为「浮层突然收不到数据，重启写端才恢复」。
    /// 2026-11-27 实测复现：只读探针刚通过，跑完一次默认自检后写端数据就"消失"了。
    ///
    /// 用独立名字后，自检与生产通道彻底隔离，两边可以同时跑。
    static let selfTestName = "/aurora_esp_selftest_v1"

    /// 通道协议版本。**任何字段/偏移变更都必须 +1**，并同步 C++ 侧。
    ///
    /// 为什么需要（与 `EngineClient.protocolVersion` 同因）：Anomaly Runtime 是
    /// 注入进游戏进程的常驻 dylib，游戏不重启它不会重载。UI 重编译后如果读到
    /// 旧布局，表现为「框位置全错 / 标签乱码」而不是报错 —— 静默错误最难查。
    /// 读端发现版本不匹配会直接拒绝并降级（不猜布局）。
    static let version: UInt32 = 1

    /// 头部魔数 `"AESP"`（big-endian 字节序下的 0x41455350）。
    /// 为什么要有魔数：shm 名字是全局的，撞名或被别的程序创建时，
    /// 靠它一眼区分「不是我的通道」而不是把垃圾当实体画满屏。
    static let magic: UInt32 = 0x4145_5350

    static let headerSize = 4096

    // ── 头部字段偏移 ──
    //
    // ⚠️ 对齐规则（Swift `load`/`storeBytes` 的硬要求）：
    //   UInt64 / Double 必须落在 **8 字节边界**，UInt32 落在 4 字节边界。
    //   违反不会得到警告，而是运行时 `Fatal error: load from misaligned raw pointer`
    //   —— 自检第一版就是在这里崩的（offSeq 原本放在 20，UInt64 未对齐）。
    //   改动任何偏移后，`selfCheck()` 会逐字段断言对齐，避免再犯。
    static let offMagic = 0            // UInt32
    static let offVersion = 4          // UInt32
    static let offHeaderSize = 8       // UInt32
    static let offCapacity = 12        // UInt32 本帧有效实体数上限（= 槽位数）
    static let offStride = 16          // UInt32 单个实体记录字节数
    static let offFlags = 20           // UInt32 见 EspChannelFlags
    static let offCount = 24           // UInt32 本帧实体数（≤ capacity）
    static let offWriterPid = 28       // UInt32 写端 PID（诊断用）
    // ↑ 以上 8 个 UInt32 正好占满 0~31，下面 8 字节字段从 32 开始天然对齐
    static let offSeq = 32             // UInt64 写入世代号（偶=稳定，奇=正在写）
    static let offHeartbeat = 40       // Double（占 40~47）写端最后一次心跳（mach 绝对秒）
    /// 本帧碰撞观测（三态）。见 `EspCollisionState`。
    ///
    /// 【为什么是整帧一个字段，而不是每条实体带个 isColliding】
    /// 碰撞是**自车**与环境的二元事件，不属于任何单个被观测实体；而且
    /// RL 的 reward 口径只需要「这一帧撞没撞」。做成实体属性会诱导调用方
    /// 去「数有几个 colliding 实体」，那是错的语义。
    ///
    /// 【为什么是三态而不是 Bool】
    /// 「没观测到」和「观测到没碰撞」在奖励上必须区分（见 FrameSignals
    /// 的 externalCollision 注释）：前者要回落到速度骤降推断，后者要抑制推断。
    /// 用 Bool 无法表达「未知」。
    static let offCollision = 48       // UInt32 见 EspCollisionState

    // ── 实体记录区 ──
    static let entitiesOffset = headerSize
    static let maxEntities = 256
    /// 单条记录的字节数。字段见 `offEnt*`。
    ///
    /// 16 字节对齐是刻意的：C++ 侧用 `memcpy` 写、Swift 侧用
    /// `loadUnaligned` 读，对齐后两边都可以退化成结构体整体拷贝，
    /// 也不至于因为某天加了个 Double 字段就出现未对齐访问。
    static let entityStride = 64

    // ── 单条实体记录内的字段偏移 ──
    /// 屏幕归一化包围盒（左上原点，[0,1]，可越界的会被读端裁掉）
    static let offEntX = 0             // Float
    static let offEntY = 4             // Float
    static let offEntW = 8             // Float
    static let offEntH = 12            // Float
    /// 颜色（RGBA，各 0~255）。写端给语义色，读端直接用，不做调色。
    static let offEntR = 16            // UInt8
    static let offEntG = 17            // UInt8
    static let offEntB = 18            // UInt8
    static let offEntA = 19            // UInt8
    /// 实体类别（0=未知 1=载具 2=行人 3=道具 4=自车 5=危险）。
    /// 读端用它决定线宽/是否画标签，不参与颜色计算（颜色由写端给）。
    static let offEntCategory = 20     // UInt8
    /// 标签长度（含末尾 NUL；0 = 无标签）
    static let offEntLabelLen = 21     // UInt8
    /// 标签文本，UTF-8，固定长度。超长截断（**按 UTF-8 字符边界**截，
    /// 不能按字节硬切，否则中文标签会破成半个字符 → 显示乱码）。
    static let offEntLabel = 24        // [CChar] × 40
    static let entLabelMaxBytes = 40

    /// 单条记录内标签结束位置（诊断自检用）
    static var entLabelEnd: Int { offEntLabel + entLabelMaxBytes }

    /// 整个映射区大小：头 + 全部槽位。约 4096 + 256×64 = 20KB，
    /// 一次写满也不过 20KB，30Hz 下 <600KB/s，可忽略。
    static var totalSize: Int { entitiesOffset + maxEntities * entityStride }

    /// 布局自检：返回 nil 表示通过，否则是人类可读的失配描述。
    ///
    /// 为什么要有：偏移是**手写常量**，C++ 侧是镜像实现。任何一侧改了
    /// 字段顺序，编译器不会报错 —— 只会画出一屏错位的框。这个自检让
    /// 「布局漂移」在 `--esp-selftest` 里立刻失败，而不是上线后靠眼睛发现。
    static func selfCheck() -> String? {
        guard offEntR + 4 == offEntCategory else {
            return "实体记录布局失配：RGBA 结束于 \(offEntR + 4)，但 category 在 \(offEntCategory)"
        }
        guard offEntLabel + entLabelMaxBytes <= entityStride else {
            return "标签越界：label 区结束 \(offEntLabel + entLabelMaxBytes) > stride \(entityStride)"
        }
        guard entitiesOffset == headerSize else {
            return "实体区未紧随头部：entitiesOffset=\(entitiesOffset) headerSize=\(headerSize)"
        }
        guard entitiesOffset + maxEntities * entityStride == totalSize else {
            return "总大小与槽位不符"
        }
        // 头部各字段必须落在 header 之内且满足对齐 —— 这才是真正的崩溃防线：
        // Swift 的 load/storeBytes 对未对齐访问是**运行时 fatalError**，不是编译错误。
        // 逐字段断言（类型, 偏移, 对齐）比"间距 < 4"这种粗检可靠得多。
        let headerFields: [(name: String, offset: Int, align: Int)] = [
            ("magic", offMagic, 4), ("version", offVersion, 4),
            ("headerSize", offHeaderSize, 4), ("capacity", offCapacity, 4),
            ("stride", offStride, 4), ("flags", offFlags, 4),
            ("count", offCount, 4), ("writerPid", offWriterPid, 4),
            ("seq", offSeq, 8), ("heartbeat", offHeartbeat, 8),
            ("collision", offCollision, 4),
        ]
        for f in headerFields {
            if f.offset % f.align != 0 {
                return "头部字段 \(f.name) 偏移 \(f.offset) 未按 \(f.align) 字节对齐"
            }
            if f.offset < 0 || f.offset + f.align > headerSize {
                return "头部字段 \(f.name) 越出 header（offset=\(f.offset)）"
            }
        }
        // 字段之间不得重叠：按偏移排序后，后一个的起点必须 ≥ 前一个的终点
        let sorted = headerFields.sorted { $0.offset < $1.offset }
        for i in 1..<sorted.count {
            let prev = sorted[i - 1]
            let prevEnd = prev.offset + prev.align
            if sorted[i].offset < prevEnd {
                return "头部字段 \(sorted[i].name)(\(sorted[i].offset)) 与 \(prev.name)(\(prev.offset)) 重叠"
            }
        }
        return nil
    }
}

/// 头部 flags 位定义。
enum EspChannelFlags {
    /// 写端认为本帧坐标不可信（游戏暂停 / 场景切换 / 反射未就绪）。
    /// 读端见到它应**清空**浮层，而不是继续画上一帧。
    static let invalid: UInt32 = 1 << 0
    /// 写端已连上 UE5 反射（即使 count=0 也说明通道健康）。
    static let reflectionReady: UInt32 = 1 << 1
}

/// 本帧碰撞观测（头部 `offCollision` 的三态取值）。
///
/// 与 `AuroraDrive` 的 `Bool?` 一一对应：
///   unknown → nil，clear → false，hit → true。
/// 为什么用 UInt32 而不是直接写一个「有值标志 + 值」两字段：三态本身就占一个
/// 字段的位宽，拆成两个只会多一处不一致的可能。
enum EspCollisionState: UInt32 {
    /// 写端没有可靠观测（反射就绪但碰撞信号未接 / 本帧读不到）
    case unknown = 0
    /// 明确观测到「本帧没撞」
    case clear = 1
    /// 明确观测到「本帧撞了」
    case hit = 2

    /// 转成 RL 侧的三态语义
    var observation: Bool? {
        switch self {
        case .unknown: return nil
        case .clear: return false
        case .hit: return true
        }
    }
}

// ============================================================================
// MARK: - 数据类型（Swift 侧视图）
// ============================================================================

/// 一条 ESP 实体（已转成**屏幕归一化坐标**，左上原点）。
///
/// 为什么这里不叫 Box3D、不带世界坐标：世界坐标 → 屏幕坐标的投影由写端
/// （Anomaly，能拿到相机矩阵）完成，读端**不应该**也不**不必要**理解 UE 的
/// 相机。跨界传递的契约越窄，两边越能独立演进。
struct EspEntity: Equatable, Sendable {
    /// 归一化包围盒（左上原点，[0,1]）
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    /// 颜色（0~1 分量）
    var red: Double
    var green: Double
    var blue: Double
    var alpha: Double
    var category: EspCategory
    /// 标签文本（可为空）
    var label: String

    init(x: Double, y: Double, width: Double, height: Double,
         red: Double, green: Double, blue: Double, alpha: Double = 1,
         category: EspCategory = .unknown, label: String = "") {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
        self.category = category
        self.label = label
    }
}

/// 实体类别。写端给语义，读端只用来决定线宽/标签，不参与配色。
enum EspCategory: UInt8, Sendable {
    case unknown = 0
    case vehicle = 1
    case pedestrian = 2
    case item = 3
    case selfVehicle = 4
    case hazard = 5
}

/// 一帧 ESP 数据（读端快照）。
struct EspFrame: Equatable, Sendable {
    var entities: [EspEntity]
    /// 写端 flag 位（见 `EspChannelFlags`）
    var flags: UInt32
    /// 本帧碰撞观测（三态）
    var collision: EspCollisionState
    /// 读到这份快照的时间（mach 绝对秒）。用于判活/超时淡出。
    var readAtUptime: Double
    var heartbeatStale = false

    /// 数据世代已冻结：通道活着（心跳新鲜）但写端超过 staleAfter 没有发布
    /// 新 seq。Anomaly 写端有独立心跳线程，发布停止（相机失败 continue /
    /// 空扫描 return 0 / 后端预算暂停）时 heartbeat 照常刷新、seq 不再前进
    /// —— 读端若只看心跳，会把最后一帧永远当健康帧复用，浮层就冻死在
    /// 初始位置。消费方见此标记应按「数据过期」降级。
    var generationStale = false

    /// 写端是否明确标记「本帧不可信」
    var isInvalid: Bool { flags & EspChannelFlags.invalid != 0 }
    /// 写端反射是否就绪
    var isReflectionReady: Bool { flags & EspChannelFlags.reflectionReady != 0 }
    /// 给 RL 用的碰撞三态（unknown → nil，让 RL 回落到速度骤降推断）
    var collisionObservation: Bool? { collision.observation }

    static let empty = EspFrame(entities: [], flags: 0, collision: .unknown, readAtUptime: 0)
}

// ============================================================================
// MARK: - 读端（AuroraDrive UI 进程）
// ============================================================================

/// ESP 通道读端：映射共享内存 → 每帧读出一份稳定快照。
///
/// 【为什么不做定时轮询/后台线程】
/// ESP 的消费有两个：① 浮层绘制（30Hz 主循环）；② RL 碰撞信号（每帧一次）。
/// 两者**都在主线程的 tick 里**，且共享内存读是纯内存拷贝（20KB 上限，
/// 亚微秒级），没有任何阻塞 IO。开后台线程只会引入一次跨线程投递和一份
/// 双缓冲，换来的是「又一处需要处理的生命周期」。帧通道之所以有独立队列，
/// 是因为它要等 SCK 抓屏；ESP 是纯读，不需要。
///
/// 【seq 撕裂保护】
/// 写端「seq 加一 → 写数据 → seq 再加一」；读端只在 seq 为偶数且前后两次
/// 读到相同值时接受这份数据。代价是读端多一次 loadUnaligned，收益是
/// 永远不会画出半新半旧的框（那种画面比不画还糟）。
@MainActor
final class EspChannelReader {

    private var base: UnsafeMutableRawPointer?
    private var mappedSize = 0
    private var lastRead: (writerPid: Int, seq: UInt64, heartbeat: Double, frame: EspFrame)?
    /// 当前数据世代（writerPid+seq）首次被完整解码的时刻。
    /// 世代年龄超过 staleAfter 即数据冻结（见 `EspFrame.generationStale`）。
    private var generationFirstSeenAt: Double = 0
    /// [esp-refresh-diag] 读帧失败原因打点限频时间戳（根因定位后删除）。
    private var diagNilAt: Double = 0

    /// 本读端订阅的通道名。默认**生产名**（产品行为不变）；
    /// 自检里需要读自检专用通道时显式传 `EspChannelLayout.selfTestName`。
    private let channelName: String

    init(channelName: String = EspChannelLayout.name) {
        self.channelName = channelName
    }

    private var lastOpenAttempt: Double = 0
    /// 是否已经尝试过打开（用于区分「从未尝试」与「上次尝试在 0 秒」）。
    ///
    /// 为什么需要这个额外布尔：`lastOpenAttempt` 用 0 作为初值时，
    /// 系统刚启动的 1 秒内 `now - lastOpenAttempt < retryInterval` 会成立，
    /// 首次打开被错误地退避掉。生产环境因为 UI 要初始化几秒才 tick，
    /// 碰不到；但自检里 `now` 可能就是 0.3 秒 —— 表现为「刚创建好的通道
    /// 读不到」，看起来像 shm 坏了，实际只是退避逻辑吃掉了第一次尝试。
    private var hasAttemptedOpen = false
    private var isAttached = false

    /// 重连退避（秒）。写端（游戏进程）可能比 UI 晚起来，也可能重启；
    /// 每帧都试 `shm_open` 会白白消耗 syscall —— 1 秒一次足够。
    private static let retryInterval: Double = 1.0

    /// 通道是否已映射成功
    var isOpen: Bool { isAttached }
    /// 诊断字符串（UI 面板/日志用）
    var debugState: String {
        guard isAttached else { return "未连接" }
        return "已映射 \(mappedSize / 1024)KB"
    }

    deinit {
        // deinit 是 nonisolated 上下文，不能调 @MainActor 方法。
        // 解映射只碰两个纯存值属性（指针 + 长度），没有任何 actor 状态访问，
        // 所以直接就地展开（不抽 nonisolated func —— 那会为了 deinit 单独
        // 暴露一个可被外部调用的非隔离入口，反而扩大不安全面）。
        if let b = base { munmap(b, mappedSize) }
    }

    /// 尝试打开通道（幂等、带退避）。返回是否已就绪。
    @discardableResult
    func attachIfNeeded(now: Double) -> Bool {
        if isAttached { return true }
        // 首次尝试无条件放行；之后才走 1 秒退避（见 hasAttemptedOpen 注释）
        if hasAttemptedOpen, now - lastOpenAttempt < Self.retryInterval { return false }
        lastOpenAttempt = now
        hasAttemptedOpen = true

        let fd = aurora_shm_open(channelName, O_RDONLY, 0)
        guard fd >= 0 else {
            // 不是错误：游戏没开 / Anomaly 没注入时这就是常态，静默等待。
            if AuroraFlags.espDiag {
                print("[ESP] 读端 open 失败 name=\(channelName) errno=\(errno)")
                fflush(stdout)
            }
            return false
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            espLog("fstat 失败 errno=\(errno)")
            return false
        }
        let size = Int(st.st_size)
        // 尺寸校验：**必须 ≥ 当前布局所需**，而不是精确相等。
        // 为什么不能要求精确相等：macOS 的 POSIX 共享内存对象按 16KB 页向上取整 ——
        // 期望 20480B 时 fstat 报的是 32768B（实测）。要求精确相等会让
        // 读端**永远连不上**（这正是自检第一版 B1 失败的根因）。
        // 真正的布局一致性由后面的 magic / version / stride 三项校验保证：
        // 它们才是「字段语义是否对齐」的判据，尺寸只防越界。
        guard size >= EspChannelLayout.totalSize else {
            espLog("尺寸不足：实际 \(size)B < 期望 \(EspChannelLayout.totalSize)B（旧版本/别人创建的通道？）")
            return false
        }
        guard let p = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0), p != MAP_FAILED else {
            espLog("mmap 失败 errno=\(errno)")
            return false
        }
        // 魔数校验：shm 名字全局共享，可能撞名/被别人创建
        let magic = p.load(fromByteOffset: EspChannelLayout.offMagic, as: UInt32.self)
        guard magic == EspChannelLayout.magic else {
            espLog("魔数不匹配：0x\(String(magic, radix: 16))（不是 ESP 通道，拒绝映射）")
            munmap(p, size)
            return false
        }
        let version = p.load(fromByteOffset: EspChannelLayout.offVersion, as: UInt32.self)
        guard version == EspChannelLayout.version else {
            espLog("协议版本不匹配：写端 v\(version) ≠ 读端 v\(EspChannelLayout.version)")
            munmap(p, size)
            return false
        }

        base = p
        mappedSize = size
        isAttached = true
        espLog("通道已连接（\(size / 1024)KB，协议 v\(version)）")
        return true
    }

    /// 解映射（写端重启 / 应用退出）。
    func detach() {
        if let b = base { munmap(b, mappedSize) }
        lastRead = nil
        generationFirstSeenAt = 0
        base = nil
        mappedSize = 0
        isAttached = false
    }

    /// 重置重连退避（开关重新打开时调用：下一拍立即尝试 attach）。
    func resetBackoff() {
        lastOpenAttempt = 0
        hasAttemptedOpen = false
    }

    /// 与最后一次稳定读取同代。诊断面板只重算年龄，不另外轮询共享内存。
    func channelDiagnostics(now: Double) -> (writerPid: Int, seq: UInt64, heartbeatAge: Double)? {
        guard let lastRead else { return nil }
        return (lastRead.writerPid, lastRead.seq, max(0, now - lastRead.heartbeat))
    }

    /// [esp-refresh-diag] 读帧失败原因（限频 0.5s；只进 stdout，理由同
    /// ESPOverlayWindow 的 diag 注释 —— run log 必须拿得到）。
    private func diagNil(_ reason: String, now: Double) {
        guard now - diagNilAt >= 0.5 else { return }
        diagNilAt = now
        print("[esp-refresh-diag] readFrame=nil reason=\(reason)")
        fflush(stdout)
    }

    /// 读一份稳定快照。未连接 / 撕裂 / 无效帧时返回 nil（调用方据此降级）。
    ///
    /// - Parameter now: 当前 mach 绝对秒（由调用方提供，避免每帧取时）。
    func readFrame(now: Double) -> EspFrame? {
        guard let base, isAttached else { return nil }

        // ① 撕裂保护：seq 必须为偶数，且读写前后一致
        // ② 心跳必须在 seq 稳定窗口**之内**读取：写端先写 heartbeat，最后才
        //    把 seq 恢复成偶数。若先读心跳再读 seq，可能拿到「上一帧的心跳 +
        //    这一帧的数据」；把 seq 检查放前面后，读前后 seq 一致同时保证
        //    heartbeat / flags / collision / 实体都属于同一帧。
        let seqBefore = base.load(fromByteOffset: EspChannelLayout.offSeq, as: UInt64.self)
        // ARM64 是弱内存序：读端也需要 acquire 屏障，否则 CPU 可把后面的数据
        // load 重排到 seq 检查之前。写端已在 seq 奇偶两侧加 release 屏障
        // （esp_protocol.h ChannelWriter.Publish）。极少成本、每帧一次。
        OSMemoryBarrier()
        guard seqBefore & 1 == 0 else {
            diagNil("seqOdd seq=\(seqBefore)", now: now)
            return nil
        }

        let heartbeat = base.load(fromByteOffset: EspChannelLayout.offHeartbeat, as: Double.self)
        let writerPid = Int(base.load(fromByteOffset: EspChannelLayout.offWriterPid, as: UInt32.self))
        let age = now - heartbeat
        func stable() -> Bool {
            OSMemoryBarrier()
            return base.load(fromByteOffset: EspChannelLayout.offSeq, as: UInt64.self) == seqBefore
        }
        if NXChannelTiming.isGone(age: age) {
            diagNil("gone age=\(String(format: "%.2f", age))", now: now)
            if stable() { detach() }
            return nil
        }
        let stale = age > NXChannelTiming.staleAfter
        // 世代年龄：同一 (writerPid, seq) 反复读出 = 数据冻结。写端的独立
        // 心跳线程可能在发布停止后仍刷新 heartbeat，所以心跳新鲜不能代表
        // 数据在流动；新世代（含写端重启、重连后首帧）从本拍重新计时。
        // 阈值复用 staleAfter（0.75s）：为 200ms 发布周期（5Hz 写端）的
        // 3.75 倍，慢生产者（如 esp_publish 工具 500ms 周期）不会被误杀。
        let sameGeneration = lastRead.map { $0.seq == seqBefore && $0.writerPid == writerPid } ?? false
        if !sameGeneration { generationFirstSeenAt = now }
        let generationStale = now - generationFirstSeenAt > NXChannelTiming.staleAfter
        // A slow producer can span several polls. Only reuse a fully committed generation.
        if let lastRead, lastRead.seq == seqBefore, lastRead.writerPid == writerPid,
           lastRead.heartbeat == heartbeat {
            guard stable() else {
                diagNil("tornFast seq=\(seqBefore)", now: now)
                return nil
            }
            var frame = lastRead.frame
            frame.readAtUptime = now
            frame.heartbeatStale = stale
            frame.generationStale = generationStale
            return frame
        }

        let flags = base.load(fromByteOffset: EspChannelLayout.offFlags, as: UInt32.self)
        let collisionRaw = base.load(fromByteOffset: EspChannelLayout.offCollision, as: UInt32.self)
        // 越界取值一律当 unknown：未知值不能猜成 clear（那会抑制推断、吞掉真碰撞）
        let collision = EspCollisionState(rawValue: collisionRaw) ?? .unknown
        // 写端明确说「本帧坐标不可信」→ 返回空实体，让浮层清空。
        // 为什么不是返回 nil：nil 的语义是「没读到/通道不通」，会让浮层保持
        // 上一帧；而这里要的是「读了，但这一帧什么都没有」。
        let entities: [EspEntity]
        if flags & EspChannelFlags.invalid != 0 {
            entities = []
        } else {
            guard let decoded = readEntities(base) else {
                diagNil("stride/decode nil", now: now)
                return nil
            }
            entities = decoded
        }
        guard stable() else {
            diagNil("torn seq=\(seqBefore)", now: now)
            return nil
        }
        let frame = EspFrame(entities: entities, flags: flags, collision: collision,
                             readAtUptime: now, heartbeatStale: stale,
                             generationStale: generationStale)
        lastRead = (writerPid, seqBefore, heartbeat, frame)
        return frame
    }

    private func readEntities(_ base: UnsafeMutableRawPointer) -> [EspEntity]? {
        let capacity = Int(base.load(fromByteOffset: EspChannelLayout.offCapacity, as: UInt32.self))
        let count = Int(base.load(fromByteOffset: EspChannelLayout.offCount, as: UInt32.self))
        // 越界防护：写端坏了不能让读端越界读（count 是外部输入）
        let safeCount = min(max(count, 0), min(capacity, EspChannelLayout.maxEntities))
        let stride = Int(base.load(fromByteOffset: EspChannelLayout.offStride, as: UInt32.self))
        // stride 必须与本地布局一致，否则字段会错位
        guard stride == EspChannelLayout.entityStride else {
            espLog("stride 不匹配：写端 \(stride) ≠ 读端 \(EspChannelLayout.entityStride)")
            return nil
        }

        var entities: [EspEntity] = []
        entities.reserveCapacity(safeCount)
        for i in 0..<safeCount {
            let o = EspChannelLayout.entitiesOffset + i * stride
            let x = Double(base.load(fromByteOffset: o + EspChannelLayout.offEntX, as: Float.self))
            let y = Double(base.load(fromByteOffset: o + EspChannelLayout.offEntY, as: Float.self))
            let w = Double(base.load(fromByteOffset: o + EspChannelLayout.offEntW, as: Float.self))
            let h = Double(base.load(fromByteOffset: o + EspChannelLayout.offEntH, as: Float.self))
            // 非有限值/负尺寸：写端算错了相机矩阵时会出现，直接丢弃该条
            // （画一个 NaN 框会让整条 Canvas 路径失效，比少画一个框严重）
            guard x.isFinite, y.isFinite, w.isFinite, h.isFinite, w > 0, h > 0 else { continue }

            let r = base.load(fromByteOffset: o + EspChannelLayout.offEntR, as: UInt8.self)
            let g = base.load(fromByteOffset: o + EspChannelLayout.offEntG, as: UInt8.self)
            let b = base.load(fromByteOffset: o + EspChannelLayout.offEntB, as: UInt8.self)
            let a = base.load(fromByteOffset: o + EspChannelLayout.offEntA, as: UInt8.self)
            let cat = EspCategory(rawValue: base.load(fromByteOffset: o + EspChannelLayout.offEntCategory,
                                                     as: UInt8.self)) ?? .unknown
            let labelLen = Int(base.load(fromByteOffset: o + EspChannelLayout.offEntLabelLen,
                                         as: UInt8.self))
            let labelBytes = min(labelLen, EspChannelLayout.entLabelMaxBytes)
            var label = ""
            if labelBytes > 0 {
                // 先拷到固定大小的临时缓冲，再验证 UTF-8；避免直接解析写端可改的字节。
                label = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: EspChannelLayout.entLabelMaxBytes) { buf in
                    let src = base.advanced(by: o + EspChannelLayout.offEntLabel)
                    UnsafeMutableRawPointer(buf.baseAddress!).copyMemory(from: src, byteCount: labelBytes)
                    return Self.truncateUTF8(UnsafeBufferPointer(start: buf.baseAddress, count: labelBytes))
                }
            }

            entities.append(EspEntity(x: x, y: y, width: w, height: h,
                                      red: Double(r) / 255, green: Double(g) / 255,
                                      blue: Double(b) / 255, alpha: Double(a) / 255,
                                      category: cat, label: label))
        }

        return entities
    }

    /// 把可能被截断的 UTF-8 字节序列修成合法字符串。
    ///
    /// 为什么需要：写端按 `entLabelMaxBytes` 截断时可能正好切在多字节字符中间。
    /// Swift 的 `String(decoding:as:)` 会把这些坏字节替换成 U+FFFD（�），
    /// 屏幕上就是「一坨问号」。这里从尾部逐字节回退到合法边界再解码。
    private static func truncateUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> String {
        // 去掉写端可能带上的 NUL 终止符
        var slice = bytes.prefix(bytes.firstIndex(of: 0) ?? bytes.count)
        // 最多回退 3 字节（UTF-8 单字符最长 4 字节）
        for _ in 0..<4 {
            if let s = String(validating: slice, as: UTF8.self) { return s }
            guard !slice.isEmpty else { return "" }
            slice.removeLast()
        }
        return ""
    }
}

// ============================================================================
// MARK: - 写端工具（供自检 / 未来 Anomaly 侧 C 镜像做对拍）
// ============================================================================

/// ESP 通道写端：**仅用于自检与本地回环验证**。
///
/// 生产写端是注入游戏进程的 Anomaly Runtime（C++），不在这里。之所以仍然
/// 用 Swift 实现一份完整写端：
///   ① `--esp-selftest` 需要在不启动游戏、不注入 Anomaly 的前提下验证
///      「写进去的数据能原样读出来」—— 否则整条链路只有真机才能验；
///   ② 它同时是 C++ 侧的**参考实现**，字段写入顺序、seq 协议、截断规则
///      都以本文件为准（C++ 侧照抄）。
@MainActor
final class EspChannelWriter {

    private var base: UnsafeMutableRawPointer?
    private var mappedSize = 0
    private var fd: Int32 = -1
    private var seq: UInt64 = 0

    /// 本写端操作的通道名。
    ///
    /// **默认用自检专用名**（`EspChannelLayout.selfTestName`），不是生产名 ——
    /// 因为 `create()`/`destroy()` 都会 `shm_unlink`，用生产名时会把正在跑的
    /// 真实写端通道删掉（2026-11-27 实测踩到，详见 `selfTestName` 的注释）。
    /// 需要刻意覆盖生产通道的场景（目前没有）才显式传 `.name`。
    private let channelName: String

    init(channelName: String = EspChannelLayout.selfTestName) {
        self.channelName = channelName
    }

    /// 创建/清空通道（自检用；生产环境由 Anomaly 侧创建）。
    ///
    /// 为什么 `shm_unlink` 再创建：与 `EngineFrameShm.init` 同因 —— 上次进程
    /// 异常退出会留下权限/尺寸异常的残留对象，直接 open 会失败。
    func create() -> Bool {
        guard base == nil else { return true }
        _ = aurora_shm_unlink(channelName)
        let f = aurora_shm_open(channelName, O_CREAT | O_RDWR, 0o600)
        guard f >= 0 else {
            espLog("写端 shm_open 失败 errno=\(errno)")
            return false
        }
        let size = EspChannelLayout.totalSize
        guard ftruncate(f, off_t(size)) == 0 else {
            espLog("写端 ftruncate 失败 errno=\(errno)")
            close(f)
            return false
        }
        guard let p = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_SHARED, f, 0),
              p != MAP_FAILED else {
            espLog("写端 mmap 失败 errno=\(errno)")
            close(f)
            return false
        }
        base = p
        mappedSize = size
        fd = f
        seq = 0

        // 头部常量（与 C++ 侧必须逐字节一致）
        p.storeBytes(of: EspChannelLayout.magic, toByteOffset: EspChannelLayout.offMagic, as: UInt32.self)
        p.storeBytes(of: EspChannelLayout.version, toByteOffset: EspChannelLayout.offVersion, as: UInt32.self)
        p.storeBytes(of: UInt32(EspChannelLayout.headerSize), toByteOffset: EspChannelLayout.offHeaderSize, as: UInt32.self)
        p.storeBytes(of: UInt32(EspChannelLayout.maxEntities), toByteOffset: EspChannelLayout.offCapacity, as: UInt32.self)
        p.storeBytes(of: UInt32(EspChannelLayout.entityStride), toByteOffset: EspChannelLayout.offStride, as: UInt32.self)
        p.storeBytes(of: UInt32(getpid()), toByteOffset: EspChannelLayout.offWriterPid, as: UInt32.self)
        p.storeBytes(of: UInt64(0), toByteOffset: EspChannelLayout.offSeq, as: UInt64.self)
        p.storeBytes(of: UInt32(0), toByteOffset: EspChannelLayout.offCount, as: UInt32.self)
        return true
    }

    func destroy() {
        if let b = base { munmap(b, mappedSize) }
        base = nil
        mappedSize = 0
        if fd >= 0 { close(fd); fd = -1 }
        _ = aurora_shm_unlink(channelName)
    }

    /// 发布一帧。seq 协议：奇=写入中，偶=稳定。
    ///
    /// - Parameters:
    ///   - entities: 本帧实体（已被写端投影成屏幕归一化坐标）
    ///   - flags: 见 `EspChannelFlags`。`invalid` 置位时实体一律不写。
    ///   - collision: 本帧碰撞三态。**默认 `.unknown`** —— 写端没接碰撞信号时
    ///     显式写 unknown，读端才会回落到速度骤降推断（而不是误报「没撞」）。
    ///   - heartbeat: 写端心跳（mach 绝对秒），读端据此判活。
    func publish(_ entities: [EspEntity], flags: UInt32,
                 collision: EspCollisionState = .unknown, heartbeat: Double) {
        guard let base else { return }
        seq &+= 1   // 变奇：写端开始写
        base.storeBytes(of: seq, toByteOffset: EspChannelLayout.offSeq, as: UInt64.self)

        base.storeBytes(of: flags, toByteOffset: EspChannelLayout.offFlags, as: UInt32.self)
        base.storeBytes(of: collision.rawValue, toByteOffset: EspChannelLayout.offCollision, as: UInt32.self)
        base.storeBytes(of: heartbeat, toByteOffset: EspChannelLayout.offHeartbeat, as: Double.self)

        let writable = flags & EspChannelFlags.invalid != 0
            ? 0
            : min(entities.count, EspChannelLayout.maxEntities)
        // 先清清爽爽地把 count 写小 —— 读端看到 count 之后再读区间，
        // 中间的槽位即使还是旧数据也不会被读到。
        base.storeBytes(of: UInt32(writable), toByteOffset: EspChannelLayout.offCount, as: UInt32.self)

        for i in 0..<writable {
            let e = entities[i]
            let o = EspChannelLayout.entitiesOffset + i * EspChannelLayout.entityStride
            base.storeBytes(of: Float(e.x), toByteOffset: o + EspChannelLayout.offEntX, as: Float.self)
            base.storeBytes(of: Float(e.y), toByteOffset: o + EspChannelLayout.offEntY, as: Float.self)
            base.storeBytes(of: Float(e.width), toByteOffset: o + EspChannelLayout.offEntW, as: Float.self)
            base.storeBytes(of: Float(e.height), toByteOffset: o + EspChannelLayout.offEntH, as: Float.self)
            base.storeBytes(of: UInt8((e.red * 255).rounded().clampedToByte),
                            toByteOffset: o + EspChannelLayout.offEntR, as: UInt8.self)
            base.storeBytes(of: UInt8((e.green * 255).rounded().clampedToByte),
                            toByteOffset: o + EspChannelLayout.offEntG, as: UInt8.self)
            base.storeBytes(of: UInt8((e.blue * 255).rounded().clampedToByte),
                            toByteOffset: o + EspChannelLayout.offEntB, as: UInt8.self)
            base.storeBytes(of: UInt8((e.alpha * 255).rounded().clampedToByte),
                            toByteOffset: o + EspChannelLayout.offEntA, as: UInt8.self)
            base.storeBytes(of: e.category.rawValue, toByteOffset: o + EspChannelLayout.offEntCategory, as: UInt8.self)

            // 标签：UTF-8 编码后按**字符边界**截断（不能按字节硬切）
            let labelBytes = Self.encodeLabel(e.label)
            base.storeBytes(of: UInt8(labelBytes.count), toByteOffset: o + EspChannelLayout.offEntLabelLen, as: UInt8.self)
            for (k, byte) in labelBytes.enumerated() {
                base.storeBytes(of: byte, toByteOffset: o + EspChannelLayout.offEntLabel + k, as: UInt8.self)
            }
        }

        seq &+= 1   // 变偶：稳定，读端可用
        base.storeBytes(of: seq, toByteOffset: EspChannelLayout.offSeq, as: UInt64.self)
    }

    /// 只刷心跳、不动 seq —— 模拟真实写端的独立心跳线程（Anomaly 侧
    /// esp_writer 的 HeartbeatLoop 按 esp_channel.h 契约每 100ms 无条件
    /// 刷新 heartbeat，数据世代由 `publish` 推进）。自检用它构造
    /// 「发布停止但通道活着」的数据冻结场景。
    func refreshHeartbeat(_ heartbeat: Double) {
        guard let base else { return }
        base.storeBytes(of: heartbeat, toByteOffset: EspChannelLayout.offHeartbeat, as: Double.self)
    }

    /// 把标签编码成「不超过 entLabelMaxBytes 的合法 UTF-8 字节序列」。
    ///
    /// 为什么不用 `String.prefix(n)`：那是按 Character（字素簇）截断，
    /// 一个 emoji 可能是 4 字节，截到 40 字节处仍需按字节边界回退。
    /// 这里统一在**字节**层面处理，与 C++ 侧行为逐字一致。
    static func encodeLabel(_ text: String) -> [UInt8] {
        var bytes = Array(text.utf8)
        guard bytes.count > EspChannelLayout.entLabelMaxBytes else { return bytes }
        bytes = Array(bytes.prefix(EspChannelLayout.entLabelMaxBytes))
        // 回退到 UTF-8 起始字节（0b10xxxxxx 是续接字节，不属于字符起点）
        while let last = bytes.last, last & 0xC0 == 0x80 {
            bytes.removeLast()
        }
        // 若最后一个是多字节字符的起始字节但续接被截断，也要去掉
        if let last = bytes.last, last & 0x80 != 0 {
            let need: Int
            switch last & 0xF0 {
            case 0xF0: need = 4
            case 0xE0: need = 3
            case 0xC0: need = 2
            default: need = 1
            }
            // 起始字节后面本应有 need-1 个续接字节，被截断即删掉这个起始字节
            if need > 1 { bytes.removeLast() }
        }
        return bytes
    }
}

// ============================================================================
// MARK: - 工具
// ============================================================================

private extension Double {
    /// 归一化到 0~255 的字节（NaN 归 0）
    var clampedToByte: Double {
        if !isFinite { return 0 }
        return Swift.min(Swift.max(self, 0), 255)
    }
}

/// ESP 通道日志（仅在诊断开关打开时输出，避免刷屏）。
func espLog(_ message: String) {
    guard AuroraFlags.espDiag else { return }
    print("[ESP] \(message)")
    fflush(stdout)
}
