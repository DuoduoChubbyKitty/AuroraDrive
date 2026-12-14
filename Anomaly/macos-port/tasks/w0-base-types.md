# Task W0 — Win32 base types & constants (FOUNDATION)

**Scope: `include/anomaly/win32_compat.hpp` only. You are the FIRST worker; others depend on you.**

Read `00-SHARED-PREMISES.md` first. It contains the hard constraints and the number discipline.

---

## 1. Why this task exists

Measured 2026-11-27: the compat header contains **zero** definitions for the Win32 types that the
28 missing functions need. Verified with:

```bash
cd /Users/dupi/Desktop/自动驾驶系统/Anomaly
for t in LARGE_INTEGER OVERLAPPED CRITICAL_SECTION SYSTEM_INFO SYSTEMTIME FILETIME \
         STARTUPINFOW PROCESS_INFORMATION SECURITY_ATTRIBUTES LPTHREAD_START_ROUTINE \
         BY_HANDLE_FILE_INFORMATION; do
  printf "%-32s %s\n" "$t" "$(grep -c "$t" include/anomaly/win32_compat.hpp)"
done
# every line prints 0
```

Also missing (used by the call sites):

```bash
grep -c 'FILE_BEGIN\|FILE_CURRENT\|FILE_END' include/anomaly/win32_compat.hpp   # 0
grep -c 'THREAD_PRIORITY_HIGHEST' include/anomaly/win32_compat.hpp              # 0
grep -c 'PROCESSOR_ARCHITECTURE_AMD64' include/anomaly/win32_compat.hpp         # 0
```

Without these, T1/T2/T3 functions cannot even be declared. **You unblock everyone else.**

---

## 2. What to add

Add all of the following to `include/anomaly/win32_compat.hpp`, inside the `#else  // !_WIN32`
branch, in a **new dedicated section** placed immediately before the
`// 受限文件句柄` section (currently around line 1171 — verify the line before editing).

Use the existing file style: `// -----` banner, Chinese explanatory comments in the same voice,
`inline constexpr` for constants, plain `struct`s.

### 2.1 Numeric types

```cpp
using LONGLONG = std::int64_t;
using ULONGLONG_ = std::uint64_t;   // only if ULONGLONG isn't already defined — check first
using LONG_PTR = std::intptr_t;
using SIZE_T = std::size_t;         // check first; may already exist
```

> **Check before adding:** `grep -n 'LONGLONG\|ULONGLONG\|SIZE_T\|LONG_PTR' include/anomaly/win32_compat.hpp`.
> `LONGLONG` already appears 5 times in the file — find out whether it is *defined* or merely
> *used*. If defined, do not redefine.

### 2.2 `LARGE_INTEGER`

Windows defines this as an anonymous union. Must support `.QuadPart` (the only member the repo
actually uses, verified: `grep -rn 'QuadPart' src/ plugins/ apps/`).

```cpp
union LARGE_INTEGER {
    struct {
        DWORD LowPart;
        LONG  HighPart;
    };
    LONGLONG QuadPart;
};
```

Careful: a union with an anonymous struct needs the struct to be trivially copyable — fine here.
If your compiler rejects the anonymous struct, use a named nested struct plus `.QuadPart` only,
and document why.

### 2.3 `BY_HANDLE_FILE_INFORMATION` + `FILETIME` + `SYSTEMTIME`

`telemetry.cpp` uses `info.nFileSizeLow`, `info.nFileSizeHigh`, `info.ftCreationTime`,
`info.dwFileAttributes` and then `FileTimeToSystemTime(&info.ftCreationTime, &created)` where
`created` has `wYear, wMonth, wDay, wHour, wMinute, wSecond`.

**Check first** whether `FileTimeToSystemTime` and `SYSTEMTIME` already exist — the repo compiles
`telemetry.cpp` on Windows only, so they may not. If they are missing, add them too (they belong
to your foundation scope because two other tasks depend on them):

```cpp
struct FILETIME {
    DWORD dwLowDateTime;
    DWORD dwHighDateTime;
};

struct SYSTEMTIME {
    WORD wYear, wMonth, wDayOfWeek, wDay, wHour, wMinute, wSecond, wMilliseconds;
};

struct BY_HANDLE_FILE_INFORMATION {
    DWORD    dwFileAttributes;
    FILETIME ftCreationTime;
    FILETIME ftLastAccessTime;
    FILETIME ftLastWriteTime;
    DWORD    dwVolumeSerialNumber;
    DWORD    nFileSizeHigh;
    DWORD    nFileSizeLow;
    DWORD    nNumberOfLinks;
    DWORD    nFileIndexHigh;
    DWORD    nFileIndexLow;
};
```

`SYSTEMTIME` uses `WORD` — confirm `WORD` exists (it does, `:47`).

### 2.4 `OVERLAPPED`

All 65 file-I/O call sites pass `nullptr` for the overlapped pointer, so no I/O semantics are
needed — but the type must exist for the signatures to be declareable.

```cpp
struct OVERLAPPED {
    ULONG_PTR Internal;
    ULONG_PTR InternalHigh;
    union {
        struct { DWORD Offset; DWORD OffsetHigh; };
        LPVOID Pointer;
    };
    HANDLE hEvent;
};
```

If `ULONG_PTR` is missing, add `using ULONG_PTR = std::uintptr_t;`.

### 2.5 `SYSTEM_INFO`

`manual_map.cpp:443` does:

```cpp
SYSTEM_INFO system{};
GetNativeSystemInfo(&system);
... system.wProcessorArchitecture == PROCESSOR_ARCHITECTURE_AMD64
```

So you need at least:

```cpp
struct SYSTEM_INFO {
    WORD wProcessorArchitecture;
    WORD wReserved;
    DWORD dwPageSize;
    LPVOID lpMinimumApplicationAddress;
    LPVOID lpMaximumApplicationAddress;
    DWORD_PTR dwActiveProcessorMask;
    DWORD dwNumberOfProcessors;
    DWORD dwProcessorType;
    DWORD dwAllocationGranularity;
    WORD wProcessorLevel;
    WORD wProcessorRevision;
};
inline constexpr WORD PROCESSOR_ARCHITECTURE_AMD64 = 9;
inline constexpr WORD PROCESSOR_ARCHITECTURE_ARM64 = 12;
inline constexpr WORD PROCESSOR_ARCHITECTURE_UNKNOWN = 0xFFFF;
```

`manual_map.cpp` checks `== PROCESSOR_ARCHITECTURE_AMD64` to decide whether it is running on a
WOW64 Windows. On macOS arm64 the correct result is **false** — so `GetNativeSystemInfo` must
report arm64, not AMD64. (Implementation of `GetNativeSystemInfo` is Task W3's job; you only
provide the type/constants.)

### 2.6 `CRITICAL_SECTION` — THE LANDMINE, read carefully

This is the one that has bitten this project. Current state:

- `win32_compat.hpp` defines **no** `CRITICAL_SECTION`.
- `src/game/ue5/ue5_pak.cpp:80` defines **globally**:

```cpp
struct CRITICAL_SECTION { std::uintptr_t opaque[8]{}; };
inline void EnterCriticalSection(CRITICAL_SECTION*) noexcept {}
inline void LeaveCriticalSection(CRITICAL_SECTION*) noexcept {}
```

and `ue5_pak.cpp:15` includes `win32_compat.hpp`. So the moment you add a compat
`CRITICAL_SECTION`, that file gets two definitions → **compile error**.

**Required solution (user-approved, do not use a different one without asking):**

Wrap the compat definitions so `ue5_pak.cpp` can opt out, using a macro guard that
`ue5_pak.cpp` already gets for free. Concretely:

```cpp
// in win32_compat.hpp
#ifndef ANOMALY_ENGINE_CRITICAL_SECTION_LOCAL
struct CRITICAL_SECTION {
    pthread_mutex_t native{};   // real lock: our own locks must be real
    bool initialised = false;
};
#endif
```

and in `ue5_pak.cpp`, **only** add `#define ANOMALY_ENGINE_CRITICAL_SECTION_LOCAL` before its
`#include "anomaly/win32_compat.hpp"`, keeping its existing local no-op struct.

**However**, `ue5_pak.cpp` is NOT in your file scope. So:
1. Implement the `#ifndef` guard + the real struct in the compat header.
2. **Report in your result** that `ue5_pak.cpp` needs one `#define` line added, and let the
   coordinating agent make that edit.
3. Until that `#define` lands, the build will break. **Verify this specifically** and state it
   clearly in your report so it is not missed.

Do **not** delete `ue5_pak.cpp`'s version. The no-op behaviour there is a deliberate production
decision (engine-internal lock, unknown layout).

The struct must be usable by `InitializeCriticalSection` / `EnterCriticalSection` /
`LeaveCriticalSection` (implementations are Task W4's job). Using `pthread_mutex_t` directly in
the struct makes that straightforward.

### 2.7 `STARTUPINFOW` / `PROCESS_INFORMATION` / `SECURITY_ATTRIBUTES`

Used by `CreateProcessW` call sites (Task W4). Provide them here so W4 can implement:

```cpp
struct SECURITY_ATTRIBUTES {
    DWORD  nLength;
    LPVOID lpSecurityDescriptor;
    BOOL   bInheritHandle;
};

struct STARTUPINFOW {
    DWORD  cb;
    LPWSTR lpReserved;
    LPWSTR lpDesktop;
    LPWSTR lpTitle;
    DWORD  dwX, dwY, dwXSize, dwYSize;
    DWORD  dwXCountChars, dwYCountChars;
    DWORD  dwFillAttribute, dwFlags;
    WORD   wShowWindow, cbReserved2;
    LPBYTE lpReserved2;
    HANDLE hStdInput, hStdOutput, hStdError;
};

struct PROCESS_INFORMATION {
    HANDLE hProcess;
    HANDLE hThread;
    DWORD  dwProcessId;
    DWORD  dwThreadId;
};
```

`LPWSTR` / `LPBYTE` may not exist — check with `grep`. Add `using LPWSTR = wchar_t*;` and
`using LPBYTE = BYTE*;` if missing.

### 2.8 `LPTHREAD_START_ROUTINE`

```cpp
using LPTHREAD_START_ROUTINE = DWORD (*)(LPVOID);
```

Check the exact calling convention the CreateThread call sites use:
`src/launcher/hook/nte_game_hook.cpp:551` and `src/bootstrap/dwmapi/proxy_main.cpp:86`.
Both pass a `DWORD WINAPI`-style function. On macOS `WINAPI` should already be a no-op macro —
verify.

### 2.9 File-pointer constants

```cpp
inline constexpr DWORD FILE_BEGIN   = 0;
inline constexpr DWORD FILE_CURRENT = 1;
inline constexpr DWORD FILE_END     = 2;
```

Note: `SetFilePointerEx`'s third parameter uses these values, and `FILE_END` needs the sign
convention (`FILE_END` with a positive offset seeks backwards on Windows) — document that in a
comment so Task W1 implements it correctly.

### 2.10 Thread-priority constants

Used by `manual_map.cpp:585,590`:

```cpp
inline constexpr int THREAD_PRIORITY_ERROR_RETURN = 0x7FFFFFFF;
inline constexpr int THREAD_PRIORITY_HIGHEST      = 2;
inline constexpr int THREAD_PRIORITY_NORMAL       = 0;
inline constexpr int THREAD_PRIORITY_LOWEST       = -2;
```

Plus whatever `GetThreadPriority` needs. Check `manual_map.cpp` for the values it compares.

### 2.11 Missing error constants

Measured: these are **not** in the header but are used by the tasks:

```cpp
inline constexpr DWORD ERROR_IO_DEVICE      = 1117;
inline constexpr DWORD ERROR_SEEK           = 132;
inline constexpr DWORD ERROR_WRITE_FAULT    = 29;
inline constexpr DWORD ERROR_PROCESS_ABORTED= 1067;
inline constexpr DWORD ERROR_BROKEN_PIPE    = 109;
inline constexpr DWORD ERROR_NO_DATA        = 232;
inline constexpr DWORD ERROR_FILE_TOO_LARGE = 223;
```

**Before adding any of them, `grep -c` to confirm they are really absent** — several error
constants already exist and duplicates are a hard error.

---

## 3. Placement rules — AND you must build the section skeleton

Four other workers will edit this same file after you. To make that safe, you create the
**section skeleton** they will fill in. Without it they will collide.

### 3.1 Insert the whole block immediately before the `// 受限文件句柄` banner

```cpp
// ===========================================================================
// SECTION: BASE TYPES  (owner: W0 — do not append after W0 is done)
// ===========================================================================
<all the types and constants from section 2 above>
// ===========================================================================
// END SECTION: BASE TYPES
// ===========================================================================

// ===========================================================================
// SECTION: FILE IO  (owner: W1 — insert only between these two markers)
// ===========================================================================
// ===========================================================================
// END SECTION: FILE IO
// ===========================================================================

// ===========================================================================
// SECTION: THREAD PROCESS LOCK  (owner: W2 — insert only between these two markers)
// ===========================================================================
// ===========================================================================
// END SECTION: THREAD PROCESS LOCK
// ===========================================================================

// ===========================================================================
// SECTION: MISC ATOMICS  (owner: W3 — insert only between these two markers)
// ===========================================================================
// ===========================================================================
// END SECTION: MISC ATOMICS
// ===========================================================================
```

The three empty sections are intentional. Leave them empty with their markers; other workers
fill them.

### 3.2 Other rules

- Do **not** reorder or reformat anything else in the file.
- Use the `edit` tool with a literal anchor on the `// 受限文件句柄` banner; do not rewrite the
  whole file.
- Match the file's existing comment voice: Chinese prose explaining *why*, `// -----` style for
  sub-banners inside your section is fine.

---

## 4. Verification (must actually run)

```bash
cd "/Users/dupi/Desktop/自动驾驶系统/Anomaly"
export DEVELOPER_DIR=/Library/Developer/CommandLineTools

# 1. Header parses on its own
/usr/bin/clang++ -std=c++20 -arch arm64 \
  -isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk \
  -mmacosx-version-min=14.0 -fsyntax-only \
  -I build-macos/generated/sdk-build/include -I include -I src/platform/macos -I . \
  -x c++ - <<'EOF'
#include "anomaly/win32_compat.hpp"
int main(){ LARGE_INTEGER li{}; li.QuadPart=0; SYSTEM_INFO si{}; (void)si; return 0; }
EOF

# 2. Full build
cmake --build --preset macos-arm64
```

**Expect**: step 1 may fail on `ue5_pak.cpp`'s duplicate `CRITICAL_SECTION` once you add the type.
That is the known consequence described in §2.6 — report it, do not paper over it by deleting the
engine's local struct.

**Step 2 (full build) WILL FAIL** until the `#define` is added to `ue5_pak.cpp`. That is expected
and is exactly what you must report. Also report whether the build failed *only* for that reason.

---

## 5. Deliver

Write `macos-port/results/w0-base-types.md`. In it, include:

1. Every type/constant you added with its line range.
2. Which ones already existed and you therefore skipped.
3. The `CRITICAL_SECTION` collision: exactly what you did, and the one-line change needed in
   `ue5_pak.cpp` (paste the exact line the coordinator should add, with its line number).
4. Raw output of the verification commands.
