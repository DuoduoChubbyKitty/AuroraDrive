# macOS Port · Task Index

> **Every worker: read `00-SHARED-PREMISES.md` first, then your own task file.**
> Nothing else is required reading. Do not open `windows-h-tradeoffs.md` (55 KB) unless a task
> explicitly tells you to.

---

## 1. Number discipline (memorise this)

| Scope | Number | Meaning |
| --- | --- | --- |
| **A. Build-graph** | **0 missing sites** | `cmake/anomaly_macos.cmake`'s 92 sources currently have zero unresolved Win32 call sites |
| **B. Whole-repo** | **133 sites / 28 symbols** | Regex scan including files macOS does not compile |

Never quote one without its label. The 133 includes dormant files; see premises §1.

---

## 2. Tasks

| # | File | Symbols | Sites | Depends on | Batch |
| --- | --- | --- | --- | --- | --- |
| **W0** | `w0-base-types.md` | Win32 base types + constants | — | — | 1 (first) |
| **W1** | `w1-file-io.md` | `ReadFile` `WriteFile` `FlushFileBuffers` `GetFileSizeEx` `SetFilePointerEx` `SetEndOfFile` | 65 | **W0** | 1 |
| **W2** | `w2-thread-process-lock.md` | `CreateThread` `SetThreadPriority` `CreateProcessW` `TerminateProcess` `GetExitCodeProcess` `InitializeCriticalSection` `EnterCriticalSection` `LeaveCriticalSection` | 16 | **W0** | 1 |
| **W3** | `w3-misc-atomics.md` | `Interlocked*` `GetNativeSystemInfo` `CopyFileW` `GetTempPathW` `CreateDirectoryW` `LocalFree` `LoadLibraryW` | 20 | **W0** | 1 |
| **W4** | `w4-suspend-resume-agent.md` | `SuspendThread` `ResumeThread` + root agent | 8 | W2 (markers only) | 1 |
| **W5** | `w5-vtable-hook.md` | vtable hook wiring (no Win32 symbols) | — | — | 1 (parallel) |

**Total assigned: 65 + 16 + 20 + 8 = 109 real call sites.**

The raw regex produces **133 matches**, which breaks down as: 113 assigned + 11 dormant `Virtual*`
+ 7 `ue5_pak.cpp` Enter/Leave sites that use that file's own no-op + **2 false positives**
(`ue5_pak.cpp:85` and `:86` are the *definitions* of the no-op functions, not calls).

Real call sites: **131**. Assigned: **109**. Deliberately skipped: **22**
(11 dormant `Virtual*` + 7 `ue5_pak` own no-op + 4 plugin-side `CreateDirectoryW` which the
source document defers to batch 2).

---

## 3. Dependency graph

```
W0 (base types, creates section skeleton)
 ├── W1 (FILE IO section)
 ├── W2 (THREAD PROCESS LOCK section)
 └── W3 (MISC ATOMICS section)

W5 (vtable hook)  — independent, can start immediately

W4 (root agent)   — independent of W0's header work;
                    touches src/platform/macos/ and the Swift repo
```

**W1, W2, W3 must not start before W0 has created the section markers.** They edit the same file
and will collide otherwise.

---

## 4. Why W0 is first and blocks three others

`include/anomaly/win32_compat.hpp` is a single 1916-line header with **no companion `.cpp`** —
everything is `inline` in the header. Three tasks add functions to it. To keep them from
overwriting each other, W0 creates three empty marked regions; each later task fills only its own.

```
// SECTION: BASE TYPES            ← W0 fills
// SECTION: FILE IO               ← W1 fills
// SECTION: THREAD PROCESS LOCK   ← W2 fills
// SECTION: MISC ATOMICS          ← W3 fills
```

---

## 5. The one end-to-end check

```bash
cd "/Users/dupi/Desktop/自动驾驶系统/Anomaly"
./build-macos/anomaly_probe_selftest; echo "exit=$?"
```

Baseline measured 2026-11-27: **19 numbered groups** (1..19, with 16a–16f and 17a–17c as
sub-lines), `SELFTEST PASS`, `exit=0`, 32 output lines.

This is the only runnable verification that exists. **No task may leave it broken.** If you cannot
build, say so — never claim success.

---

## 6. Reporting

Write to `macos-port/results/<task>.md`:

```
## 1. What changed
<file> : <lines> : <summary>

## 2. Verification (raw output)
$ <command>
<actual output>

## 3. Not done / blocked
<what, why, what is needed>

## 4. Site reconciliation
Owned: N. Handled: N. Remaining: N. Why: ...
```

No "should work". No "probably fine". Paste output or write "unverified".

---

## 7. Out of scope for all tasks

| Not doing | Why |
| --- | --- |
| UI / render port | Anomaly is backend-only; AuroraDrive draws |
| Plugin registration (0 of 51 on macOS) | Separate workstream; 29 plugins cannot pass `Windows.h` yet |
| Real-game validation | Blocked on the game entering its world; user forbids simulated input |
| `reliable_storage.cpp` (5 sites) | Permanently dormant; macOS uses `reliable_storage_macos.cpp` |
| `nte_game_hook.cpp` (5 sites) | Hooks `NTEGame.exe`; no such process on macOS |
| `safe_zip.cpp` "ReadFile" | False positive — file-local `ifstream` helper |
| `VirtualAlloc`/`Free`/`Protect` bare names | Zero production call sites on macOS; `AllocateMemory`/`FreeMemory`/`ProtectMemory` already exist |
