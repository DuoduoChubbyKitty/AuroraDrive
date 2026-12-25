# TEXT 2 — TASK GOAL (English)

## Objective

Restore entity/character data production: `/aurora_char_v1` and `/aurora_esp_v1` shm channels are never created. Anomaly Core is running (runtimeState=running, profileState=ready, tickHookReady=true, ntePlayerPublished=true, 22/23 features available; only nte.player-teleport unavailable). AuroraDrive panels show no data.

## Evidence (runtime logs)

`<runtime>/logs/anomaly-runtime.jsonl` (17 occurrences):
- `pipe_prepare=failed code=50` — diagnostic pipe init failure; code origin unknown, grep source
- `game callback exceeded 0.5 ms; stopped ESP and headless UI export` — game tick callback timeout
- `CPU budget exceeded; stopped ESP and headless UI export` — permanent stop (`backend_work_budget.hpp`, `platform_host_macos.cpp:135-143,222-236`); never restarted
- `EquipmentManager: Get local controller failed (status 2): player object handle prerequisites are unavailable`

EquipmentManager: loaded per logs; diagnostics `plugins=[]` (stopped-state default).

## Upstream Diff (Windows at /tmp/Anomaly-upstream, ab53766)

Upstream-only: `ue5_cooked_properties.cpp`, `ue5_cooked_schema.cpp` (entity property pipeline), `nte_mod_compatibility.cpp`, `platform/memory.cpp`, `pattern.cpp`, `module_memory_service.cpp`. Port-only: `macos_memory_probe.cpp`, `esp_writer.cpp`, `ue5_rtti.cpp`. `sceneComponent.mobility`: upstream=244, our profile=435 (static derivation) — verify which is correct.

## Ruled Out

- Symbol addresses: 13/13 re-derived, profileHash matches, state=ready
- Layout offsets: boundsOrigin=280, boundsExtent=304, rootComponent=456, actors=160 — all unchanged in 1.6.1 (four independent code paths)
- Zero-bounds placeholder actor: fixed via validator tolerance in symbol_resolver.cpp
- Window z-order, process watcher, game path matching

## Investigation Priorities

1. CPU budget permanent stop → missing-channel root cause; consider recoverable budget, higher threshold, or upstream cooked_properties approach
2. `pipe_prepare=failed code=50` — find meaning in source
3. EquipmentManager "player object handle prerequisites" — trace dependency chain
4. Upstream `ue5_cooked_properties.cpp` vs `macos_memory_probe.cpp`

## Constraints

All changes uncommitted (git dirty) — preserve, do not commit. Sudo available for memory reads. No fullscreen overlay experiments.

## Acceptance

`/var/tmp/aurora_char_v1` exists with data + AuroraDrive party panel displays characters.
