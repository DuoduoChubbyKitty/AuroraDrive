# CODEX HANDOFF — ROUND 2 — TEXT 1: PROJECT OVERVIEW

## AuroraDrive — Simulation Telemetry Research Platform

### Package & Processes

SwiftPM package (Package.swift, swift-tools 6.2, macOS 26), 8 targets: executables `AuroraDrive`, `AuroraDriveUserAgent`, `AuroraNextUIPreview`; targets `AuroraDriveShared`, `ShmBridge` (C shim for variadic shm_open), `OpenCVFlow` (C++ DIS optical-flow, static OpenCV + Accelerate), `AuroraNextUI` (Sources/NextUI); test `NextUIBridgeTests`. AuroraDrive/NextUI compile in Swift 5 mode.

Dual-process: `@main AuroraDriveLauncher` routes `--engine` to `EngineMain.swift` — headless background engine (flock singleton, TCC checks, `engine.sock` UDS, 15Hz DriveState tick); UI process runs AppKit/SwiftUI. Both share `DriveState` (`final class`, AuroraDriveApp.swift:4584, ~13000 lines, `@Observable`).

### SHM Channels (6 POSIX)

- `/aurora_frame_v1` — BGRA double-buffered frames (EngineMain.swift:185, ~75MB)
- `/aurora_esp_v1` — entity detection boxes (EspIpc.swift, 4096B header + 256×64B entities = 20,480B, seq-generation tearing guard, mach-absolute-seconds heartbeat)
- `/aurora_char_v1` — on-field characters (EquipmentManager plugin → NextUI readers)
- `/aurora_ui_v1` — generic UI primitives (headless Anomaly → NextUI)
- `/aurora_equip_v1` — equipment inventory (EquipmentManager → NextUI)
- `/aurora_locate_v1` — locate snapshot (AuroraDriveApp writer 15Hz → LocateChannel.swift reader)

### UI

`AuroraFlags.useNextUI` (env `AURORA_NEXT_UI=1`, default true) → `NXRootView` (NextUI liquid-glass shell); `AURORA_NEXT_UI=0` → legacy `MissionConsole.swift` ContentView. HUD: `PassThroughHUDWindow: NSPanel` (GameHUDWindow.swift:39) — styleMask `[.borderless, .nonactivatingPanel]`, level `.screenSaver`, `canJoinAllSpaces + fullScreenAuxiliary` for macOS 27.0.1 fullscreen Space compatibility. ESP overlay throttled by `AuroraFlags.espRefreshHz` (env `AURORA_ESP_REFRESH_HZ`).

### Key Swift Files

- `AuroraDriveApp.swift` — DriveState (13k lines): tick loop, ESP refresh, HUD install, game HUD, ESP overlay, driving state machine
- `EngineMain.swift` — engine-mode entry: frame channel, DriveState closed loop
- `GameHUDWindow.swift` — PassThroughHUDWindow NSPanel, FPS text plate, ESP canvas hosting, Space-change self-healing
- `ESPOverlayWindow.swift` — ESP display lifecycle, runtime toggle (UserDefaults `aurora.esp.displayEnabled`), status snapshot, installEmbedded in HUD
- `EspIpc.swift` — EspChannelReader (shm_open, magic/version/stride validation, seq tearing guard, OSMemoryBarrier acquire fences), EspChannelWriter (selftest)
- `EspSelfTest.swift` — 32 assertions covering layout, write-read roundtrip, normalization, degradation
- `NextPanels.swift` — diagnostic panel with ESP toggle (espToggleBinding), NXPanelHooks bridge, NXESPStatusSnapshot

### Anomaly macOS Port

C++20 in-process runtime injected into the UE5 NTE macOS client (game binary: arm64, 579MB, ~2.4M unstripped symbols). CMake preset `macos-arm64` (Ninja, RelWithDebInfo, CLT-clang pinned absolute path — Xcode/CLT mixing breaks std::string ABI).

Injection: `anomaly-launch` spawns game with `DYLD_INSERT_LIBRARIES` + `AURORA_AUTOSTART`; `anomaly-attach` waits for whitelisted PID (90s), loads via privilege agent → `bin/Anomaly/Anomaly.Core.dylib`. No DllMain — `__attribute__((constructor))` in core_main.cpp.

Sources:
- `src/runtime/` — RuntimeSession, dispatchers, ServiceGraph
- `src/game/ue5/` — macos_memory_probe.cpp (symbol resolution, entity enumeration, property reads, camera chain, ReadActivePawnAddress), esp_writer.cpp (entity projection → /aurora_esp_v1), ue5_rtti.cpp, process-event hooks
- `src/platform/macos/` — platform_host_macos.cpp (16ms game-thread pump), memory_probe_runtime.cpp (publish loop, active pawn filter), backend_work_budget.hpp (per-second recoverable pause), privilege_agent_client

Plugins: EspWriter (streams NTE entity bounds to /aurora_esp_v1), EquipmentManager (reads inventory via native RPCs, publishes /aurora_equip_v1 + /aurora_char_v1).

Profiles: `nte-mac-arm64.json` — arm64 byte-pattern signatures (GObjects, GWorld, FNamePool, GameTick, ProcessEvent, etc.) + layout offsets; `nte-class-vtables.json` — __ZTV vmaddrs (regenerated per client build). Loaded once at Core startup — changes require game restart.

CPU budget: lock-free per-second atomic window, 50ms thread-CPU limit, 500µs game-thread callback cap; trips pause until next second (recoverable, not permanent).

Active pawn filter: `ReadActivePawnAddress()` walks GWorld→GameInstance→LocalPlayers[0]→PlayerController→Pawn (with reflection fallbacks); entity scan only emits `kSelfVehicle` (category=4) for the actor matching active_pawn; falls back to all-candidates when unreadable.

### esp_tool

Two-process external reader (no injection): `esp_read` (sudo, task_for_pid + mach_vm_read_overwrite) resolves UE globals via `--symbol-profile 1.6.1` (nm→RVA, text_base = runtime Mach-O header matching main executable path) or legacy ADRP+ADD byte-pattern scan. Walks GWorld→PersistentLevel→Actors, reads FNamePool names, LWC double coordinates, camera POV. Projects to normalized [0,1] boxes (esp_projection.h, horizontal FOV). `esp_publish` (unprivileged) republishes JSON→shm. esp_protocol.h pins v1 layout with seqlock ordering (seq-odd→release fence→data→heartbeat→seq-even).

### Upstream & Deploy

Upstream: github.com/AnomalyNTE/Anomaly (mirror /tmp/Anomaly-upstream, ab53766, Windows-first). Port-only files: macos_memory_probe.cpp, esp_writer.cpp, ue5_rtti.cpp, platform/macos/, inject_macos.cpp. Upstream-only: ue5_cooked_properties.cpp, ue5_cooked_schema.cpp, nte_mod_compatibility.cpp, platform/memory.cpp, pattern.cpp.

Build: `cmake --preset macos-arm64 && cmake --build --preset macos-arm64 --target anomaly_core` → build-macos/bin/Anomaly/Anomaly.Core.dylib. SwiftPM: `swift build -c release --disable-sandbox --scratch-path .build/scratch`.

Deploy: manual copy to `~/Library/Application Support/AuroraDrive/observation-runtime/bin/Anomaly/` (Core dylib, profiles, plugins). Atomic cp+mv preserves pinned CDHash. GameProcessWatcher (2s scan) → AutoAttachCoordinator → anomaly-attach.

### 1.6.1 Adaptation History (3 rounds)

1. Structure sizes: HTEquipmentItem 224→248, HTCharacterItem 768→872, playerStateInventory 10072→10416, inventoryContainerMap 288→304
2. RPC parameter renames: Items→ItemPayload, ItemID→ItemId, InUniqueID→InUniqueId
3. HTGameData field offsets: 8 fields shifted (gameDataItemTable 728→736, characterTable 9224→10008, etc.)

Live verified: party=4 records, equipment=115 items, ESP advancing.
