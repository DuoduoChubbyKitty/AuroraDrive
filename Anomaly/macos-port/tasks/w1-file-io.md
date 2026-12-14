# Task W1 — File I/O: 6 symbols, 65 call sites

Read `00-SHARED-PREMISES.md` first.

**You depend on Task W0.** Confirm the compat header already contains a `SECTION: FILE IO`
marker pair before you start. If it does not, W0 has not finished — stop and report.

---

## 1. Scope

Implement 6 Win32 file APIs as **header-only `inline` functions** inside the
`SECTION: FILE IO` region of `include/anomaly/win32_compat.hpp`.

| Symbol | Sites | Windows semantics | macOS mapping |
| --- | --- | --- | --- |
| `ReadFile` | 28 | read from current file pointer | `read(2)` |
| `WriteFile` | 20 | write at current file pointer | `write(2)` |
| `FlushFileBuffers` | 11 | flush to disk | `fsync(2)` |
| `GetFileSizeEx` | 3 | size into `LARGE_INTEGER` | `fstat` |
| `SetFilePointerEx` | 2 | move file pointer | `lseek(2)` |
| `SetEndOfFile` | 1 | truncate at current pointer | `ftruncate(2)` |
| **Total** | **65** | | |

**You may edit:** `include/anomaly/win32_compat.hpp` — **only between**
`SECTION: FILE IO` and `END SECTION: FILE IO`.
**Do not edit** any `src/`, `plugins/`, or `apps/` file. The whole point is that call-site source
stays byte-identical to Windows.

---

## 2. Existing mechanics you must reuse (do not reinvent)

From the shared premises (§5.1), restated because you need it constantly:

```cpp
// win32_compat.hpp:1193
struct FileHandleState {
    int descriptor = -1;
    std::wstring final_path;
    DWORD attributes = 0;
};

// win32_compat.hpp:1380
inline int DescriptorOf(HANDLE handle) noexcept {
    return static_cast<anomaly::win32_compat::FileHandleState*>(handle)->descriptor;
}
```

Handle kinds are tracked:

```cpp
HandleReaper::KindOf(handle) -> HandleKind::{File, Event, Mutex, ChangeNotification, Unknown}
```

**Always check `KindOf(handle) == HandleKind::File` before casting.** A caller could pass a
directory-notification handle; a blind `static_cast` would produce a wild pointer.

Canonical shape for every function you write:

```cpp
inline BOOL ReadFile(HANDLE handle, LPVOID buffer, DWORD to_read, DWORD* read,
    OVERLAPPED* overlapped) noexcept {
    (void)overlapped;  // every call site passes nullptr; no overlapped I/O is implemented
    if (read != nullptr) *read = 0;
    if (anomaly::win32_compat::HandleReaper::KindOf(handle) !=
        anomaly::win32_compat::HandleKind::File) {
        SetLastError(ERROR_INVALID_HANDLE);
        return FALSE;
    }
    // ... use DescriptorOf(handle)
}
```

**Both must be correct:** return `FALSE` + `SetLastError` on failure, `TRUE` on success. The call
sites distinguish "false" from "count == 0" — returning `FALSE` for EOF would break every reader.

---

## 3. Implementation traps (each one is a real bug if missed)

### 3.1 `SetEndOfFile` truncates at the CURRENT pointer, not to zero

This is the single most dangerous one. `src/services/telemetry.cpp:166-168` does:

```cpp
SetFilePointerEx(file, zero, nullptr, FILE_BEGIN)   // seek to 0
WriteFile(file, data..., &written, nullptr)          // overwrite beginning
SetEndOfFile(file)                                   // truncate to CURRENT pointer
FlushFileBuffers(file)
```

If `SetEndOfFile` calls `ftruncate(fd, 0)` it erases what was just written. Correct:

```cpp
inline BOOL SetEndOfFile(HANDLE handle) noexcept {
    // ... kind check ...
    const int fd = DescriptorOf(handle);
    const off_t position = ::lseek(fd, 0, SEEK_CUR);
    if (position < 0) { SetLastError(ERROR_SEEK); return FALSE; }
    if (::ftruncate(fd, position) != 0) { /* map errno */ return FALSE; }
    return TRUE;
}
```

### 3.2 `WriteFile` must write it all

`src/services/reliable_storage.cpp:435` assumes `requested` bytes were written. POSIX `write(2)`
may write partially. Loop until done or error; set `*written` to the total.

### 3.3 `ReadFile` must not swallow EOF

`reliable_storage.cpp:398-406` has its own chunk loop and treats `count == 0` as "stop". So:

- `read()` returns `> 0` → `*read = n`, return `TRUE`
- `read()` returns `0` → `*read = 0`, return **`TRUE`** (EOF is not an error)
- `read()` returns `-1` → return `FALSE`, set error from errno

Also: POSIX `read` can short-read. A single `read()` + honest `count` is acceptable because the
caller loops; do **not** hide the short read by looping internally and returning a smaller number
silently — either is fine as long as `*read` matches bytes actually delivered.

### 3.4 `SetFilePointerEx` — offset is ADDED to the base (corrected 2026-11-27)

**This section previously said a positive offset seeks backwards. That was wrong.** The repo's
own Windows reference implementation settles it — `src/platform/windows/memory_files.cpp:157`:

```cpp
const auto base = method == FILE_BEGIN   ? 0ull
                : method == FILE_CURRENT ? open->position
                :                          open->file->bytes.size();  // FILE_END
...
open->position = base + distance.QuadPart;
```

So the offset is **added** to the base. A **negative** distance moves backwards. Implement:

```cpp
inline BOOL SetFilePointerEx(HANDLE handle, LARGE_INTEGER distance,
                             LARGE_INTEGER* new_position, DWORD method) noexcept {
    if (method > FILE_END) { SetLastError(ERROR_INVALID_PARAMETER); return FALSE; }
    const auto base = method == FILE_BEGIN   ? 0
                    : method == FILE_CURRENT ? 0        /* use lseek(0, SEEK_CUR) */
                    :                          0;       /* use lseek(0, SEEK_END) */
    // simplest correct form: map the method onto whence and let lseek apply the offset
    const int whence = method == FILE_BEGIN   ? SEEK_SET
                     : method == FILE_CURRENT ? SEEK_CUR
                     :                          SEEK_END;
    const off_t result = ::lseek(fd, static_cast<off_t>(distance.QuadPart), whence);
    if (result < 0) { SetLastError(ERROR_NEGATIVE_SEEK); return FALSE; }
    if (new_position != nullptr) new_position->QuadPart = static_cast<LONGLONG>(result);
    return TRUE;
}
```

`SEEK_END` with a negative offset naturally reproduces Windows' `FILE_END` semantics, which is why
delegating to `lseek` is safer than hand-rolling `base + offset`.

**Practical risk note:** no real call site currently uses `FILE_END`. The only live use is
`telemetry.cpp:166/338` with `FILE_BEGIN` and distance 0. Get it right anyway — the next caller
will not warn you.

### 3.5 `GetFileSizeEx` fills `QuadPart`

```cpp
inline BOOL GetFileSizeEx(HANDLE handle, LARGE_INTEGER* size) noexcept
```

Use `fstat`, set `size->QuadPart = static_cast<LONGLONG>(status.st_size)`.
`reliable_storage.cpp:389` checks `size.QuadPart < 0` then compares against `max_bytes`, so the
signed type must be preserved.

### 3.6 `FlushFileBuffers` = `fsync`

`fsync(fd)`. On a directory fd `fsync` is also valid and useful (durability of a rename). Return
`FALSE` + mapped errno on failure.

### 3.7 Error mapping

Follow the pattern already used by `CreateFilePath` / `GetFileAttributesW`:

| errno | Win32 |
| --- | --- |
| `ENOENT` | `ERROR_FILE_NOT_FOUND` |
| `EACCES`, `EPERM` | `ERROR_ACCESS_DENIED` |
| `EBADF` | `ERROR_INVALID_HANDLE` |
| `ENOSPC` | `ERROR_DISK_FULL` |
| `EIO` | `ERROR_IO_DEVICE` |
| `ESPIPE` | `ERROR_SEEK` |
| default | `ERROR_GEN_FAILURE` |

W0 adds the missing error constants. Verify they exist before using.

---

## 4. The 65 call sites, grouped by file

You do **not** edit these. They are listed so you can check each one's expectations and verify
your signatures compile against them.

### 4.1 `src/services/telemetry.cpp` — 12 sites
```
:100  ReadFile(file.value, uuid.data(), 36, &read, nullptr)
:119  WriteFile(file.value, uuid.data(), 36, &written, nullptr)
:120  FlushFileBuffers(file.value)
:142  ReadFile(file, data.data(), info.nFileSizeLow, &read, nullptr)
:166  SetFilePointerEx(file, zero, nullptr, FILE_BEGIN)
:167  WriteFile(file, data.data(), ..., &written, nullptr)
:168  SetEndOfFile(file)
:168  FlushFileBuffers(file)
:331  ReadFile(...)
:338  SetFilePointerEx(...)
:339  WriteFile(...)
:340  FlushFileBuffers(...)
```

### 4.2 `src/services/reliable_storage.cpp` — 7 sites
```
:381  GetFileSizeEx(file.get(), &size)
:398  ReadFile(file.get(), read.bytes.data() + offset, requested, &count, nullptr)
:435  WriteFile(temp.get(), bytes.data() + offset, requested, &count, nullptr)
:447  FlushFileBuffers(temp.get())
:458  FlushFileBuffers(temp.get())
```
> **Note:** the shared premises mark this file **permanently dormant** (macOS uses
> `reliable_storage_macos.cpp`). Its call sites still serve as signature validation, but do not
> expect them to be compiled or to appear in build output.

### 4.3 `src/diagnostics/diagnostic_pipe_service.cpp` — 3
```
:256 ReadFile   :263 WriteFile   :269 FlushFileBuffers
```

### 4.4 `src/repository/safe_zip.cpp` — 0 real sites
> **Correction:** `safe_zip.cpp:40` defines its own `bool ReadFile(const path&, vector&)` using
> `ifstream`. It is **not** Win32 `ReadFile`. There is nothing to do here. Do not "fix" it.

### 4.5 `src/game/nte/mod_container.cpp` — 1
```
:46  GetFileSizeEx(...)
```

### 4.6 `src/launcher/mod_archive.cpp` — 1
```
:140 WriteFile(...)
```

### 4.7 `src/diagnostics/crash_reporter.cpp` — 1
```
:219 FlushFileBuffers(...)
```

### 4.8 `plugins/NpcSummon/plugin.cpp` — 7
```
:314 WriteFile  :389 ReadFile  :537 ReadFile  :673 ReadFile
:715 WriteFile  :753 ReadFile  :1342 WriteFile
```

### 4.9 `plugins/NteCombatTracker/src/damage_log.cpp` — 7
```
:126 Flush  :161 Write  :162 Flush  :186 Read  :802 Read  :830 Read  :1409 Read
```

### 4.10 `plugins/NteCombatTracker/src/history_reader.cpp` — 4
```
:58  :330  :346  :606   (all ReadFile)
```

### 4.11 `plugins/MemoryDump/plugin.cpp` — 6
```
:282 Read  :379 Write  :411 Read  :431 Write  :485 Write   (+ :248 WriteFile near CreateDirectoryW)
```

### 4.12 `plugins/Nailong/plugin.cpp` — 2
```
:407 GetFileSizeEx   :411 ReadFile
```

### 4.13 `plugins/BetterTV/media_download.cpp` — 2
```
:45 WriteFile   :49 FlushFileBuffers
```

### 4.14 `plugins/SummonLab/plugin.cpp` — 2
```
:664 WriteFile   :665 FlushFileBuffers
```

### 4.15 `apps/` — 9
```
apps/abi_snapshot/main.cpp:2659 Write   :2666 Read   :2696 Write   :2704 Read
apps/cli/main.cpp:148 Write             :273 Read
apps/mmd2bip/main.cpp:30 Read           :40 Read      :312 Read
```

---

## 5. Verification

### 5.1 Header self-check (must pass)

```bash
cd "/Users/dupi/Desktop/自动驾驶系统/Anomaly"
export DEVELOPER_DIR=/Library/Developer/CommandLineTools

/usr/bin/clang++ -std=c++20 -arch arm64 \
  -isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk \
  -mmacosx-version-min=14.0 -fsyntax-only \
  -I build-macos/generated/sdk-build/include -I include -I src/platform/macos -I . \
  -x c++ - <<'EOF'
#include "anomaly/win32_compat.hpp"
int main() {
    LARGE_INTEGER li{}; OVERLAPPED ov{};
    (void)li; (void)ov;
    return 0;
}
EOF
```

### 5.2 Signature check against real call sites

These are the files that actually compile today and use your functions. Run `-fsyntax-only`
on the ones that exist in the build graph:

```bash
/usr/bin/clang++ -std=c++20 -arch arm64 \
  -isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk \
  -mmacosx-version-min=14.0 -fsyntax-only \
  -I build-macos/generated/sdk-build/include -I include -I src/platform/macos -I . \
  -I third_party/nlohmann/include \
  src/services/reliable_storage.cpp
```

Repeat for: `src/services/telemetry.cpp`, `src/diagnostics/diagnostic_pipe_service.cpp`,
`src/diagnostics/crash_reporter.cpp`, `src/game/nte/mod_container.cpp`,
`src/launcher/mod_archive.cpp`, `plugins/MemoryDump/plugin.cpp`,
`plugins/NteCombatTracker/src/damage_log.cpp`, `plugins/NteCombatTracker/src/history_reader.cpp`,
`plugins/NpcSummon/plugin.cpp`, `plugins/Nailong/plugin.cpp`, `plugins/BetterTV/media_download.cpp`,
`plugins/SummonLab/plugin.cpp`, `apps/mmd2bip/main.cpp`, `apps/cli/main.cpp`.

**Expected:** file I/O errors disappear. These plugin files will still fail for *other* reasons
(missing `Windows.h`, `__try`, etc.) — that is not yours. In your report, list per file whether
any `ReadFile`/`WriteFile`/`FlushFileBuffers`/`GetFileSizeEx`/`SetFilePointerEx`/`SetEndOfFile`
error remains.

### 5.3 Full build + the one end-to-end test

```bash
cmake --build --preset macos-arm64
./build-macos/anomaly_probe_selftest; echo "exit=$?"
```

Must stay: 19 groups, `SELFTEST PASS`, `exit=0`, 32 lines.

---

## 6. Deliver

`macos-port/results/w1-file-io.md`:
1. Each function + its line range in the header.
2. Raw verification output.
3. Per-file reconciliation: which file-I/O errors cleared, which remain and why.
4. Any signature you could not match, and what the call site needs instead.

## 7. Do not

- Do not edit call sites.
- Do not create a `.cpp` — header-only `inline`, like the rest of the file.
- Do not use `thread_local`.
- Do not implement overlapped I/O.
- Do not degrade any function to `#if 0` / always-`FALSE`. File I/O has no "not supported" story.
- Do not touch `safe_zip.cpp`'s local `ReadFile` — it is not the Win32 one.
