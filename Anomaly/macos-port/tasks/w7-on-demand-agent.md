# Task W7 — Convert root agent to on-demand launch (user decision 2)

Read `macos-port/tasks/00-SHARED-PREMISES.md` first (for the general rules), then this file.

## The decision (already made by the user — implement it, do not re-litigate)

The root daemon `com.aurora.anomaly-agent` currently installs as `RunAtLoad` + `KeepAlive`
resident. **The user has decided it must become on-demand.**

Reason: this daemon's capability is "read any process's memory as root". It should not idle
permanently on the user's machine. Attack surface goes from permanently-open to briefly-open.

## Current state (verify before changing)

`Sources/AuroraDrive/Core/PrivilegePill.swift` — inside `installScript`, the plist written for
`com.aurora.anomaly-agent` contains (around line 926-935):

```xml
<key>ProgramArguments</key> ...
<key>RunAtLoad</key>
<key>KeepAlive</key>
```

Confirm the exact lines. The script installs three daemons:
`com.aurora.bpf-setup`, `com.aurora.priority`, `com.aurora.anomaly-agent`.
**Only the anomaly-agent one changes.** The other two keep their current residency — they are
different risks (BPF device permissions, renice) and the user did not ask to change them.

## What "on-demand" means for a LaunchDaemon — pick correctly and justify

There are three mechanisms, and they are NOT equivalent:

1. **`launchctl kickstart` on demand** — the daemon is loaded but not running until someone asks.
   `launchctl kickstart -k system/com.aurora.anomaly-agent` starts it once.
   Simplest, but requires the caller to have permission to kickstart a system daemon
   (non-root cannot). **Likely insufficient for our client**, which runs as the console user.

2. **`Sockets` key with `SockPathName`** — launchd itself owns the listening socket, and starts
   the daemon **only when a connection arrives**. This is the canonical macOS idiom for
   on-demand privileged services. The daemon receives the socket as a file descriptor.
   **This is probably what we want**, because the client (injected dylib, console user) just
   connects to a path, and launchd does the spawning.

3. **`KeepAlive` + `ProcessType` throttling** — not on-demand. Reject.

**Determine which is correct by reading what launchd actually supports**, and write the reasoning
into your report. Do not guess. If `Sockets` requires the socket path to be launched-managed
(which changes the current client's assumptions), say exactly what changes on the client side.

## The subtlety that will bite you

`src/platform/macos/privilege_agent_client.cpp` (built by W4) currently connects to a socket at
`/private/var/run/aurora-anomaly-agent.sock` that **the daemon creates itself**.

If you move to launchd-managed `Sockets`, **launchd creates the socket, not the daemon**. Then:
- the daemon must accept an inherited fd instead of calling `bind()`/`listen()`
- the daemon must not `unlink()` the path on exit (launchd owns it)
- the client's connect path stays the same (good), but
- **the ownership/mode of the socket changes**: launchd creates it, so you must set it via the
  `Sockets` dictionary (`SockPathMode` etc.), and the earlier W4 design decision (chown to console
  user, mode 0600, access control by peer checks) must be preserved *somehow*.
  **If launchd cannot express "owned by console user", the peer-verification checks become the
  only gate — confirm they are still adequate, and say so.**

W4's peer verification (uid + executable path + code signature + pid whitelist) must remain
intact. If on-demand launch breaks any of those checks, report it as a blocker rather than
weakening the check.

## Files you own
- `Sources/AuroraDrive/Core/PrivilegePill.swift` — the `installScript` plist block for
  `com.aurora.anomaly-agent` **only**
- the embedded agent C source inside that same file — **only** the parts that must change to
  accept an inherited socket fd instead of binding its own (if you choose mechanism 2)

## Files you must NOT touch
- `src/platform/macos/privilege_agent_client.cpp/.hpp` — if the client needs a change, **report
  it**, do not edit. (Another worker may be editing that area.)
- Any other part of `PrivilegePill.swift` (the bpf/priority daemon blocks, the Swift class body).
- `src/launcher/*`, `win32_compat.hpp`.

## Verification
- Extract the modified `installScript` from the Swift file and check it: `bash -n` exit 0,
  `plutil -lint` on the generated plist passes.
- Show the final plist XML in your report.
- **`swift build --target AuroraDrive` must pass** (there is no .xcodeproj; it is SwiftPM).
- Do NOT install the daemon. Do NOT run sudo. Do NOT test with a real connection.

## Deliverable
`macos-port/results/w7-on-demand-agent.md`:
1. Which launchd mechanism you chose and why (with evidence that it is supported)
2. The final plist, full XML
3. What changed in the agent source, if anything
4. Whether the four peer checks survive, or what breaks
5. What the client would have to change (reported, not done)
