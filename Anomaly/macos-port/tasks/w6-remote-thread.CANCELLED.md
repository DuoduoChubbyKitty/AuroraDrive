# ⛔ CANCELLED 2026-11-28 — DO NOT IMPLEMENT

This task was written before `w6-inject-feasibility` finished. Its design assumes the carrier-thread
scheme needs `op = 7 read_thread_state` exposed by the root agent. The feasibility study concluded
that the recommended architecture (Variant A: cause `dlopen` in the target via the target's own
already-mapped `dlopen`) **does not require any target memory allocation**, and therefore may not
need a separate read_thread_state op at all.

Implementing this as written would have been wasted work, and it would have locked the agent
protocol to a design that is now superseded.

**Superseded by:** `macos-port/results/w6-inject-feasibility.md` (Variant A architecture).
**Next owner:** whoever takes Stage 2, after the security audit (`w8`) and the on-demand launch
change (`w7`) settle.

Kept on disk only as a record of what was considered.

---

# Task W6 — Cross-process thread primitives (decision 1, part A)

Read `00-SHARED-PREMISES.md` first, then this file.

**Context:** This round implements the user's decision 1: make `manual_map`'s Suspend/Resume work.
That requires building the missing cross-process thread foundation first. This task is that
foundation, and it is a **prerequisite** for W7.

---

## 1. The gap (measured 2026-11-28)

`src/launcher/manual_map.cpp:1870-1900` does:

```cpp
for (const DWORD thread_id : SnapshotThreads(execution.process)) {
    Handle thread(OpenThread(kCandidateAccess, FALSE, thread_id));
    if (!thread) continue;
    if (SuspendThread(thread.Get()) == static_cast<DWORD>(-1)) continue;
    CONTEXT context{};
    context.ContextFlags = CONTEXT_CONTROL;
    const auto position = GetThreadContext(thread.Get(), &context) == FALSE
        ? StubPosition::None : ClassifySystemCallStub(execution.process, context.Rip);
    ResumeThread(thread.Get());
    ...
}
```

Every symbol it needs is **absent** from the macOS side:

```
OpenThread                compat=0   module=0
SnapshotThreads           compat=0   module=0
GetThreadContext          compat=0   module=0
CONTEXT                   compat=0   module=0
Thread32First             compat=0
CreateToolhelp32Snapshot  compat=0
GetThreadId               compat=0
```

---

## 2. What already exists — reuse it, do not duplicate

### 2.1 The root agent client (built by W4, working)

`src/platform/macos/privilege_agent_client.hpp` already exposes exactly what you need:

```cpp
bool AgentAvailable();
bool AgentTaskForPid(std::uint32_t pid, std::uint64_t& task_port_out);
bool AgentReadMemory(std::uint32_t pid, std::uint64_t address, void* buffer,
                     std::size_t size, std::size_t& bytes_read);
bool AgentSuspendThread(std::uint32_t pid, std::uint64_t thread_id);
bool AgentResumeThread(std::uint32_t pid, std::uint64_t thread_id);
bool AgentThreads(std::uint32_t pid, std::uint64_t* thread_ids, std::size_t capacity,
                  std::size_t& count);
```

**Do not write your own socket client.** Call these. If one is missing an operation you need,
report it — do not add a second transport.

### 2.2 Existing thread abstraction

`src/platform/macos/thread.hpp` has `Thread` (start/join/name) for **threads we create**.
That is a different thing from threads we **attach to**. Do not merge them; read it first so you
understand the conventions, then add alongside.

---

## 3. What to build

### 3.1 New file: `src/platform/macos/remote_thread.hpp` / `.cpp`

An abstraction for a thread belonging to **another** process:

```cpp
namespace anomaly::platform::macos {

// 目标进程里的线程句柄（非本进程创建）。所有权语义与 Windows OpenThread 一致：
// 打开时登记，关闭时释放；不 Join、不 Detach。
class RemoteThread final {
public:
    static RemoteThread Open(std::uint32_t process_id, std::uint64_t thread_id);

    RemoteThread() = default;
    ~RemoteThread();
    RemoteThread(RemoteThread&&) noexcept;
    RemoteThread& operator=(RemoteThread&&) noexcept;
    RemoteThread(const RemoteThread&) = delete;
    RemoteThread& operator=(const RemoteThread&) = delete;

    [[nodiscard]] bool IsValid() const noexcept;
    [[nodiscard]] std::uint64_t Id() const noexcept;
    [[nodiscard]] std::uint32_t ProcessId() const noexcept;

    // 成功返回之前的挂起计数；失败返回 UINT32_MAX（对应 Windows 的 (DWORD)-1）
    [[nodiscard]] std::uint32_t Suspend();
    [[nodiscard]] std::uint32_t Resume();

private:
    RemoteThread(std::uint32_t process_id, std::uint64_t thread_id) noexcept;
    std::uint32_t process_id_{};
    std::uint64_t thread_id_{};
    bool valid_{};
};

// 枚举目标进程的全部线程 id。失败返回 false 并写 diagnostics。
[[nodiscard]] bool EnumerateRemoteThreads(std::uint32_t process_id,
    std::vector<std::uint64_t>& thread_ids, std::string& error);

}  // namespace anomaly::platform::macos
```

`Suspend()` / `Resume()` forward to `AgentSuspendThread` / `AgentResumeThread`.
`EnumerateRemoteThreads` forwards to `AgentThreads` (loop with growing buffer if the agent
reports more than capacity).

### 3.2 `CONTEXT` equivalent + register read

`manual_map.cpp` needs `context.Rip` after suspending. Add the minimal shape:

```cpp
// src/platform/macos/remote_thread.hpp
struct RemoteThreadContext {
    std::uint64_t instruction_pointer{};  // 对应 Windows CONTEXT.Rip
    std::uint64_t stack_pointer{};
    std::uint64_t frame_pointer{};
};

[[nodiscard]] bool ReadRemoteThreadContext(const RemoteThread& thread,
    RemoteThreadContext& context, std::string& error);
```

**arm64 reality:** reading another thread's registers requires `thread_get_state()` on a thread
port obtained through the task port. The agent owns that port. So **the agent must expose a
"read thread state" op** — it does not today (only suspend/resume/threads/read-memory).

**This means you must extend the agent protocol**, which lives in two places:
- `Sources/AuroraDrive/Core/PrivilegePill.swift` — the embedded C agent source
- `src/platform/macos/privilege_agent_client.hpp` — the client enum

Add `op = 7` = `read_thread_state`, returning `instruction_pointer`/`stack_pointer`/`frame_pointer`
in the response.

**Coordinate carefully:** W7 will also need to touch the same agent source (for `OpenProcess`
support). To avoid a collision, **you own the agent source for this round**; W7 must not edit it.

### 3.3 `SuspendThread` / `ResumeThread` in the compat layer

Once `RemoteThread` exists, implement the Win32-shaped functions. But note the handle problem:

`manual_map.cpp` passes `thread.Get()` — a `Handle` from `OpenThread`. On macOS there is no
`OpenThread` yet either.

**Your scope ends at the `RemoteThread` primitive.** W7 wires the Win32-shaped `OpenThread` /
`SuspendThread` / `ResumeThread` on top, because that touches `module.cpp` and `module.hpp`
which are outside your files.

---

## 4. Files you own

- `src/platform/macos/remote_thread.hpp` (new)
- `src/platform/macos/remote_thread.cpp` (new)
- `src/platform/macos/privilege_agent_client.hpp` — add `op = 7` to the enum only
- `src/platform/macos/privilege_agent_client.cpp` — add the corresponding request/parse
- `Sources/AuroraDrive/Core/PrivilegePill.swift` — **only** the embedded agent's op dispatch
  (add case 7). Do not touch anything else in that file.
- `cmake/anomaly_macos.cmake` — register the new source

**Do not touch:** `manual_map.cpp`, `module.cpp`, `module.hpp`, `win32_compat.hpp`.

---

## 5. Verification

```bash
cd "/Users/dupi/Desktop/自动驾驶系统/Anomaly"
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
cmake --build --preset macos-arm64          # must be exit 0
./build-macos/anomaly_probe_selftest; echo "exit=$?"   # 19 groups / PASS / 0
```

Plus a **runtime test** of the agent protocol with the new op, in `.local/`:

- Start the agent binary built from the Swift-embedded source (W4 already has a harness for this)
- Ask it to enumerate its own threads → compare against `task_threads()` count
- Ask it to read a thread's state → confirm the instruction pointer is plausible
  (inside a mapped executable range)
- Confirm suspend/resume round-trip actually changes a thread's observable state

**If you cannot run the agent (needs root), say so explicitly** and describe what a root user
would have to run to verify. Do not claim verified.

---

## 6. Deliver

`macos-port/results/w6-remote-thread.md` in the four-section format, plus:
- The exact agent protocol change (op number, wire layout, size assertions)
- Whether you ran the agent, and under what privileges
- Everything unverified
