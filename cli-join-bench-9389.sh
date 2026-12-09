#!/usr/bin/env bash
# CLI-join bench, pass 2: off (keep cgroup) / join (CLI joins before its runtime) / preexec (launcher
# puts the call in the daemon's cgroup before exec), each twice, with the kernel's proof of where
# every call ran. Untracked job script; never committed.
set -euo pipefail
cd cmux-tui
uid=$(id -u)
export XDG_RUNTIME_DIR=/run/user/$uid
export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus
echo "HOST $(hostname) cores $(nproc) uid $uid"
lingered=0
if [ ! -S "$XDG_RUNTIME_DIR/bus" ]; then
  if loginctl enable-linger "$USER" 2>/dev/null || sudo -n loginctl enable-linger "$USER" 2>/dev/null; then
    lingered=1
    trap 'loginctl disable-linger "$USER" 2>/dev/null || sudo -n loginctl disable-linger "$USER" 2>/dev/null || true' EXIT
    for _ in $(seq 30); do [ -S "$XDG_RUNTIME_DIR/bus" ] && break; sleep 1; done
  fi
fi
echo "user manager: lingered=$lingered"
[ -S "$XDG_RUNTIME_DIR/bus" ] || { echo "FAIL no user manager bus"; exit 3; }
um=/sys/fs/cgroup/user.slice/user-$uid.slice/user@$uid.service
echo "user@ subtree_control: $(cat $um/cgroup.subtree_control)"
echo "app.slice subtree_control: $(cat $um/app.slice/cgroup.subtree_control 2>/dev/null || echo none)"

cargo test --locked --profile gate -p acpmux --test duress_daemon --no-run > /tmp/cli-join-build.log 2>&1 || { tail -40 /tmp/cli-join-build.log; exit 4; }
grep -A8 -E "^warning" /tmp/cli-join-build.log | head -30 || true

run_arm() {
  local name=$1 keep=$2 pre=$3
  local out=/tmp/cli-join-$name
  rm -rf "$out"; mkdir -p "$out"
  echo "=== ARM $name keep_cgroup=$keep preexec=$pre $(date -u +%H:%M:%S) load $(cut -d' ' -f1 /proc/loadavg)"
  ACPMUX_DURESS=1 ACPMUX_DURESS_LEGS=bigchat FAST_CHECKS_OUT=$out \
    ACPMUX_DURESS_CPU_WEIGHTS=1 ACPMUX_DURESS_HOGS_HERE=1 \
    ACPMUX_DURESS_CLI_KEEP_CGROUP=$keep ACPMUX_DURESS_CLI_PREEXEC=$pre \
    systemd-run --user --scope --quiet -p CPUWeight=50 -- \
    cargo test --locked --profile gate -p acpmux --test duress_daemon -- --ignored --nocapture duress_bench \
    > "$out/log" 2>&1 || echo "$name: bench exit $?"
  grep -E "DURESS-SUMMARY" "$out/log" | sed "s/^/$name /" || true
  python3 - "$name" "$out/duress-bench.json" <<'EOF' || echo "$1 RESULT missing"
import json, sys
name, path = sys.argv[1], sys.argv[2]
d = json.load(open(path))
for leg in d.get("legs", []):
    ops = {(o.get("op"), o.get("via")): o.get("p99Ms") for o in leg.get("ops", [])}
    s = leg.get("stressors", {})
    keys = ["cliCgroup", "daemonPidsCurrent", "daemonCpuWeight", "benchCpuWeight", "daemonCgroup", "benchCgroup", "cliPreexec"]
    print(f"{name} RESULT leg {leg.get('leg')} true_p99 {ops.get(('true','cli'))} version_p99 {ops.get(('version','cli'))} "
          f"ls_cli_p99 {ops.get(('ls','cli'))} ls_socket_p99 {ops.get(('ls','socket'))} send_cli_p99 {ops.get(('send','cli'))} "
          f"load_max {leg.get('load', {}).get('max')} proof {json.dumps({k: s.get(k) for k in keys})}")
EOF
}

run_arm off1 1 0
run_arm join1 0 0
run_arm pre1 0 1
run_arm off2 1 0
run_arm join2 0 0
run_arm pre2 0 1

CARGO_TARGET_DIR=target-rest RUSTFLAGS="--cfg acpmux_tests_rest" \
  cargo test --locked -p acpmux --lib -- a_cli_call 2>&1 | grep -E "^test |test result"
