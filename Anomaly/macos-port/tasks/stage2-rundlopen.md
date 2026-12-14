# Stage 2 — `RunDlopen`: protocol spec + work split

**This doc is the contract between three workers. Do not deviate; if you must, report why.**

Read first: `00-SHARED-PREMISES.md`, `windows-h-tradeoffs.md` §23, §26 (esp. §26.7 W12 rules, §26.8 W14 module).
Read also: `results/w12-loader-lock.md` (carrier rules), `results/w14-stub-module.md` (trampoline API).

---

## 1. Goal

Add ONE agent operation: `RunDlopen(pid, path)` — make the whitelisted target process `dlopen(path)`, and return the handle or the error.

This is the last piece needed for runtime hot-load (the contractually required mode). Everything below is in service of that single op.

## 2. Wire protocol — version bump to 2 (both sides must change together)

`AAG_VERSION` becomes **2**. A v1 request gets `EPROTONOSUPPORT` (already implemented — verify it still works).

```c
/* 552 bytes, 8-byte aligned */
struct aag_request {
    uint32_t magic;      /* AAG_MAGIC */
    uint16_t version;    /* AAG_VERSION = 2 */
    uint16_t op;
    int32_t  pid;
    uint64_t address;
    uint64_t size;
    uint64_t thread_id;
    char     path[512];  /* NEW: NUL-terminated UTF-8, used only by RUN_DLOPEN */
};                       /* 40 + 512 = 552 */

/* 24 bytes, 8-byte aligned */
struct aag_response {
    uint32_t magic;
    uint32_t status;     /* 0 = ok, else errno or custom */
    uint64_t value;      /* RUN_DLOPEN: dlopen handle, or 0 on failure */
    uint32_t stage;      /* NEW: 0 = ok; else WHICH STEP failed (see §4) */
    uint32_t reserved;   /* 0 */
};                       /* 24 */
```

Both sides MUST `static_assert(sizeof(...) == 552)` / `== 24`.
Both little-endian; no byte-order conversion (same arch).

### 2.1 Why `stage` exists
Without it, a failed `RunDlopen` is indistinguishable from "game crashed" vs "carrier selection failed" vs "task_for_pid denied". That ambiguity would cost days in live debugging. `stage` is the single highest-value diagnostic field in this protocol.

## 3. New op

```c
AAG_OP_RUN_DLOPEN = 7,
```

**Authorization:** this op changes target-process state, so it is gated by the existing `g_allow_state_change` flag — exactly like SUSPEND/RESUME. Do **not** invent a new gate. Note for the record: the installed plist currently does NOT pass `--allow-state-change`, so this op returns `EACCES` until that policy is decided. That is correct and intentional; the decision is not yours.

Path validation (reject before any privileged action):
- empty → `EINVAL`
- not NUL-terminated within 512 → `EINVAL`
- `strlen >= 512` → `EINVAL`
- reject anything containing `..` after a literal prefix match is not enough — instead require the path to end in `.dylib` and be absolute. Report your reasoning.

## 4. Stage codes (use these exact values)

| stage | meaning |
| --- | --- |
| 0 | success |
| 1 | argument rejected |
| 2 | target pid not whitelisted |
| 3 | `task_for_pid` failed |
| 4 | thread enumeration failed |
| 5 | no usable carrier found |
| 6 | carrier suspend failed |
| 7 | `thread_get_state` failed |
| 8 | target allocation failed |
| 9 | trampoline build / write / protect failed |
| 10 | `thread_set_state` failed |
| 11 | resume failed |
| 12 | stub result timeout (stub never completed) |
| 13 | dlopen returned NULL inside target |
| 14 | cleanup failed |

## 5. Work split — three workers, disjoint files

### W15 — agent side (C, inside `PrivilegePill.swift` heredoc)
**Owns:** the embedded agent C only.
Implements: wire v2 (`aag_request`/`aag_response` extension), `AAG_OP_RUN_DLOPEN`, and the full internal sequence:
`task_for_pid` → enumerate threads → carrier selection (W12 rules, verbatim) → allocate 3×16 KiB in **target** task → build trampoline (reuse W14's layout constants) → write → `mach_vm_protect` R-X → `sys_icache_invalidate` → `thread_set_state`(pc=trampoline, lr=post-svc pc) → resume → poll result slot with timeout → deallocate → return.

**Must also solve, and document:**
- Resolving `dlopen`'s address **in the target**. Since both processes share the dyld shared cache, likely the same address; **prove or refute** it rather than assuming. If they can differ, say how you detect it.
- Cross-process instruction-cache validity (W6 §10.6 UNKNOWN #1). State what you did and what is unproven.

### W16 — client side (C++)
**Owns:** `src/platform/macos/privilege_agent_client.{hpp,cpp}` only.
Implements: `AgentRunDlopen(pid, path, handle_out, error_out)` with the v2 structs, plus `stage` propagation into the existing diagnostic string.
**Do not** touch the agent C. If the spec seems wrong, report — do not "fix" it unilaterally.
Add a compile-time assert that the client's structs match the documented sizes.

### W17 — synthetic target + end-to-end harness
**Owns:** a new test target under `.local/w17/` (git-ignored) — **not** repo source.
Builds:
1. A small target program that (a) blocks several threads in real syscalls, (b) records its own state so you can detect corruption, (c) stays alive.
2. A harness that drives `RunDlopen` against **that program**, never the game.

This is how Stage 2 gets validated without touching the game.

## 6. Hard constraints (all workers)

- **Never touch the game process.** Not even read. The game is for a later, user-authorized step.
- **No `sudo`.** The agent needs root to *run*, but building/compiling/testing must not require it. If a test needs root to be meaningful, say so — do not run it.
- No `git commit`, no `git add`, no `.bak`, no network, no `thread_local`.
- Verify by running. Paste raw output. Never "should work".
- `cmake --build --preset macos-arm64` must stay exit 0; `./build-macos/anomaly_probe_selftest` must stay 19 groups / `SELFTEST PASS` / exit 0.
- `swift build --target AuroraDrive` must stay exit 0 (SwiftPM; **ignore** any `error: Build failed` from a stale/background invocation — re-run and read the exit code).

## 7. What "done" means for Stage 2

Not "injects into the game". Done means:
- `RunDlopen` exists on both sides, wire v2 consistent, both build
- W17's harness demonstrates: against **our own** target process, with the agent started **by us with root**, `RunDlopen` loads a test dylib and the target's own thread continues correctly afterwards
- Every failure path returns the right `stage`
- Anything requiring the real game is explicitly listed as unverified
