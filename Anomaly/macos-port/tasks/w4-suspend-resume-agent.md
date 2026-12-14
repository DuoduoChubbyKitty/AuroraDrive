# Task W4 — Suspend/Resume + root agent (8 sites, 2 repos)

Read `00-SHARED-PREMISES.md` first.

**This is the highest-risk task in the project.** It introduces a root-level daemon that can read
another process's memory. Read §2 and §3 completely before writing anything.

**You depend on Task W2** for the shared `win32_compat.hpp` section markers only. W4's own header
work goes in `src/platform/macos/`, not in `win32_compat.hpp`.

---

## 1. What is actually being built

`SuspendThread` / `ResumeThread` are **not** utility functions here. They are the carrier-thread
selection mechanism for payload injection:

`src/launcher/manual_map.cpp:1870-1900`:

```cpp
for (const DWORD thread_id : SnapshotThreads(execution.process)) {
    Handle thread(OpenThread(kCandidateAccess, FALSE, thread_id));
    if (SuspendThread(thread.Get()) == static_cast<DWORD>(-1)) continue;
    CONTEXT context{};
    context.ContextFlags = CONTEXT_CONTROL;
    const auto position = GetThreadContext(thread.Get(), &context) == FALSE
        ? StubPosition::None : ClassifySystemCallStub(execution.process, context.Rip);
    ResumeThread(thread.Get());
    ...
}
```

So the chain is: enumerate target threads → suspend each → read `Rip` → decide if it is parked in
a syscall stub → resume. The chosen thread becomes the carrier for the injected payload.

**All 8 sites:**

```
:1876  SuspendThread(thread.Get())
:1881  ResumeThread(thread.Get())
:1919  SuspendThread(candidate.thread.Get())
:1924  ResumeThread(candidate.thread.Get())
:1936  ResumeThread(candidate.thread.Get())
:1963  ResumeThread(candidate.thread.Get())
:1969  ResumeThread(candidate.thread.Get())
:1972  ResumeThread(candidate.thread.Get())
```

Consequence: these cannot be stubbed. If they do nothing, injection silently picks no carrier and
the whole manual-map path fails.

---

## 2. Why a root agent exists (user-approved architecture)

### 2.1 The current blocker is a wrong comment, not a technical limit

`src/platform/macos/module.cpp:38-44` says cross-process access needs `task_for_pid`, which
"triggers a TCC prompt the user will deny". **That reasoning is wrong**, measured on this machine:

```
esp_tool/esp_read.cpp:8   no privilege  → task_for_pid returns KERN_FAILURE(5)
                          with sudo    → task_for_pid returns 0 (success)
```

`task_for_pid` with root does **not** show a TCC prompt. Only the `get-task-allow` entitlement path
does, and this code never uses it.

### 2.2 The agent, and what it costs

Anomaly is an injected dylib — it has no UI host and must never prompt for a password itself.

AuroraDrive already installs root LaunchDaemons through **one** password prompt
(`Sources/AuroraDrive/Core/PrivilegePill.swift:327-437`, `installScript`). The approved design adds
a **third** daemon to that same script, so the user still types the password once.

> **Security cost — state this in your report, do not bury it.**
> A root-level memory-read channel with weak authentication is a local backdoor: any local
> process could use it to read any process's memory. The design **must** enforce all three:
> 1. peer must be the signed AuroraDrive process (code-signature check)
> 2. target pid must be on a whitelist (the game only)
> 3. write operations require a separate authorisation from read operations

If you cannot implement all three, implement read-only and say so explicitly.

### 2.3 Red lines that still hold

| Red line | Status |
| --- | --- |
| Do not re-sign the game binary | **Still in force.** `task_for_pid` + `thread_suspend` never touches the on-disk file. |
| Do not write game saves | **Still in force** |
| Do not use the network | **Still in force** |

---

## 3. Part A — AuroraDrive side (Swift repo, NOT Anomaly)

Working dir: `/Users/dupi/Desktop/自动驾驶系统`

**File you own:** `Sources/AuroraDrive/Core/PrivilegePill.swift` — `installScript` only
(lines 327–437).

### 3.1 What the script does today

```
:335  # ── 1. BPF 权限守护 ──        writes aurora-bpf-setup.sh + plist
:383  # ── 2. 性能提权守护 ──       writes aurora-priority.sh + plist
:418  # ── 3. 安装并加载 ──         plutil -lint, install, launchctl bootout/bootstrap
:430  # ── 4. 立即生效一次 ──       chmod 666 /dev/bpf*
```

### 3.2 What to add

Insert a **new section between current §2 and §3**, and extend the loops in §3.

**a) The agent script** — write it to `$stage_dir/aurora-anomaly-agent.sh`, installed to
`/usr/local/bin/`, running as root via a new LaunchDaemon `com.aurora.anomaly-agent`.

**b) IPC transport: use a UNIX domain socket.**

- Path: `/private/var/run/aurora-anomaly-agent.sock`
- `SOCK_STREAM`, `AF_UNIX`
- Socket file created `root:wheel`, mode `0600` — this alone restricts access to root, which is
  the first line of defence
- Daemon listens, accepts one connection at a time, handles request → response, loops

**c) Protocol.** Define it as a small fixed binary header + a payload. It must be versioned
because both sides live in different repos. Suggested:

```
struct Request {
    uint32_t magic;      // 'AAG1'
    uint16_t version;    // 1
    uint16_t op;         // 1=ping, 2=task_for_pid, 3=read, 4=suspend, 5=resume, 6=threads
    int32_t  pid;
    uint64_t address;
    uint64_t size;
    uint64_t thread_id;
};
struct Response {
    uint32_t magic;
    uint32_t status;     // 0=ok, otherwise errno or custom code
    uint64_t value;      // pid / thread count / bytes read
    uint8_t  data[];     // for op=3
};
```

Keep it **little-endian, fixed-width, no pointers** — both sides are arm64 little-endian so no
byte swapping is needed, but document the assumption.

**d) Authentication — all three, per §2.2.** Minimum viable implementation:

1. `SO_PEERCRED` (macOS: `getpeereid()` on the accepted socket) → get peer `uid`/`gid`.
   Reject unless uid matches the console user.
2. `proc_pidpath()` on the peer pid → path must be the AuroraDrive app bundle.
3. Verify the peer's code signature with `SecCodeCreateWithPID` + `SecCodeCheckValidity`
   against the AuroraDrive designated requirement. If the Security framework check is too heavy
   for a shell script, **say so and implement at least 1 + 2**, and report it as a gap.
4. Whitelist: only allow `pid` values whose `proc_pidpath` ends with
   `/异环.app/Contents/MacOS/异环` (accept both `异环.app` and `异环_nosandbox.app`).

**e) Language.** The existing daemons are `/bin/bash` loops. A root memory-reading socket server
in bash is a bad idea. **Write the agent in C or C++ and compile it at install time** — but the
script runs on the user's machine with only CommandLineTools available, so
`xcrun clang` must work. Verify that assumption and report it.

If compiling at install time is unacceptable, the alternative is a pre-built binary shipped in
the app bundle — that changes the signing story. **Do not choose silently: report your choice
with the trade-off.**

### 3.3 Where the Anomaly client lives

Not your file: `src/platform/macos/` in the Anomaly repo. See Part B.

---

## 4. Part B — Anomaly side (C++)

Working dir: `/Users/dupi/Desktop/自动驾驶系统/Anomaly`

**Files you own:**
- `src/platform/macos/privilege_agent_client.cpp` (new)
- `src/platform/macos/privilege_agent_client.hpp` (new)
- `src/platform/macos/module.cpp` — **only** the cross-process refusal paths
- `cmake/anomaly_macos.cmake` — add the new source to the platform target

### 4.1 Client surface

Expose the operations `manual_map.cpp` needs:

```cpp
namespace anomaly::platform::macos {
    bool AgentAvailable();
    bool AgentTaskForPid(std::uint32_t pid, std::uint64_t& task_port_out);
    bool AgentReadMemory(std::uint32_t pid, std::uint64_t address, void* buffer, std::size_t size,
                         std::size_t& bytes_read);
    bool AgentSuspendThread(std::uint32_t pid, std::uint64_t thread_id);
    bool AgentResumeThread(std::uint32_t pid, std::uint64_t thread_id);
}
```

Failures must return `false` and set a diagnostic that says **which** precondition failed
(socket missing / permission denied / refused by daemon / bad response). Do not collapse them
into one error.

### 4.2 `SuspendThread` / `ResumeThread` in the compat layer

They must ultimately resolve to the agent when the target is another process. Two options:

**Option A (preferred):** implement `SuspendThread(HANDLE)` / `ResumeThread(HANDLE)` in
`win32_compat.hpp`'s `THREAD PROCESS LOCK` section — but they need to know *which pid* the
handle belongs to. If the existing `ThreadHandle` type in `module.hpp` does not carry a pid,
Option A cannot work cleanly.

**Option B:** implement them in `src/platform/macos/module.cpp` next to `OpenThread`, where the
pid is known, and have the compat header forward to them.

**Read `src/platform/macos/module.hpp` first and choose based on what `ThreadHandle` actually
holds.** Report which option and why.

### 4.3 Fix the wrong comment in `module.cpp`

`module.cpp:38-44` states a causally false reason for refusing cross-process. When you make
cross-process work through the agent, update that comment to describe the **actual** rule:
"cross-process requires the root agent; direct `task_for_pid` from the app is refused because it
needs root and this process does not have it."

Do not remove the refusal path for the no-agent case — it should still fail, but with an accurate
message.

---

## 5. Verification

This task **cannot** be verified end-to-end without a real injection, which requires the game and
root authorisation. Be explicit about what you did and did not verify.

```bash
cd "/Users/dupi/Desktop/自动驾驶系统/Anomaly"
export DEVELOPER_DIR=/Library/Developer/CommandLineTools

# Anomaly side compiles
/usr/bin/clang++ -std=c++20 -arch arm64 \
  -isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk \
  -mmacosx-version-min=14.0 -fsyntax-only \
  -I build-macos/generated/sdk-build/include -I include -I src/platform/macos -I . \
  src/platform/macos/privilege_agent_client.cpp

cmake --build --preset macos-arm64
./build-macos/anomaly_probe_selftest; echo "exit=$?"
```

```bash
# Swift side still compiles
cd "/Users/dupi/Desktop/自动驾驶系统"
xcodebuild -project Sources/AuroraDrive/*.xcodeproj -scheme AuroraDrive build 2>&1 | tail -20
# (or whatever the project's build command is — read the repo first, do not guess)
```

**What you must NOT do**: do not run `sudo`, do not install the daemon, do not actually call
`task_for_pid` on the game. Building the code is the deliverable; activating it is a separate
user-authorised step.

**Report clearly:** "code built, daemon not installed, injection not attempted."

---

## 6. Deliver

`macos-port/results/w4-suspend-resume-agent.md`:
1. AuroraDrive: exact diff of `installScript`, the agent source, the protocol spec.
2. Authentication: which of the three checks you implemented, which you did not, and why.
3. Anomaly: client files, the `ThreadHandle` decision (Option A vs B) with the evidence.
4. **Unverified list**: everything not tested and what would be needed.
5. Security note: restate the backdoor risk in one paragraph.

## 7. Do not

- Do not run sudo or install anything.
- Do not prompt the user for a password.
- Do not create a root daemon that accepts requests from any local process.
- Do not make `SuspendThread` silently succeed.
- Do not re-sign the game binary.
- Do not create a `LocalFree`-style no-op for these — they are the injection mechanism.
