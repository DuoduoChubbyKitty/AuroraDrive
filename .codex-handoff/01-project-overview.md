# TEXT 1 — PROJECT OVERVIEW (English)

## 1. AuroraDrive App Architecture

SwiftPM (swift-tools-version:6.2, macOS 26): executable `AuroraDrive` (sources: `Sources/AuroraDrive` + `Vendor/MetalGoose/Engine`, Swift 5 mode), `AuroraDriveShared`, `ShmBridge` (C shm_open wrapper), `OpenCVFlow` (C++ DIS optical flow), `AuroraDriveUserAgent`, `AuroraNextUI` (`Sources/NextUI`), `AuroraNextUIPreview`, `NextUIBridgeTests`.

Dual process: UI process probes `~/Library/Application Support/AuroraDrive/engine.sock`; absent → spawns itself with `--engine`. `main()` branches on args → `EngineMain.swift`. Commands/heartbeat: AF_UNIX socket; frames: shm.

SHM channels: `/aurora_frame_v1` frames (engine→UI); `/aurora_esp_v1` entity detections (`EspIpc.swift`); `/aurora_char_v1` on-field characters; `/aurora_ui_v1` generic UI primitives; `/aurora_equip_v1` equipment inventory; `/aurora_locate_v1` locate snapshot (UI writes, 15Hz heartbeat).

UI switch: `AuroraFlags.useNextUI` env `AURORA_NEXT_UI` (default true → NextUI `NXRootView`); `AURORA_NEXT_UI=0` → legacy `MissionConsole.swift` ContentView.

Key files: `AuroraDriveApp.swift` (13159 lines, `@Observable final class DriveState`), `EngineMain.swift`, `GameHUDWindow.swift`, `ESPOverlayWindow.swift`, `EspIpc.swift`.

`GameHUDWindow`: `PassThroughHUDWindow: NSPanel`, styleMask `[.borderless, .nonactivatingPanel]`, `level = .screenSaver`; survives app deactivation, overlays fullscreen-game Spaces (macOS 27.0.1).

## 2. Anomaly macOS Port

C++20 in-process runtime (plugin ABI v1); injected into target game process. CMake preset `macos-arm64`. Core target `anomaly_core` → `Anomaly.Core.dylib`.

Key sources: `src/runtime/` (core_main.cpp, RuntimeSession, ServiceGraph). `src/game/ue5/` (macos_memory_probe.cpp, esp_writer.cpp, symbol_resolver.cpp, ue5_nte_adapter.cpp). `src/platform/macos/` (platform_host_macos.cpp, memory_probe_runtime.cpp).

Plugins: `plugins/EquipmentManager/`, `plugins/EspWriter/`; loaded via `dlopen` (plugin_manager.cpp:5097).

Profiles: `profiles/nte/nte-mac-arm64.json` — per-symbol pattern+addend+macOS symbolAnchor, plus layout offsets; `nte-class-vtables.json` — vtable addresses. Core loads profile once at startup; changes require game restart.

Channels: `/aurora_esp_v1` (EspWriter or memory_probe_runtime); `/aurora_char_v1` + `/aurora_equip_v1` (EquipmentManager).

CPU budget guard: `backend_work_budget.hpp`; `platform_host_macos.cpp:135-143,222-236`: on `Exceeded() != Reason::None` → `StopMemoryProbeRuntime()` + `headless_ui::Stop()` — permanent, never restarted.

Runtime dir: `~/Library/Application Support/AuroraDrive/observation-runtime/bin/Anomaly/` (Core dylib, profiles, plugins, logs, state).

## 3. esp_tool & Symbol System

`esp_read.cpp`: sudo-privileged external reader (task_for_pid + mach_vm_read). Resolves UE globals via `--symbol-profile 1.6.1`: nm → vmaddr → RVA (vmaddr − 0x100000000). Legacy: ADRP+ADD byte-pattern scanning. Outputs normalized [0,1] JSON. `esp_publish.cpp`: JSON → `/aurora_esp_v1` shm (seqlock, mach-absolute-time heartbeat). `esp_projection.h`: world→screen-normalized (horizontal FOV). Profile: symbols (pattern+addend+symbolAnchor) + layout offsets (boundsOrigin=280, rootComponent=456, actors=160). Game binary: arm64, 579MB, ~2.4M symbols.

## 4. Upstream & Deploy

Upstream: AnomalyNTE/Anomaly at `/tmp/Anomaly-upstream`, commit ab53766; Windows-first. macOS port at `Anomaly/` diverged. Upstream-only files: `ue5_cooked_properties.cpp`, `ue5_cooked_schema.cpp`, `nte_mod_compatibility.cpp`, `platform/memory.cpp`, `pattern.cpp`, `module_memory_service.cpp`, `web_server.cpp`, `websocket_server.cpp`. Port-only: `macos_memory_probe.cpp`, `esp_writer.cpp`, `ue5_rtti.cpp`, `platform/macos/`, `inject_macos.cpp`.

Build (Core): `cmake --preset macos-arm64 && cmake --build --preset macos-arm64 --target anomaly_core` → `build-macos/bin/Anomaly/Anomaly.Core.dylib`. Deploy: manual copy to runtime dir. Launch: `AutoAttachCoordinator.swift` → `anomaly-attach` → Core dylib injection.
