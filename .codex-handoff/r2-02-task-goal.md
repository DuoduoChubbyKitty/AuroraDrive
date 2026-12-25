# CODEX HANDOFF — ROUND 2 — TEXT 2: TASK GOAL

## Objectives

### 1. Network positioning regression

Network positioning (locate channel) stopped producing data again. Diagnose CoordinateCapture.swift / locate chain live state (recent logs, `/tmp/aurora_pcap.log`, LOCATE lines), find why it regressed, fix, verify. Previous fix (gameRunningProvider in CoordinateCapture.swift:921-936) allowed port learning without 30001 traffic — check if a new condition broke this.

### 2. ESP channel rate-limit to 5 Hz

Cap publish AND read to 5 Hz each (currently publisher ~120Hz capable, reader 30Hz default):
- Publisher: memory_probe_runtime.cpp kPublishInterval → 200ms
- Reader: AuroraFlags.swift espRefreshHz default 30 → 5
- Keep heartbeat semantics (0.75s stale / 1.25s gone windows still work with 200ms cadence)
- An esp-5hz teammate is implementing this; verify or complete their changes

### 3. ESP panel toggle user-verification

The ESP toggle in the diagnostics panel (espToggleBinding in NextPanels.swift) has not been user-tested. Verify it persists (UserDefaults `aurora.esp.displayEnabled`), takes effect immediately (setDisplayEnabled detaches/re-attaches), and does not snap back (Binding refresh fix in espToggleBinding.set).

### 4. Collective deep performance optimization (memory-read region)

Profile the entire memory-read chain end-to-end and optimize: macos_memory_probe.cpp scan, memory_probe_runtime.cpp publish loop, platform_host_macos.cpp 16ms pump + plugin_mutex hold, EquipmentManager table reads (game_bridge.cpp), esp_writer projection, esp_tool external scan (esp_read.cpp 8MiB chunk scan + per-actor reflection), EspIpc reader, Canvas redraw. Historical hot spots to re-measure: duplicate IsMappedRange syscalls (macos_memory_probe.cpp:95-100 vs memory.cpp:52,159-192), per-frame bucket/map/string allocations (memory_probe_runtime.cpp:551,583-586,725-728), 432,685-item/9.90MiB-per-frame scan, EquipmentManager 2,101,248B channel + 250/200ms heartbeat, class/world-location cache staleness. Produce a ranked list (measured numbers), implement the top items, re-verify.

## Constraints

All changes uncommitted (git dirty). Preserve existing uncommitted files. No git commit. No game-file modification. No fullscreen overlays. Sudo available for memory reads. Optimization must not change channel semantics/protocols/layout (except cadence); regression checklist: party=4 records, equipment=115 items, ESP advancing.

## Acceptance

- `/aurora_locate_v1` has data (positioning working in-game)
- ESP channel publishes at ≤5 Hz, reader polls at ≤5 Hz
- ESP toggle on/off works from diagnostics panel
- party=4, equipment=115, ESP advancing — no regression
- Performance: before/after numbers for each optimized stage
