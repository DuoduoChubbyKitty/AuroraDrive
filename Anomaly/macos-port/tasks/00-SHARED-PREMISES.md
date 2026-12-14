# macOS Port · Shared Premises (READ FIRST)

> Every worker must read this file before starting. It is the foundation all task docs build on.
> Source of truth for decisions: `macos-port/windows-h-tradeoffs.md` §13–§19 (user-approved, 2026-11-27).

---

## 0. What this project is

Anomaly is an upstream **Windows** UE5 framework (repo `AnomalyNTE/Anomaly`, HEAD `e020eae`).
It is being ported to **macOS arm64 as backend only**. AuroraDrive (a separate Swift app) draws
overlays; Anomaly only produces data. The two sides talk through a shared-memory channel
(`include/anomaly/esp_channel.h`, mirrored by `AuroraDrive/Core/EspIpc.swift`).

Working directory: `/Users/dupi/Desktop/自动驾驶系统/Anomaly`

---

## 1. THE NUMBER DISCIPLINE (most important rule on this page)

There are **two different numbers** in circulation. Never quote one without its scope label.

| Scope label | Number | Meaning |
| --- | --- | --- |
| **A. Build-graph scope** | **0 missing call sites** | The macOS build graph (`cmake/anomaly_macos.cmake`, 92 registered sources) currently has **zero** unresolved Win32 call sites. |
| **B. Whole-repo scope** | **133 sites / 28 symbols** | Regex scan over `src/ include/ plugins/ apps/ examples/`, excluding `src/ui/`, `src/render/`, comments stripped. Includes files the macOS graph does not compile. |

**Why A is 0 and B is 133:** the 133 count includes files that are not compiled on macOS.
Examples verified 2026-11-27:

- `src/services/reliable_storage.cpp` (5 sites) → macOS compiles `reliable_storage_macos.cpp`
  instead (`cmake/anomaly_macos.cmake:203`). The Windows file is **permanently dormant**.
- `src/launcher/hook/nte_game_hook.cpp` (5 sites) → file header says it hooks `NTEGame.exe`;
  macOS has no such process. **Not ported.**
- `src/repository/safe_zip.cpp:40` → defines its **own** `bool ReadFile(const path&, vector&)`
  with `ifstream`. Not Win32 `ReadFile(HANDLE,...)`. **False positive.**
- `src/ui/platform_host.cpp` → **not in the build graph** because macOS substitutes
  `src/platform/macos/platform_host_macos.cpp` (`cmake/anomaly_macos.cmake:605`). Note: it does
  contain a **real** `LoadLibraryW(L"dwmapi.dll")` call at `:359` — the earlier claim that it was
  "only a cmake comment" was wrong. The conclusion (not compiled on macOS) is right; the reason
  is file substitution, not absence of code.
- All 51 `plugins/*/plugin.cpp` → **not registered** in the macOS graph. Dormant until plugins
  are registered.

**Rule: if you write a number in a report, put the scope label next to it.**

---

## 2. Approved work policy (user decision, 2026-11-27)

> "One-shot write, but in two batches."

**Batch 1 — write now** (mechanical, no design risk, header-only, zero runtime risk even if the
file is not compiled today):
- T1 file I/O (65 sites)
- T2 thread / process / lock (decisions already fixed)
- T3-easy (atomics, sysinfo, copy, temp dir, and the "not supported" cases)

**Batch 2 — wait for integration** (depends on context that does not exist yet):
- T3-hard
- plugin-side symbols

Rationale from the user: *"Do not write code for files that are not compiled, but prepare shims
for files that are about to be registered."* The dividing line is T1/T2 vs T3.

**Three settled conclusions:**
1. `reliable_storage.cpp` → permanently dormant, do not count.
2. `nte_game_hook.cpp` → not ported at all.
3. 51 plugins → handled together with plugin registration, **cannot be done early** (29 of them
   cannot even get past `Windows.h` yet, so batch shims are meaningless).

---

## 3. Hard constraints (violating any one causes rework or worse)

1. **Stay inside your own file scope.** Your task doc lists exactly which files you own.
   If you believe a change outside it is required, report it — do not do it.
2. **No `git commit`, no `git add -A`.** Leave the tree dirty and buildable.
3. **No `.bak` files, no timestamped copies, no rollback scripts.** Repository `AGENTS.md`
   forbids them explicitly.
4. **No `git reset --hard`, no forced checkout.** The port layer is **31 untracked files** plus
   64 modified upstream files (2733 insertions). A reset destroys the entire port.
5. **Verify by running, not by reasoning.** `clang++ -fsyntax-only` or a real build. Never write
   "should compile".
6. **No network.** No `curl`, no `web_fetch`, no package installs. `third_party/` is already vendored.
7. **Never touch the game process.** No reading or writing game memory, no modifying game files,
   no saving to game saves. Game binary is reference-only.
8. **No `thread_local`.** Repository `AGENTS.md`: code linked into Core must not carry
   loader-managed static TLS. Use the existing `SetLastError`/`GetLastError` (pthread-key based).
9. **No over-defensive code.** Only validate contracts, known failure models, or reproducible
   problems. Do not stack retries/state machines/caches for hypothetical races.

---

## 4. Build and verify

The compiler and SDK are pinned by `CMakePresets.json:24-26` to CommandLineTools, so
`DEVELOPER_DIR` is mandatory:

```bash
cd "/Users/dupi/Desktop/自动驾驶系统/Anomaly"
export DEVELOPER_DIR=/Library/Developer/CommandLineTools

# Fast per-file syntax check (same flags the previous round used successfully)
/usr/bin/clang++ -std=c++20 -arch arm64 \
  -isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk \
  -mmacosx-version-min=14.0 -fsyntax-only \
  -I build-macos/generated/sdk-build/include \
  -I include -I src/platform/macos -I . \
  -I third_party/nlohmann/include \
  <file.cpp>

# Full build
cmake --build --preset macos-arm64
```

### Baseline artifacts (record before/after your change)

```
build-macos/bin/Anomaly/Anomaly.Core.dylib       5,871,616 B
build-macos/plugins/EspWriter/plugin.dylib          52,480 B
build-macos/anomaly_probe_selftest                 172,056 B
```

### The one end-to-end check that exists

```bash
cd "/Users/dupi/Desktop/自动驾驶系统/Anomaly"
./build-macos/anomaly_probe_selftest; echo "exit=$?"
```

Must print **19 numbered groups** (1..19, with 16a–16f and 17a–17c as sub-lines),
end with `SELFTEST PASS`, and exit `0`.

Measured baseline 2026-11-27: `lines: 32  PASS: 1  FAIL: 0  exit=0`.

**Nobody may leave this binary broken.** If you cannot build, say so; do not claim success.

---

## 5. Repository facts you need (so you do not have to dig)

| Fact | Value |
| --- | --- |
| git HEAD | `e020eae` (upstream — do not touch) |
| Working tree | 64 modified + 31 untracked (the 31 untracked files ARE the port layer) |
| macOS build graph | `cmake/anomaly_macos.cmake` (657 lines) — **not** the root `CMakeLists.txt` |
| Root `CMakeLists.txt` | Windows only. Never add macOS logic to it. |
| Core exports | exactly 4 symbols, whitelist at `cmake/anomaly_core_exports.txt` |
| Shared libs produced today | 2: `Anomaly.Core.dylib`, `plugins/EspWriter/plugin.dylib` |
| Plugins registered on macOS | **0 of 51** |
| `builtin-plugins/` | does not exist |

### 5.1 The compat header — read this before editing it

`include/anomaly/win32_compat.hpp` (1916 lines) is the single largest asset. Key mechanics:

- **Everything is `inline` in the header.** There is no companion `.cpp`. Follow this.
- `HANDLE` on macOS is an opaque `void*` pointing at a per-kind struct.
- `FileHandleState { int descriptor; std::wstring final_path; DWORD attributes; }` (`:1193`)
- `HandleReaper::KindOf(handle)` tells you whether a handle is `File` / `Event` / `Mutex` /
  `ChangeNotification` / `Unknown`. **Always check `KindOf` before casting.**
- **`FileDescriptorFromHandle(handle)`** (declared `:1475`, defined later at **global scope**)
  extracts the raw fd from a file handle. It already performs the `KindOf == File` check and
  returns `-1` for a non-file handle.

  > **Correction (2026-11-27, found by W1):** earlier drafts of this file said `DescriptorOf` at
  > `:1380`. **That function does not exist** — `grep -c 'DescriptorOf'` → 0. Use
  > `FileDescriptorFromHandle`.
  >
  > **Scope trap:** if you forward-declare this helper inside `namespace anomaly::win32_compat`
  > you get `-Wundefined-inline` and a function that is never defined. Plain `-fsyntax-only` will
  > "pass" that. Always compile your header checks with `-Wall -Wextra -Werror`.
- `SetLastError` / `GetLastError` use a pthread key, not `thread_local`. Reuse them.

### 5.2 Win32 base types that DO NOT EXIST yet (measured 2026-11-27)

`grep` count in `win32_compat.hpp` is **0** for every one of these:

```
LARGE_INTEGER          OVERLAPPED             CRITICAL_SECTION
SYSTEM_INFO            SYSTEMTIME             FILETIME
STARTUPINFOW           PROCESS_INFORMATION    SECURITY_ATTRIBUTES
LPTHREAD_START_ROUTINE BY_HANDLE_FILE_INFORMATION
FILE_BEGIN  FILE_CURRENT  FILE_END
THREAD_PRIORITY_HIGHEST  THREAD_PRIORITY_ERROR_RETURN
PROCESSOR_ARCHITECTURE_AMD64
```

Reality check on usage — they are not hypothetical:

| Type | Files using it in the repo |
| --- | --- |
| `LARGE_INTEGER` | 7 |
| `STARTUPINFOW` | 3 |
| `PROCESS_INFORMATION` | 3 |
| `FILE_BEGIN` | 3 |
| `CRITICAL_SECTION` | 2 (one is `ue5_pak.cpp`'s own local no-op, see §5.3) |
| `SYSTEM_INFO` | 1 |
| `OVERLAPPED` | 1 |
| `BY_HANDLE_FILE_INFORMATION` | 1 |
| `SECURITY_ATTRIBUTES` | 1 |

**So "add 28 functions" is wrong. It is "add a batch of types, then the functions."**
Type definitions are owned by the first worker who needs them, and must be added **once**.
Coordinate: if a type you need already exists when you start, use it.

### 5.3 The CRITICAL_SECTION landmine (this bit someone before)

`win32_compat.hpp` has **no** `CRITICAL_SECTION`. `src/game/ue5/ue5_pak.cpp:80` defines a
**global** `struct CRITICAL_SECTION` plus global no-op `EnterCriticalSection` /
`LeaveCriticalSection` in the empty namespace.

Consequences:
- If you add `CRITICAL_SECTION` to `win32_compat.hpp`, `ue5_pak.cpp` will have an ambiguous or
  conflicting definition. It compiles today because nothing else defines them.
- `ue5_pak.cpp` includes `win32_compat.hpp` (`:15`), so the moment the compat header defines
  `CRITICAL_SECTION`, the file's own global definition collides.

**User-approved decision (do not re-litigate):**
- The engine's internal lock inside `ue5_pak.cpp` **stays a no-op, forever**. Reason: it is
  initialised inside the game process, its real layout is unknown, and locking it by a guessed
  type could corrupt engine state. This is an existing production decision.
- **Our own** locks (e.g. `g_log_lock` in `nte_game_hook.cpp:151`) must be **real**
  `pthread_mutex_t`.

**If you are the worker owning `CRITICAL_SECTION`,** you must solve this by making the compat
version coexist with `ue5_pak.cpp`'s local one — the cleanest route is to put the compat
`CRITICAL_SECTION` behind a guard macro and have `ue5_pak.cpp` set it, or to rename
`ue5_pak.cpp`'s to a typedef. Report which approach you took and why. Do **not** silently delete
`ue5_pak.cpp`'s version.

---

## 6. Freeze rules (parallel work safety)

Multiple workers edit `win32_compat.hpp` concurrently. To avoid destroying each other:

1. Your task doc names the **section** of the header you own (by anchor comment or line range).
2. Add your block at the **end of your assigned section**, never reformat neighbouring code.
3. Never reorder, reindent, or "clean up" existing lines. A 1916-line file shared by 4+ workers
   cannot survive formatting passes.
4. Use `edit` (targeted literal replacement), not whole-file rewrites.
5. If your edit conflicts (the anchor text you expected is gone), **stop and report** — another
   worker got there first; do not guess.

---

## 7. Reporting format

Write to `macos-port/results/<your-name>.md`:

```
## 1. What changed
<file> : <line range> : <summary>

## 2. Verification (raw output, not paraphrase)
$ <command>
<actual output>

## 3. Not done / blocked
<what, why, what you need>

## 4. Site reconciliation
Owned: N sites. Handled: N. Remaining: N. Why: ...
```

Never write "should work" or "probably fine". Either paste output or state it is unverified.
