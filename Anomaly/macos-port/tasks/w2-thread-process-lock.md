# Task W2 — Thread / Process / Lock: 8 symbols, 16 call sites

Read `00-SHARED-PREMISES.md` first.

**You depend on Task W0** (base types + the `SECTION: THREAD PROCESS LOCK` marker).
If that marker is not in `win32_compat.hpp`, W0 is not done — stop and report.

---

## 1. Scope

Implement 8 Win32 APIs as **header-only `inline`** inside the `SECTION: THREAD PROCESS LOCK`
region of `include/anomaly/win32_compat.hpp`.

| Symbol | Sites | Decision (user-approved, do not re-litigate) |
| --- | --- | --- |
| `CreateThread` | 2 | real: `pthread_create` |
| `SetThreadPriority` | 2 | real: `pthread_setschedparam` |
| `CreateProcessW` | 4 | real: `posix_spawn` |
| `TerminateProcess` | 4 | real: `kill(SIGKILL)` — target is always our own child |
| `GetExitCodeProcess` | 1 | real: `waitpid` |
| `InitializeCriticalSection` | 1 | real: `pthread_mutex_t` |
| `EnterCriticalSection` | 1 | real lock for **our** lock only |
| `LeaveCriticalSection` | 1 | same |
| **Total real sites** | **16** | |

---

## 2. `CRITICAL_SECTION`: read this before writing a single line

Two completely different things share the name. **Do not unify them.**

### 2.1 OUR lock — must be real

`src/launcher/hook/nte_game_hook.cpp`:

```
:151  CRITICAL_SECTION g_log_lock;
:157  EnterCriticalSection(&g_log_lock)
:170  LeaveCriticalSection(&g_log_lock)
:549  InitializeCriticalSection(&g_log_lock)
```

This protects the log file from concurrent writers. It must be a real mutex.

W0 defines (in the `BASE TYPES` section) a compat `CRITICAL_SECTION` containing a
`pthread_mutex_t`. Your job is the three functions:

```cpp
inline void InitializeCriticalSection(CRITICAL_SECTION* cs) noexcept {
    if (cs == nullptr) return;
    ::pthread_mutex_init(&cs->native, nullptr);
    cs->initialised = true;
}

inline void EnterCriticalSection(CRITICAL_SECTION* cs) noexcept {
    if (cs != nullptr && cs->initialised) ::pthread_mutex_lock(&cs->native);
}

inline void LeaveCriticalSection(CRITICAL_SECTION* cs) noexcept {
    if (cs != nullptr && cs->initialised) ::pthread_mutex_unlock(&cs->native);
}
```

**Check W0's actual struct field names before using them.** Do not guess.

### 2.2 THE ENGINE lock — stays a no-op, forever

`src/game/ue5/ue5_pak.cpp:71-86` defines its **own** global `CRITICAL_SECTION` and no-op
`EnterCriticalSection` / `LeaveCriticalSection` (4 call sites: `:85, :86, :1056, :1074, :1530, :1535, :1541`).
Those `:1053-1074` and `:1530-1541` sites are the engine's internal locks.

**User-approved decision: never make these real.** Reason: the lock is created inside the game
process, its real layout is unknown, and locking it with a guessed type could corrupt engine
state. Leave `ue5_pak.cpp` alone entirely.

### 2.3 CORRECTION (2026-11-27): there is no collision — do not "fix" one

Earlier drafts of this doc (and of W0's) claimed a compat `CRITICAL_SECTION` would collide with
`ue5_pak.cpp`'s. **That was wrong, and W0 proved it by building both configurations.**

`ue5_pak.cpp:39` opens `namespace anomaly { namespace {` — its `CRITICAL_SECTION` at `:80` is
`anomaly::(anonymous)::CRITICAL_SECTION`, a *different scope* from the compat header's global one.
No redefinition occurs. Full build passes with `grep -c "error:" → 0`.

W0 nonetheless shipped a correct `#ifndef ANOMALY_ENGINE_CRITICAL_SECTION_LOCAL` guard around the
compat type. It is **latent, not active**: nothing defines that macro today and nothing needs to.

**Therefore: do not add `#define ANOMALY_ENGINE_CRITICAL_SECTION_LOCAL` to `ue5_pak.cpp`.** It is
unnecessary, and per the shared premises you must not edit that file anyway.

What still holds: the engine's lock behaviour stays a no-op inside `ue5_pak.cpp` (its own local
struct), and **your** `CRITICAL_SECTION` — the one in the compat header, used by
`nte_game_hook.cpp`'s `g_log_lock` — must be a real `pthread_mutex_t`.

---

## 3. Per-symbol implementation notes

### 3.1 `CreateThread` (2)

Signatures at the call sites:

```
src/launcher/hook/nte_game_hook.cpp:551
    static_cast<void>(HANDLE thread = CreateThread(nullptr, 0, HookThread, nullptr, 0, nullptr))
    — inside DllMain, starts a log thread

src/bootstrap/dwmapi/proxy_main.cpp:86
    — inside DllMain, starts a bootstrap thread
```

Windows signature:

```cpp
HANDLE CreateThread(LPSECURITY_ATTRIBUTES, SIZE_T stack_size,
    LPTHREAD_START_ROUTINE start, LPVOID parameter, DWORD flags, LPDWORD thread_id);
```

macOS: `pthread_create`. You need a heap-allocated trampoline that carries
`(start, parameter)` and calls `start(parameter)`, returning `DWORD`. Wrap it in a handle struct
registered with `HandleReaper` (kind `Event` is wrong — add a new kind if needed, or reuse an
existing one you verify).

**Critical detail:** both call sites are inside `DllMain`. On Windows the thread starts after
loader-lock release. On macOS/dyld, `pthread_create` from an initialiser is legal but the thread
may run before your dylib finishes initialising. Keep the trampoline minimal, and do not call
into other compat helpers before they are initialised. Document this in a comment.

### 3.2 `SetThreadPriority` (2)

```
src/launcher/manual_map.cpp:585  SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST)
src/launcher/manual_map.cpp:590  SetThreadPriority(GetCurrentThread(), previous_)
```

This is a RAII scoped priority raise. `GetCurrentThread()` must return the current thread handle.

**CORRECTION (2026-11-27, measured by W2, independently re-verified):**
An earlier draft of this section claimed macOS `SCHED_OTHER` "only allows modest ranges and may
return `EPERM`". **That is wrong.** Measured on this machine, unprivileged (euid 501):

```
before: policy=1 priority=31
sched min=15 max=47
SetThreadPriority(HIGHEST) rc=1 err=0      <- SUCCEEDS
after : policy=1 priority=47
```

So `manual_map.cpp:585` **does** get the boost, and the RAII restore returns exactly to 31.

Keep the honest failure path anyway (`FALSE` + `SetLastError(ERROR_ACCESS_DENIED)` if the OS ever
refuses) — it just is not taken on this platform/version.

`THREAD_PRIORITY_ERROR_RETURN` is used as the "no previous value" sentinel — W0 defines it.

### 3.3 `CreateProcessW` (4)

```
src/launcher/manual_map.cpp:2930
plugins/NteCombatTracker/src/plugin.cpp:1214
apps/launcher/main.cpp:1802
apps/launcher/main.cpp:4285   (passes CREATE_NO_WINDOW → ignore the flag)
```

`posix_spawn` is the right primitive: it handles fork+exec safely and takes file actions.
You must:
- translate `lpApplicationName` / `lpCommandLine` (UTF-16 → UTF-8)
- honour `lpProcessInformation->hProcess` (a handle wrapping pid_t), `dwProcessId`
- ignore `CREATE_NO_WINDOW` and other Windows-only creation flags
- set `STARTF_USESTDHANDLES` only if the call sites use it — check each one first

**Read all four call sites before implementing.** They may pass different combinations.

### 3.4 `TerminateProcess` (4)

```
src/launcher/manual_map.cpp:548, :3068
plugins/NteCombatTracker/src/overlay_app.cpp:2322
apps/launcher/main.cpp:4292
```

`kill(pid, SIGKILL)` then `waitpid(pid, ..., WNOHANG|WUNTRACED)` to reap. All four targets are
children this process spawned, so SIGKILL is correct and safe.

Return `TRUE` if the process ended (or was already gone), `FALSE` + error otherwise.

### 3.5 `GetExitCodeProcess` (1)

```
apps/launcher/main.cpp:4296   GetExitCodeProcess(process.hProcess, &exit_code)
```

`waitpid(pid, &status, 0)`; fill `*exit_code` with the same value Windows would report:
- normal exit → `WEXITSTATUS(status)`
- killed by signal → `128 + WTERMSIG(status)` (document this choice in a comment)

### 3.6 `GetThreadPriority` / `GetCurrentThread` (helpers, may already exist)

`manual_map.cpp:585` uses both. Check whether they already exist in `win32_compat.hpp`
(`grep -n 'GetThreadPriority\|GetCurrentThread'`). If missing, add them in your section — they are
part of the same scoped-priority mechanism. `GetCurrentThread()` should return
`pthread_self()` wrapped in whatever handle type the compat layer uses for threads.

---

## 4. All 16 real call sites, grouped

```
# CreateThread (2)
src/launcher/hook/nte_game_hook.cpp:551
src/bootstrap/dwmapi/proxy_main.cpp:86

# SetThreadPriority (2)
src/launcher/manual_map.cpp:585, :590

# CreateProcessW (4)
src/launcher/manual_map.cpp:2930
plugins/NteCombatTracker/src/plugin.cpp:1214
apps/launcher/main.cpp:1802, :4285

# TerminateProcess (4)
src/launcher/manual_map.cpp:548, :3068
plugins/NteCombatTracker/src/overlay_app.cpp:2322
apps/launcher/main.cpp:4292

# GetExitCodeProcess (1)
apps/launcher/main.cpp:4296

# InitializeCriticalSection (1) / Enter (1) / Leave (1)
src/launcher/hook/nte_game_hook.cpp:549, :157, :170
```

### 4.1 Dormant-file warning

Of these files, **none are currently compiled by the macOS build graph** — `manual_map.cpp`,
`nte_game_hook.cpp`, `proxy_main.cpp`, `apps/launcher/main.cpp` and the two `NteCombatTracker`
files are all outside `cmake/anomaly_macos.cmake`'s 92 sources.

That is fine and expected: the user's policy is to **write the shims now** so they exist when
those files are registered. Your work is still real work. But it means:
- You **cannot** validate by compiling those call sites.
- Validate by including the header in a synthetic TU (see §5) and by compiling the whole build.

---

## 5. Verification

```bash
cd "/Users/dupi/Desktop/自动驾驶系统/Anomaly"
export DEVELOPER_DIR=/Library/Developer/CommandLineTools

# 1. Header + your functions compile
/usr/bin/clang++ -std=c++20 -arch arm64 \
  -isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk \
  -mmacosx-version-min=14.0 -fsyntax-only \
  -I build-macos/generated/sdk-build/include -I include -I src/platform/macos -I . \
  -x c++ - <<'EOF'
#include "anomaly/win32_compat.hpp"
#include <cstdio>
int main() {
    CRITICAL_SECTION cs{};
    InitializeCriticalSection(&cs);
    EnterCriticalSection(&cs);
    LeaveCriticalSection(&cs);
    PROCESS_INFORMATION pi{};
    STARTUPINFOW si{}; si.cb = sizeof(si);
    (void)pi; (void)si;
    return 0;
}
EOF

# 2. Full build — must stay green
cmake --build --preset macos-arm64

# 3. End-to-end
./build-macos/anomaly_probe_selftest; echo "exit=$?"
```

Must stay: 19 groups, `SELFTEST PASS`, `exit=0`.

**Also verify** that you did not break `ue5_pak.cpp` — it is in the build graph and defines its
own `CRITICAL_SECTION`:

```bash
/usr/bin/clang++ -std=c++20 -arch arm64 \
  -isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk \
  -mmacosx-version-min=14.0 -fsyntax-only \
  -I build-macos/generated/sdk-build/include -I include -I src/platform/macos -I . \
  src/game/ue5/ue5_pak.cpp
```

If this fails on duplicate `CRITICAL_SECTION`, the W0 guard is not in place — report it as a
W0 dependency failure, do not edit `ue5_pak.cpp`.

---

## 6. Deliver

`macos-port/results/w2-thread-process-lock.md`:
1. Each function + line range.
2. Raw verification output.
3. **A statement on `SetThreadPriority`**: does macOS actually grant `THREAD_PRIORITY_HIGHEST`
   for `SCHED_OTHER`? Run a tiny test if possible; if not, say "not verified, API returns X".
4. Confirmation that `ue5_pak.cpp` still compiles.

## 7. Do not

- Do not make the engine lock real. Ever.
- Do not edit `ue5_pak.cpp`.
- Do not degrade `SuspendThread`/`ResumeThread` — **they are not in your scope at all**; they
  belong to Task W4 and require the root agent.
- Do not use `thread_local`.
- Do not spawn processes from tests to "verify" — no network, no side effects.
