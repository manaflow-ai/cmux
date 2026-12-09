#!/usr/bin/env bash
# The shipped knob: a one-shot CLI call joins the daemon's cgroup. Bench and hogs in one
# weight-50 user scope (an agent's), daemon in a weight-1000 scope (acpmux.service's).
set -euo pipefail
export XDG_RUNTIME_DIR=/run/user/$(id -u)
export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus
echo "HOST $(hostname) cores $(nproc) uid $(id -u)"
LINGERED=0
if ! test -S "$XDG_RUNTIME_DIR/bus"; then
  # No user manager for this uid: start one (linger) when allowed, and undo it at exit.
  if loginctl enable-linger "$(id -un)" 2>/dev/null || sudo -n loginctl enable-linger "$(id -un)" 2>/dev/null; then
    LINGERED=1; trap 'loginctl disable-linger "$(id -un)" 2>/dev/null || sudo -n loginctl disable-linger "$(id -un)" 2>/dev/null || true' EXIT
    for _ in $(seq 1 30); do test -S "$XDG_RUNTIME_DIR/bus" && break; sleep 1; done
  fi
fi
test -S "$XDG_RUNTIME_DIR/bus" || { echo "FAIL: no user manager bus at $XDG_RUNTIME_DIR/bus (linger refused)"; exit 3; }
echo "user manager: lingered=$LINGERED"
U=/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service
echo "user@ subtree_control: $(cat $U/cgroup.subtree_control)"; echo "app.slice subtree_control: $(cat $U/app.slice/cgroup.subtree_control 2>/dev/null || echo none)"
systemd-run --user --scope --quiet -p CPUWeight=50 -- sh -c 'echo "probe scope: $(cat /proc/self/cgroup)"' || { echo "FAIL: systemd-run --user"; exit 4; }
cd cmux-tui
cargo test --locked --profile gate -p acpmux --test duress_daemon --no-run 2>&1 | tail -3
export ACPMUX_DURESS=1 ACPMUX_DURESS_LEGS=bigchat ACPMUX_DURESS_CPU_WEIGHTS=1 ACPMUX_DURESS_HOGS_HERE=1
for run in off1 on1 off2 on2; do
  case $run in off*) keep=1;; *) keep=0;; esac
  out=$PWD/../bench-out/$run; mkdir -p "$out"
  echo "=== ARM $run keep_cgroup=$keep $(date -u +%T) load $(cut -d' ' -f1 /proc/loadavg)"
  ACPMUX_DURESS_CLI_KEEP_CGROUP=$keep FAST_CHECKS_OUT=$out systemd-run --user --scope --quiet -p CPUWeight=50 -- \
    cargo test --locked --profile gate -p acpmux --test duress_daemon -- --ignored --nocapture duress_bench > "$out/log" 2>&1 \
    || { echo "ARM $run FAILED"; tail -40 "$out/log"; exit 5; }
  grep -h "DURESS-SUMMARY" "$out/log" | sed "s/^/$run /" || true
  python3 - "$out/duress-bench.json" "$run" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
for l in d["legs"]:
    ops={(o["op"],o.get("via")):o for o in l["ops"]}
    ls=ops.get(("ls","cli"),{}); sd=[o for o in l["ops"] if o["op"]=="send" and o.get("via")=="cli"]
    print(sys.argv[2], "RESULT", d.get("host"), "commit", d.get("commit"), "leg", l["leg"], "ls_cli_p99", round(ls.get("p99Ms",-1)), "send_cli_p99", round(sd[0]["p99Ms"]) if sd else None,
          "load_max", l["load"]["max"], "stress", json.dumps({k:v for k,v in l.get("stressors",{}).items() if k in ("cpuWeights","cliJoinsDaemon")} if isinstance(l.get("stressors"),dict) else None))
    print(sys.argv[2], "SUMMARY", l["summary"])
PY
done
echo "=== unit test"
CARGO_TARGET_DIR=$PWD/target-rest RUSTFLAGS="${RUSTFLAGS:-} --cfg acpmux_tests_rest" cargo test --locked -p acpmux --lib a_cli_call_joins 2>&1 | tail -5
