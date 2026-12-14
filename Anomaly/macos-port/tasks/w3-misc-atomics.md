# Task W3 — Atomics, system info, copy, temp paths: 8 symbols, 20 call sites

Read `00-SHARED-PREMISES.md` first.

**You depend on Task W0** (base types + the `SECTION: MISC ATOMICS` marker). If missing, stop and report.

---

## 1. Scope

Implement 9 Win32 APIs as **header-only `inline`** inside `SECTION: MISC ATOMICS` in
`include/anomaly/win32_compat.hpp`.

| Symbol | Sites | Decision |
| --- | --- | --- |
| `InterlockedExchange` | 2 | `std::atomic::exchange` |
| `InterlockedIncrement` | 1 | `std::atomic::fetch_add` |
| `InterlockedCompareExchange` | 1 | `std::atomic::compare_exchange_strong` |
| `GetNativeSystemInfo` | 2 | `sysctl` / constants |
| `CopyFileW` | 3 | `std::filesystem::copy_file` |
| `GetTempPathW` | 3 | `TMPDIR` |
| `LocalFree` | 5 | **rewrite callers** — see §4 |
| `LoadLibraryW` | 3 | **explicit "not supported"** — see §5 |
| **Total** | **20** | |

---

## 2. Interlocked family (4 sites)

```
plugins/NpcSummon/plugin.cpp:3500   InterlockedExchange(&flag, 0)      atomic read-and-clear
plugins/NpcSummon/plugin.cpp:3753   InterlockedExchange(...)
plugins/HiFiVehicleMusic/plugin.cpp:1518  InterlockedIncrement(...)   atomic increment
plugins/HiFiVehicleMusic/plugin.cpp:1519  InterlockedCompareExchange(...)
```

Windows signatures (return the **previous** value):

```cpp
LONG  InterlockedIncrement(LONG volatile* addend);
LONG  InterlockedExchange(LONG volatile* target, LONG value);
LONG  InterlockedCompareExchange(LONG volatile* destination, LONG exchange, LONG comparand);
```

Implement with `std::atomic_ref` (C++20) or a `reinterpret_cast<std::atomic<LONG>*>`.
`std::atomic_ref<LONG>` is cleaner and avoids UB concerns:

```cpp
inline LONG InterlockedIncrement(LONG volatile* addend) noexcept {
    return std::atomic_ref<LONG>(*const_cast<LONG*>(addend)).fetch_add(1) + 1;
}
```

Note the **return convention**: `InterlockedIncrement` returns the *incremented* value;
`InterlockedExchange` and `InterlockedCompareExchange` return the *previous* value.
Get this wrong and the callers' logic silently inverts.

`std::atomic_ref` on a `volatile LONG*` needs a `const_cast`. Add a comment about why.

Also check whether **64-bit variants** are needed (`InterlockedExchange64` etc.) — `grep` first.
If not used, do not add them.

---

## 3. `GetNativeSystemInfo` (2 sites)

```
src/launcher/manual_map.cpp:443
src/launcher/manual_map.cpp:1548
```

Call site (`:443`):

```cpp
SYSTEM_INFO system{};
GetNativeSystemInfo(&system);
return wow64 == FALSE && system.wProcessorArchitecture == PROCESSOR_ARCHITECTURE_AMD64;
```

This is the WOW64 check: on Windows-x64 running a 32-bit process it returns true; otherwise false.

**On macOS arm64 the correct answer is `false`.** So `wProcessorArchitecture` must **not** be
`PROCESSOR_ARCHITECTURE_AMD64`. Report `PROCESSOR_ARCHITECTURE_ARM64` (W0 defines it).

Fill the rest from `sysconf`:

```cpp
inline void GetNativeSystemInfo(SYSTEM_INFO* info) noexcept {
    if (info == nullptr) return;
    std::memset(info, 0, sizeof(*info));
    info->wProcessorArchitecture = PROCESSOR_ARCHITECTURE_ARM64;
    info->dwPageSize = static_cast<DWORD>(::sysconf(_SC_PAGESIZE));
    info->dwNumberOfProcessors = static_cast<DWORD>(::sysconf(_SC_NPROCESSORS_ONLN));
    info->dwAllocationGranularity = info->dwPageSize;
    // addresses: on 64-bit macOS user space starts at 0 and the stack is high.
    // Only page size and processor count are actually consumed by the call sites.
}
```

Also check whether `GetSystemInfo` (non-Native) is needed — `grep` first, and if so forward it.

---

## 4. `LocalFree` (5 sites) — DO NOT just add a function

`LocalFree` frees Windows-only allocations (`CommandLineToArgvW`, `GetNamedSecurityInfo`).
On macOS those APIs do not exist, so **there is no allocation to free**. Adding a no-op
`LocalFree` would compile but hide the fact that the call sites are dead code.

### 4.1 The five sites

```
src/diagnostics/diagnostic_pipe_service.cpp:70     ← ACL / security descriptor case
plugins/BetterTV/tests/better_tv_prepare_fixture.cpp:247
plugins/NteCombatTracker/src/overlay_app.cpp:2266
plugins/NteCombatTracker/src/overlay_app.cpp:2284
plugins/NteCombatTracker/src/overlay_app.cpp:2300
```

### 4.2 What to do

Read each one and decide:

- **`diagnostic_pipe_service.cpp:70`** — this is inside Windows ACL setup for the diagnostic pipe.
  macOS has no `GetNamedSecurityInfo`. The whole function is Windows-only. **Recommendation:**
  guard the entire function with `#if defined(_WIN32)` and provide a macOS implementation using
  `chmod`/`umask` semantics, or mark the pipe service unsupported. **Report your recommendation;
  do not silently no-op it.**
- **`overlay_app.cpp:2266/2284/2300`** — these free `CommandLineToArgvW` results. On macOS you
  would rewrite the argv parsing to use `std::vector<std::string>`, eliminating the allocation
  entirely. That is a **call-site rewrite**, which is outside your file scope (those files are
  also not in the build graph).
- **`better_tv_prepare_fixture.cpp:247`** — test file, not compiled on macOS.

### 4.3 Therefore

**Do not add `LocalFree` to the compat header.** Instead:
1. Document each of the 5 sites in your report with the recommended rewrite.
2. If a site genuinely needs a shim to compile, add `LocalFree` as a **no-op with a comment
   saying it must be removed**, and list it as debt.

This is the one symbol where the right answer is "do not write the function".

---

## 5. `LoadLibraryW` (3 sites) — explicit "not supported"

```
src/bootstrap/dwmapi/proxy_main.cpp:29    "dwmapi.dll"
src/diagnostics/npcap_capture.cpp:160     "wpcap.dll"
src/diagnostics/npcap_capture.cpp:162     (same)
```

- `dwmapi.dll` = Windows desktop compositor proxy. **Does not exist on macOS.**
- `wpcap.dll` = WinPcap capture. **Does not exist on macOS**; capture goes through BPF
  (AuroraDrive already has `BPFSetup.swift`).

Neither file is in the macOS build graph.

**Implement** as a function that always fails with a clear error — never silently succeed:

```cpp
inline HMODULE LoadLibraryW(const wchar_t* /*path*/) noexcept {
    // Windows-only libraries (dwmapi.dll, wpcap.dll) have no macOS counterpart.
    // Returning a fake success would make the caller believe it can resolve symbols.
    SetLastError(ERROR_NOT_SUPPORTED);
    return nullptr;
}
```

Check the return type the call sites expect (`HMODULE` = `void*` probably). Confirm `HMODULE`
and `ERROR_NOT_SUPPORTED` exist (W0 covers the constant).

Also check whether `LoadLibraryExW` is already implemented — it may be, in which case stay
consistent with it.

---

## 6. `CopyFileW` (3 sites)

```
src/launcher/release_update.cpp:307
plugins/NteCombatTracker/src/damage_log.cpp:148
plugins/MemoryDump/plugin.cpp:584
```

```cpp
inline BOOL CopyFileW(const wchar_t* existing, const wchar_t* replacement, BOOL fail_if_exists) noexcept;
```

`std::filesystem::copy_file` with `copy_options::overwrite_existing` unless `fail_if_exists` is
`TRUE`. Handle the wide→UTF-8 conversion using the existing `WideToUtf8` helper (see
`CreateFileW`). Map errors to Win32 codes; on success `TRUE`.

Also add the `const char*` and `std::filesystem::path` overloads if the call sites pass those —
**check each site first**, the same way `CreateFileW` has three overloads.

---

## 7. `GetTempPathW` (3 sites)

```
plugins/BetterTV/tests/better_tv_media_fixture.cpp:222
plugins/BetterTV/tests/better_tv_prepare_fixture.cpp:235
plugins/RemoteShop/icons.hpp:85
```

```cpp
DWORD GetTempPathW(DWORD buffer_length, LPWSTR buffer);
```

Returns the length of the temp path **without** the trailing null, and the path **ends with a
separator**. Windows semantics: if `buffer_length` is too small, return the required size and do
not write. Read `$TMPDIR` (set on macOS), fall back to `/tmp/`, ensure a trailing `/`, convert to
wide.

**Watch out:** Windows returns the path with a trailing backslash; callers concatenate directly.
On macOS that must be a trailing `/`.

---

## 9. Verification

```bash
cd "/Users/dupi/Desktop/自动驾驶系统/Anomaly"
export DEVELOPER_DIR=/Library/Developer/CommandLineTools

# 1. Header + your functions
/usr/bin/clang++ -std=c++20 -arch arm64 \
  -isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk \
  -mmacosx-version-min=14.0 -fsyntax-only \
  -I build-macos/generated/sdk-build/include -I include -I src/platform/macos -I . \
  -x c++ - <<'EOF'
#include "anomaly/win32_compat.hpp"
int main() {
    LONG v = 0;
    InterlockedIncrement(&v);
    InterlockedExchange(&v, 1);
    SYSTEM_INFO si{}; GetNativeSystemInfo(&si);
    wchar_t tmp[512]{};
    GetTempPathW(512, tmp);
    return 0;
}
EOF

# 2. Full build must stay green
cmake --build --preset macos-arm64

# 3. End-to-end
./build-macos/anomaly_probe_selftest; echo "exit=$?"
```

Must stay: 19 groups, `SELFTEST PASS`, `exit=0`.

### 9.1 Verify the WOW64 check is not inverted

`manual_map.cpp:443` returns `wow64 == FALSE && arch == AMD64`. On macOS arm64 this must be
`false`. Write a tiny TU that calls `GetNativeSystemInfo` and prints
`wProcessorArchitecture`, confirm it is `12` (ARM64) not `9` (AMD64). Paste the output.

---

## 10. Deliver

`macos-port/results/w3-misc-atomics.md`:
1. Each function + line range.
2. **Per-site decisions for `LocalFree`** (5 sites) — this is the deliverable the coordinator
   most needs.
3. The `GetNativeSystemInfo` architecture value, verified by running code.
4. Raw verification output.

## 11. Do not

- Do not add `LocalFree` just to make things compile without documenting why.
- Do not make `LoadLibraryW` return a fake success.
- Do not rewrite `overlay_app.cpp` / `diagnostic_pipe_service.cpp` — recommend, do not edit.
- Do not use `thread_local`.
