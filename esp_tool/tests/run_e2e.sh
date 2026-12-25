#!/bin/bash
# ============================================================================
#  run_e2e.sh — ESP 链路合成端到端验证（不需要游戏、不需要 sudo、不开窗口）
#
#  真实代码路径：
#    合成 JSON → esp_publish（C++）→ /aurora_esp_v1 共享内存
#              → EspIpc.swift 的 EspChannelReader.readFrame（真实产品读端）
#    同时用 C++ 原始字节检查器独立核对契约字段。
#
#  全部夹具都是合成的（synthetic），不能当作真实游戏数据证据。
#  运行时会使用/重建生产通道 /aurora_esp_v1；不要与真实发布器同时跑。
# ============================================================================
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TOOL="$ROOT/esp_tool"
WORK=$(mktemp -d /tmp/esp_tool_e2e.XXXXXX)
mkdir -p "$WORK/modulecache"
PUB=""
FAILS=0

cleanup() {
    if [ -n "${PUB:-}" ] && kill -0 "$PUB" 2>/dev/null; then
        kill "$PUB" 2>/dev/null || true
        wait "$PUB" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

section() { printf '\n=== %s ===\n' "$*"; }
pass() { printf '  [e2e PASS] %s\n' "$*"; }
fail() { printf '  [e2e FAIL] %s\n' "$*"; FAILS=$((FAILS + 1)); }

stop_publisher() {
    if [ -n "${PUB:-}" ]; then
        kill "$PUB" 2>/dev/null || true
        wait "$PUB" 2>/dev/null || true
        PUB=""
    fi
}

# ── 1. 从源码构建 ──────────────────────────────────────────────────────────
section "build esp_read + esp_publish"
(cd "$TOOL" && bash build.sh)

section "build headless Swift consumer (real EspIpc.swift, no window)"
clang -c -O2 -I "$ROOT/Sources/ShmBridge/include" "$ROOT/Sources/ShmBridge/shm_bridge.c" \
    -o "$WORK/shm_bridge.o"
swiftc -swift-version 5 -parse-as-library -emit-module -emit-object \
    -module-name AuroraNextUI -package-name aurora.esp.e2e \
    -module-cache-path "$WORK/modulecache" \
    -o "$WORK/AuroraNextUI.o" -emit-module-path "$WORK/AuroraNextUI.swiftmodule" \
    "$ROOT/Sources/NextUI/AnomalyShm.swift"
swiftc -O -swift-version 5 -parse-as-library -package-name aurora.esp.e2e \
    -module-cache-path "$WORK/modulecache" \
    -I "$ROOT/Sources/ShmBridge/include" -I "$WORK" \
    "$ROOT/Sources/AuroraDrive/Core/EspIpc.swift" \
    "$ROOT/Sources/AuroraDrive/Core/AuroraFlags.swift" \
    "$TOOL/tests/esp_ipc_probe.swift" \
    "$WORK/AuroraNextUI.o" "$WORK/shm_bridge.o" -o "$WORK/esp_ipc_probe"
clang++ -std=c++17 -Wall -Wextra -O2 -o "$WORK/esp_shm_contract_check" \
    "$TOOL/tests/esp_shm_contract_check.cpp"
PROBE="$WORK/esp_ipc_probe"
CHECK="$WORK/esp_shm_contract_check"
pass "both C++ tools + real Swift reader built"

# ── 2. 合成夹具 ────────────────────────────────────────────────────────────
python3 - "$WORK" <<'PY'
import json, os, sys
work = sys.argv[1]
def write(name, obj):
    open(os.path.join(work, name), "w", encoding="utf-8").write(json.dumps(obj, ensure_ascii=False, indent=1))
fresh = {
    "reflectionReady": True, "cameraValid": True, "invalid": False,
    "entities": [
        {"x": 0.125, "y": 0.25, "w": 0.5, "h": 0.125,
         "r": 255, "g": 80, "b": 80, "a": 230, "category": 2,
         "label": "测试 \"NPC\" 🚗"},
        {"x": 0.625, "y": 0.5, "w": 0.25, "h": 0.25,
         "r": 0, "g": 200, "b": 255, "a": 255, "category": 1, "label": "car-02"},
    ],
}
write("fresh.json", fresh)
write("stale.json", fresh)
cam = json.loads(json.dumps(fresh)); cam["cameraValid"] = False
write("camera_invalid.json", cam)
write("empty_ok.json", {"reflectionReady": True, "cameraValid": True, "entities": []})
write("bad_type.json", {"reflectionReady": True, "cameraValid": True, "entities": [
    {"x": "oops", "y": 0.1, "w": 0.1, "h": 0.1, "label": "bad"}]})
write("bad_nonfinite.json", {"reflectionReady": True, "cameraValid": True, "entities": [
    {"x": 1e999, "y": 0.1, "w": 0.1, "h": 0.1, "label": "bad"}]})
write("bad_color.json", {"reflectionReady": True, "cameraValid": True, "entities": [
    {"x": 0.1, "y": 0.1, "w": 0.1, "h": 0.1, "r": 300, "label": "bad"}]})
write("bad_trailing.json", {"reflectionReady": True, "cameraValid": True, "entities": []})
with open(os.path.join(work, "bad_trailing.json"), "a", encoding="utf-8") as f:
    f.write(" garbage")
write("too_many.json", {"reflectionReady": True, "cameraValid": True, "entities": [
    {"x": 0.1, "y": 0.1, "w": 0.01, "h": 0.01} for _ in range(257)]})
PY
touch "$WORK/stale.json"
touch -t 202001010000 "$WORK/stale.json"

# ── 3. 新鲜帧：真实写端 → 真实 Swift 读端 ──────────────────────────────────
section "fresh synthetic frame: real esp_publish -> shm -> real EspIpc.readFrame"
"$TOOL/esp_publish" --json "$WORK/fresh.json" --loop --seconds 30 --max-age 30 \
    >"$WORK/fresh.pub.out" 2>"$WORK/fresh.pub.err" &
PUB=$!
sleep 0.5
set +e
"$PROBE" --seconds 5 --expect-count 2 --expect-invalid 0 --expect-reflection 1 \
    --expect-collision 0 --expect-stale 0 --expect-label $'测试 "NPC" 🚗' \
    --expect-first-x 0.125 --expect-first-y 0.25 --expect-first-w 0.5 --expect-first-h 0.125 \
    >"$WORK/fresh.probe.out" 2>&1
PROBE_RC=$?
set -e
cat "$WORK/fresh.probe.out"
[ "$PROBE_RC" -eq 0 ] && pass "Swift EspIpc.readFrame matched normalized/escaped-label fixture" \
    || fail "fresh probe expectations (rc=$PROBE_RC)"
if "$CHECK" --expect-count 2 --expect-invalid 0 --expect-collision 0 --max-age 1.0 \
    >"$WORK/fresh.raw.out" 2>&1; then
    grep -E '^HEADER|^ENTITY' "$WORK/fresh.raw.out" | head -4
    pass "raw shm bytes satisfy v1 contract (count=2, invalid=0, collision=0, fresh heartbeat)"
else
    cat "$WORK/fresh.raw.out"; fail "raw contract check"
fi
stop_publisher

# ── 4. 运行中过期：同一发布器把 mtime 老化后改发 invalid ────────────────────
section "staleness while looping: fresh frame then invalid after --max-age"
touch "$WORK/fresh.json"
"$TOOL/esp_publish" --json "$WORK/fresh.json" --loop --seconds 30 --max-age 1.0 \
    >"$WORK/age.pub.out" 2>"$WORK/age.pub.err" &
PUB=$!
sleep 0.4
set +e
"$PROBE" --seconds 3 --expect-count 2 --expect-invalid 0 --expect-reflection 1 \
    >"$WORK/age_fresh.probe.out" 2>&1
AGE_FRESH_RC=$?
sleep 1.3
"$PROBE" --seconds 3 --expect-count 0 --expect-invalid 1 \
    >"$WORK/age_stale.probe.out" 2>&1
AGE_STALE_RC=$?
set -e
cat "$WORK/age_fresh.probe.out"
cat "$WORK/age_stale.probe.out"
[ "$AGE_FRESH_RC" -eq 0 ] && [ "$AGE_STALE_RC" -eq 0 ] \
    && pass "same publisher: fresh invalid=0/count=2 -> stale invalid=1/count=0" \
    || fail "mid-loop staleness transition (fresh=$AGE_FRESH_RC stale=$AGE_STALE_RC)"
grep -q "已过期" "$WORK/age.pub.err" && pass "publisher logged staleness to stderr (rate-limited)" \
    || fail "stale diagnostic missing"
stop_publisher

# ── 5. 预置过期 JSON（mtime 2020）─────────────────────────────────────────
section "backdated (mtime 2020) JSON is never published as valid boxes"
"$TOOL/esp_publish" --json "$WORK/stale.json" --loop --seconds 30 --max-age 1.0 \
    >"$WORK/stale.pub.out" 2>"$WORK/stale.pub.err" &
PUB=$!
sleep 0.4
set +e
"$PROBE" --seconds 3 --expect-count 0 --expect-invalid 1 >"$WORK/stale.probe.out" 2>&1
STALE_RC=$?
set -e
cat "$WORK/stale.probe.out"
[ "$STALE_RC" -eq 0 ] && pass "stale JSON yields invalid=1 count=0 (no stale boxes)" \
    || fail "stale JSON probe (rc=$STALE_RC)"
grep -q "已过期" "$WORK/stale.pub.err" && pass "stale JSON logged" || fail "stale log missing"
stop_publisher

# ── 6. 畸形 JSON：解析失败 → invalid 帧 + 计数 ──────────────────────────────
for NAME in bad_type bad_nonfinite bad_color bad_trailing too_many; do
    section "malformed JSON: $NAME -> invalid frame + parse-failure diagnostics"
    "$TOOL/esp_publish" --json "$WORK/$NAME.json" --loop --seconds 30 --max-age 30 \
        >"$WORK/$NAME.pub.out" 2>"$WORK/$NAME.pub.err" &
    PUB=$!
    sleep 0.4
    set +e
    "$PROBE" --seconds 3 --expect-count 0 --expect-invalid 1 \
        >"$WORK/$NAME.probe.out" 2>&1
    RC=$?
    set -e
    cat "$WORK/$NAME.probe.out"
    [ "$RC" -eq 0 ] && pass "$NAME rejected -> invalid=1 count=0 (never old data)" \
        || fail "$NAME probe (rc=$RC)"
    if grep -q "解析失败" "$WORK/$NAME.pub.err"; then
        head -1 "$WORK/$NAME.pub.err"
        pass "$NAME parse failure visible in stderr counter"
    else
        cat "$WORK/$NAME.pub.err"; fail "$NAME parse failure not logged"
    fi
    stop_publisher
done

# ── 7. 相机无效 / 合法空实体 ───────────────────────────────────────────────
section "cameraValid=false -> invalid flag (count 0), reflectionReady preserved"
"$TOOL/esp_publish" --json "$WORK/camera_invalid.json" --loop --seconds 30 --max-age 30 \
    >"$WORK/cam.pub.out" 2>"$WORK/cam.pub.err" &
PUB=$!
sleep 0.4
set +e
"$PROBE" --seconds 3 --expect-count 0 --expect-invalid 1 --expect-reflection 1 \
    >"$WORK/cam.probe.out" 2>&1
CAM_RC=$?
set -e
cat "$WORK/cam.probe.out"
[ "$CAM_RC" -eq 0 ] && pass "camera invalid -> invalid=1 count=0 reflection=1" \
    || fail "camera invalid probe (rc=$CAM_RC)"
stop_publisher

section "empty but valid entity list -> invalid=0 count=0 reflection=1"
"$TOOL/esp_publish" --json "$WORK/empty_ok.json" --loop --seconds 30 --max-age 30 \
    >"$WORK/empty.pub.out" 2>"$WORK/empty.pub.err" &
PUB=$!
sleep 0.4
set +e
"$PROBE" --seconds 3 --expect-count 0 --expect-invalid 0 --expect-reflection 1 \
    >"$WORK/empty.probe.out" 2>&1
EMPTY_RC=$?
set -e
cat "$WORK/empty.probe.out"
[ "$EMPTY_RC" -eq 0 ] && pass "empty valid frame is distinct from invalid" \
    || fail "empty valid probe (rc=$EMPTY_RC)"
stop_publisher

# ── 8. --loop --seconds 不再被忽略（旧代码此处会永不退出）──────────────────
section "--loop --seconds 1 exits after ~1s with code 0"
touch "$WORK/fresh.json"
START=$(python3 -c 'import time; print(time.monotonic())')
set +e
"$TOOL/esp_publish" --json "$WORK/fresh.json" --loop --seconds 1 --max-age 30 \
    >"$WORK/seconds.out" 2>"$WORK/seconds.err"
SECONDS_RC=$?
set -e
END=$(python3 -c 'import time; print(time.monotonic())')
ELAPSED=$(python3 -c "print(round(float('$END')-float('$START'), 2))")
tail -1 "$WORK/seconds.out"
if [ "$SECONDS_RC" -eq 0 ] && python3 -c "import sys; e=float('$ELAPSED'); sys.exit(0 if 0.8 <= e <= 3.5 else 1)"; then
    pass "--loop --seconds 1 honored (elapsed ${ELAPSED}s, rc=0)"
else
    fail "--loop --seconds 1 (rc=$SECONDS_RC elapsed=${ELAPSED}s)"
fi

# ── 9. esp_read 的 CLI（不触发任何进程内存访问：--help / 参数校验）──────────
section "esp_read CLI: --help and argument validation (no task_for_pid call)"
if "$TOOL/esp_read" --help | grep -q -- "--json \[输出路径\]"; then
    pass "esp_read --help documents --json / --viewport"
else
    fail "esp_read --help missing --json documentation"
fi
set +e
"$TOOL/esp_read" >/dev/null 2>&1; NOARG_RC=$?
"$TOOL/esp_read" not-a-pid --json >/dev/null 2>&1; BADPID_RC=$?
"$TOOL/esp_read" 123 --viewport nonsense >/dev/null 2>&1; BADVP_RC=$?
"$TOOL/esp_publish" --max-age 0 >/dev/null 2>&1; BADAGE_RC=$?
set -e
[ "$NOARG_RC" -eq 1 ] && [ "$BADPID_RC" -eq 1 ] && [ "$BADVP_RC" -eq 1 ] && [ "$BADAGE_RC" -eq 1 ] \
    && pass "invalid CLI inputs rejected with exit 1 (no args / bad pid / bad viewport / bad max-age)" \
    || fail "CLI validation codes: noarg=$NOARG_RC badpid=$BADPID_RC badvp=$BADVP_RC badage=$BADAGE_RC"

printf '\n==== e2e summary: %s ====\n' "$([ "$FAILS" -eq 0 ] && echo 'ALL PASS' || echo "$FAILS FAILURE(S)")"
exit "$([ "$FAILS" -eq 0 ] && echo 0 || echo 1)"
