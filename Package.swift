// swift-tools-version:6.2
import PackageDescription

/// OpenCV DIS 光流桥接（Vendor/OpenCVFlow）。
///
/// 为什么要有这个 C++ target：
///   Swift 不能直接 `import` C++。OpenCV 是 C++ API，所以用一层薄 C 桥
///   （flow_bridge.cpp）把 `cv::DISOpticalFlow` 包成纯 C 函数，
///   主 target 只依赖桥的头文件，不暴露 C++ 复杂度。
///
/// 为什么用 OpenCV 而不是 Apple 官方（见 Vendor/OpenCVFlow/README.md）：
///   用户红线「光流 ≤5ms」。本机 640×640 同批实测 ——
///     Apple VTOpticalFlow 10.28ms ✗ / Vision 27.43ms ✗ / OpenCV DIS 1.91ms ✓
///   官方硬件路径慢 5～14 倍，所以选 OpenCV。
///
/// ⚠️ 路径必须用绝对路径：`-L` 用相对路径时，SwiftPM 在 link 阶段
///    是按**构建产物目录**解析的，会找不到库（实测报 "library not found"）。
/// ⚠️ 静态库必须是实体文件，不能是符号链接嵌套（实测嵌套链接同样失败）。
///
/// 取包根的方式：SwiftPM 的 manifest 跑在受限沙盒里，**没有 Foundation**
/// （用 `replacingOccurrences` 会报 "value of type 'String' has no member"）。
/// `#filePath` 在 manifest 里展开成 Package.swift 的绝对路径，用纯标准库
/// 的字符串 API 切掉文件名即可。
let packageRoot: String = {
    let manifestPath = "\(#filePath)"
    guard let slash = manifestPath.lastIndex(of: "/") else { return "." }
    return String(manifestPath[manifestPath.startIndex..<slash])
}()
let openCVFlowRoot = "\(packageRoot)/Vendor/opencv"

/// 静态链接 OpenCV 需要补三组依赖，缺一个就一片 undefined symbol：
///   ① 第三方 HAL（tegra_hal/kleidicv/ittnotify/zlib）→ 否则 carotene_o4t::* 未定义
///   ② Accelerate 框架（LAPACK/BLAS）→ 否则 _cblas_sgemm$NEWLAPACK$ILP64 未定义
///   ③ libc++（由 SwiftPM 的 C++ target 自动带上）
let openCVStaticLibraries = [
    "opencv_core",      // 5.02 MB
    "opencv_imgproc",   // 8.05 MB
    "opencv_geometry",  // 2.65 MB
    "opencv_flann",     // 0.79 MB
    "opencv_video",     // 0.67 MB ← DIS 光流在这
    "tegra_hal",        // ARM SIMD HAL（必须链，否则 carotene 符号缺失）
    "kleidicv_hal",
    "kleidicv",
    "kleidicv_thread",
    "ittnotify",
    "zlib"
]

let package = Package(
    name: "AuroraDrive",
    platforms: [.macOS(.v26)],
    dependencies: [],
    targets: [
        .target(
            name: "AuroraDriveShared",
            path: "Sources/AuroraDriveShared"
        ),
        // ── POSIX shm_open 的固定参数 C 桥（纯 C，只暴露两个函数）──
        //
        // 为什么必须新增这个 target（2026-11-27，实测驱动）：
        //   Swift 用 `@_silgen_name("shm_open")` 桥接是可编译的，但 **shm_open
        //   是可变参数函数**，mode_t 在 Swift 里是 UInt16，传参位宽与 C 的
        //   varargs 提升规则不符 → 创建出的共享内存对象权限恒为 0o0（fstat
        //   实测），连创建者自己都打不开（EACCES）。
        //   复现与证据：C 创建→C 读 OK；Swift 创建→C 读 EACCES。
        //   细节见 Sources/ShmBridge/include/shm_bridge.h 的头注释。
        // 这是「加了一个 target」而不是改动既有结构：既有 target 一律未动，
        // 只是新增一个 3 行的 C 包装供 AuroraDrive 依赖。
        .target(
            name: "ShmBridge",
            path: "Sources/ShmBridge",
            publicHeadersPath: "include"
        ),
        // ── OpenCV DIS 光流桥（纯 C++，暴露 C 接口）──
        .target(
            name: "OpenCVFlow",
            path: "Vendor/OpenCVFlow",
            publicHeadersPath: "include",
            cxxSettings: [
                .unsafeFlags(["-I", "\(openCVFlowRoot)/include"])
            ],
            linkerSettings: [
                .unsafeFlags(["-L", "\(openCVFlowRoot)/lib",
                              "-L", "\(openCVFlowRoot)/lib/3rdparty"])
            ] + openCVStaticLibraries.map { .linkedLibrary($0) }
              + [.linkedFramework("Accelerate")]
        ),
        .executableTarget(
            name: "AuroraDriveUserAgent",
            dependencies: ["AuroraDriveShared"],
            path: "Sources/AuroraDriveUserAgent"
        ),
        // ── 新 UI（液态玻璃）独立模块 ──────────────────────────────
        // 只负责界面：不接驾驶/定位/训练/Anomaly 等任何其他线。
        // 数据全部来自模块内 Mock，真实接线点以 `// WIRE:` 注释标注。
        // 独立 target + 独立预览可执行，主 target sources 白名单不含
        // Sources/NextUI，因此新 UI 不进入主工程编译、不影响现有界面。
        .target(
            name: "AuroraNextUI",
            path: "Sources/NextUI",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "AuroraNextUIPreview",
            dependencies: ["AuroraNextUI"],
            path: "Sources/NextUIPreview",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "AuroraDrive",
            dependencies: ["AuroraDriveShared", "OpenCVFlow", "ShmBridge", "AuroraNextUI"],
            path: ".",
            // ── 目录级白名单（2026-10-04 P5-A7）──
            // 原来这里是 62 条 exclude + 62 条逐文件 sources 的手工清单，
            // 每加一个文件都要改两处，漏一处就报 cannot find ... in scope
            // 或刷 "found N file(s) which are unhandled"。
            // 现在 sources 只列两个目录，exclude 只留「非源码但必须留在原地」的两个文件：
            //   ① Shaders.metal —— 运行时由 GooseEngine.swift:456 按路径加载，不参与编译
            //   ② CaptureEngine.swift.bak-* —— 历史备份，非源码（待人工清理）
            // ── 仓库根卫生清单（2026-10-04 P5-A7 机器生成）──
            // ⚠️ 本清单**不是**源码登记表 —— 源码登记在下面的 sources（目录级，自动纳入）。
            //    它只是告诉 SwiftPM「这些不是本 target 的输入」，避免 path="." 把整个仓库
            //    （含 .build/ 59 万个条目）当 unhandled 文件报出来。
            //    新增顶层目录/文件后请跑 `bash scripts/check-package-sources.sh` 校验完整性。
            // 2026-11-25 卫生清理：删 30 项磁盘上已不存在的死条目（.dsh-* 工作区残留、
            //    AuroraDriveUI.bak-* ×10、被整理掉的 desktop-out/ppt/AuroraDrive-项目介绍*
            //    等——.gitignore:151 记录了那次整理）；唯一保留的缺失项是 build
            //    （/build/ 在 gitignore，Python 构建工具随时可能重建，防御性保留）；
            //    新增 .upstream-fetch（上游地图数据抓取缓存，untracked，check-package-sources
            //    检出 [unhandled]）；去掉与主清单重复的 docs。删掉的条目若再现，
            //    check-package-sources 会再报 [unhandled]，届时按提示加回即可。
            exclude: [
                ".DS_Store",
                ".agent-teams",
                ".build",
                ".dsh-vision-router",
                ".git",
                ".gitignore",
                ".last-build.log",
                ".llm-key-notebook.md",
                ".run-deploy.log",
                ".swiftpm",
                ".trae",
                ".ui-shot.log",
                ".upstream-fetch",
                ".vscode",
                ".workbuddy",
                "AuroraDriveUI",
                "AuroraDriveUI.app",
                "MaaNTE",
                "NOTICE",
                "README.en.md",
                "README.md",
                "Resources",
                "__pycache__",
                "build",
                "checkpoints",
                "data",
                "default.metallib",
                "docs",
                "legacy",
                "models",
                "print",
                "recordings",
                "run.sh",
                "scripts",
                "src",
                "src_backup_cuda_20261115",
                "第三代自动驾驶模型训练",
                "codex-context-在线RL链路.md",
                "_v3_baseline_diag.py",
                "_v3_diag.log",
                "_v3_highspeed_diag.py",
                "_v3_hs.log",
                "_v3_label_stats.py",
                "_v3_speed_diag.py",
                ".review_brief_r1.md",
                ".review_brief_r2.md",
                ".review_brief_r3.md",
                ".review_brief_r4.md",
                ".review_brief_r5.md",
                ".review_brief_r6.md",
                "tools",
                "verify",
                "website",
                "Sources/AuroraDriveShared",
                "Sources/AuroraDriveUserAgent",
                "Vendor/OpenCVFlow",
                "Vendor/opencv",
                "Vendor/MetalGoose/AutoUpdater.swift",
                "Vendor/MetalGoose/CaptureSettings.swift",
                "Vendor/MetalGoose/ContentView.swift",
                "Vendor/MetalGoose/GlobalHotkeyManager.swift",
                "Vendor/MetalGoose/GooseEngine.swift",
                "Vendor/MetalGoose/LICENSE",
                "Vendor/MetalGoose/Localizable.xcstrings",
                "Vendor/MetalGoose/MGHUD.swift",
                "Vendor/MetalGoose/MetalGoose.entitlements",
                "Vendor/MetalGoose/MetalGooseApp.swift",
                "Vendor/MetalGoose/NOTICE.md",
                "Vendor/MetalGoose/OverlayWindowManager.swift",
                "Vendor/MetalGoose/README.md",
                "Vendor/MetalGoose/Shaders.metal",
                "Vendor/MetalGoose/WindowCaptureManager.swift",
                "Vendor/MetalGoose/Engine/Shaders.metal",
                "Sources/AuroraDrive/Capture/CaptureEngine.swift.bak-20260930",
                // 2026-10-18 清理：以下条目原未进 exclude，SwiftPM 会遍历它们并报
                // "found unhandled files" 警告（`scripts/check-package-sources.sh` 检出）。
                // .agents 是 DSH 技能目录、.backups 是本地备份，
                // 二者不参与编译，显式排除以避免每次构建刷警告。
                // （原第 3 项 docs 与主清单重复登记，2026-11-25 去重——主清单里已有。）
                ".agents",
                ".backups",
            ],
            // 目录级白名单：新增 .swift 自动纳入，不必再登记。
            sources: [
                "Sources/AuroraDrive",
                "Vendor/MetalGoose/Engine",
            ],
            // ⚠️ 必须保留（2026-10-04 事故记录）：
            //    文件头是 swift-tools-version:6.2，**不显式指定语言模式时默认就是
            //    Swift 6 严格并发模式**。本仓尚未迁移到 Swift 6 并发模型，
            //    去掉这个块会让全仓 56 个文件的 `static let shared` 全部报
            //    #MutableGlobalVariable / "main actor-isolated default value"，
            //    一次构建 500+ error、全队构建红。
            //    我在 P5-A7 改目录白名单时曾用脚本替换 `sources:` 块，正则的
            //    收尾匹配误吞了本块 —— 恢复时请连注释一起保留。
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("NetworkExtension"),
                .linkedFramework("Network"),
                .linkedLibrary("pcap")
            ]
        ),
        // ── 桥接层最小验证（task-25 验收第 4 条）────────────────────
        // 【为什么必须是 testTarget】`DriveState` 是 internal 类型，
        //   只有 `@testable import` 的测试 target 能看见它；主 target 又是
        //   executableTarget，不能被人依赖，所以"另起一个可执行程序"走不通。
        // 【为什么可以 @testable 依赖 executableTarget】SwiftPM 允许测试 target
        //   对可执行 target 做 @testable import（已验证）。
        .testTarget(
            name: "NextUIBridgeTests",
            dependencies: ["AuroraDrive", "AuroraNextUI"],
            path: "Tests/NextUIBridgeTests"
        )
    ]
)
