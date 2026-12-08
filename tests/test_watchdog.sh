#!/bin/sh
# warp-watchdog: a restart of the same endpoint does not help when the path to that endpoint is
# dead (08.12.2026, 33 restarts in 2 h 43 min). After WARP_WATCHDOG_RESCAN_AFTER restarts in a row
# without a healthy check in between, the watchdog asks warp-manager for a recovery with an
# endpoint rescan; a healthy check resets the count. Runs the real watchdog against mocks.

set -eu

root_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d /tmp/warp-watchdog-test.XXXXXX)
trap 'rm -rf "$work"' EXIT
fail=0

mkdir -p "$work/bin" "$work/sys/wtest" "$work/state"
: >"$work/sys/wtest/tun_flags"
cat >"$work/common.sh" <<'EOF'
warp_operation_busy() { return 1; }
EOF
cat >"$work/bin/uci" <<'EOF'
#!/bin/sh
case "$*" in
*actual_interface*) echo wtest ;;
*actual_backend*) echo amneziawg ;;
esac
EOF
# handshake always fresh, no received bytes: only the ping decides the data plane
cat >"$work/bin/awgctl" <<'EOF'
#!/bin/sh
case "$3" in
last_handshake_time_sec) date +%s ;;
*) echo 0 ;;
esac
EOF
# ping succeeds while $MOCK/healthy holds a positive count, one success per call
cat >"$work/bin/ping" <<'EOF'
#!/bin/sh
n=$(cat "$MOCK/healthy" 2>/dev/null || echo 0)
[ "$n" -gt 0 ] || exit 1
echo $((n - 1)) >"$MOCK/healthy"
exit 0
EOF
# warp-manager: records the action; in scenario "flaky" the first recovery gives one healthy check
cat >"$work/bin/manager" <<'EOF'
#!/bin/sh
echo "$1" >>"$MOCK/calls"
if [ "${SCENARIO:-}" = flaky ] && [ "$(wc -l <"$MOCK/calls")" -eq 1 ]; then echo 1 >"$MOCK/healthy"; fi
case "$1" in
recover) echo '{"ok":true,"code":"recovered","interface":"wtest"}' ;;
recover-rescan) echo '{"ok":true,"code":"rescanned","interface":"wtest"}' ;;
*) echo '{"ok":false,"code":"invalid_action"}' ;;
esac
EOF
cat >"$work/bin/logger" <<'EOF'
#!/bin/sh
shift 2; [ "${1:-}" = -- ] && shift; echo "$*" >>"$MOCK/log"
EOF
chmod 755 "$work/bin/"*

run_scenario() { # name calls-wanted expected
    name=$1; want=$2; expected=$3
    MOCK="$work/$name"; mkdir -p "$MOCK"; : >"$MOCK/calls"
    MOCK="$MOCK" SCENARIO="$name" PATH="$work/bin:$PATH" \
    WARP_COMMON_LIB="$work/common.sh" WARP_STATE_DIR="$work/state" WARP_LOCK_DIR="$work/nolock" \
    WARP_UCI_BIN="$work/bin/uci" WARP_AWG_CTL_BIN="$work/bin/awgctl" WARP_MANAGER_BIN="$work/bin/manager" \
    WARP_PING_BIN="$work/bin/ping" WARP_SYS_NET="$work/sys" WARP_WATCHDOG_INTERVAL=0 \
    WARP_WATCHDOG_RECOVERY_PAUSE=0 WARP_WATCHDOG_RESCAN_AFTER=2 \
        sh "$root_dir/root/usr/libexec/warp-watchdog" &
    pid=$!
    i=0
    while [ "$(wc -l <"$MOCK/calls")" -lt "$want" ] && [ "$i" -lt 200 ]; do sleep 0.1; i=$((i + 1)); done
    kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
    got=$(head -n "$want" "$MOCK/calls" | tr '\n' ' ' | sed 's/ $//')
    if [ "$got" = "$expected" ]; then echo "PASS $name: $got"
    else echo "FAIL $name: expected [$expected] got [$got]"; fail=1; fi
}

# dead path: two plain restarts, then a rescan; the count starts again after it
run_scenario dead 6 "recover recover recover-rescan recover recover recover-rescan"
# a healthy check after the first restart resets the count
run_scenario flaky 4 "recover recover recover recover-rescan"

grep -q 'rescanning for another endpoint' "$work/dead/log" && echo "PASS rescan is logged" ||
    { echo "FAIL rescan is not logged"; fail=1; }
grep -q 'restarting the current endpoint' "$work/dead/log" && echo "PASS restart is still logged" ||
    { echo "FAIL restart is not logged"; fail=1; }

# A stale error stays in /etc/warp/last_error after the tunnel works again, and the panel shows
# «error» for days (08.12.2026: 12 routers, errors from 17.11-08.12). A healthy check clears an
# error older than WARP_WATCHDOG_ERROR_CLEAR_AFTER; a fresh error, rollback_failed and an error
# on a dead data plane stay.
run_clear() { # name healthy-checks error-code age-seconds expected(gone|kept)
    name=$1; healthy=$2; code=$3; age=$4; expected=$5
    MOCK="$work/$name"; mkdir -p "$MOCK/state"; : >"$MOCK/calls"
    echo "$healthy" >"$MOCK/healthy"
    echo "$code" >"$MOCK/state/last_error"
    touch -d "@$(( $(date +%s) - age ))" "$MOCK/state/last_error"
    MOCK="$MOCK" SCENARIO="$name" PATH="$work/bin:$PATH" \
    WARP_COMMON_LIB="$work/common.sh" WARP_STATE_DIR="$MOCK/state" WARP_LOCK_DIR="$work/nolock" \
    WARP_UCI_BIN="$work/bin/uci" WARP_AWG_CTL_BIN="$work/bin/awgctl" WARP_MANAGER_BIN="$work/bin/manager" \
    WARP_PING_BIN="$work/bin/ping" WARP_SYS_NET="$work/sys" WARP_WATCHDOG_INTERVAL=0 \
    WARP_WATCHDOG_RECOVERY_PAUSE=0 WARP_WATCHDOG_ERROR_CLEAR_AFTER=600 \
        sh "$root_dir/root/usr/libexec/warp-watchdog" &
    pid=$!
    i=0
    while [ -e "$MOCK/state/last_error" ] && [ "$i" -lt 20 ]; do sleep 0.1; i=$((i + 1)); done
    kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
    got=kept; [ -e "$MOCK/state/last_error" ] || got=gone
    if [ "$got" = "$expected" ]; then echo "PASS $name: $got"
    else echo "FAIL $name: expected $expected got $got"; fail=1; fi
}

run_clear stale-healthy 1000 data_plane_unavailable 1200 gone
run_clear fresh-healthy 1000 data_plane_unavailable 60 kept
run_clear rollback-healthy 1000 rollback_failed 1200 kept
run_clear stale-dead 0 data_plane_unavailable 1200 kept
grep -q 'cleared a stale error: data_plane_unavailable' "$work/stale-healthy/log" 2>/dev/null &&
    echo "PASS clearing is logged" || { echo "FAIL clearing is not logged"; fail=1; }

[ "$fail" = 0 ] && echo 'All watchdog tests passed.' || exit 1
