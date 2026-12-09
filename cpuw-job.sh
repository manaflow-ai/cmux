#!/bin/bash
# acpmux bigchat ls p99: A = without #78137, B = #78137, C = #78137 + CPU weights. One host, alternating.
set -uo pipefail
ROOT="$(git rev-parse --show-toplevel)"; cd "$ROOT"
fail() { echo "JOB-FAIL: $*"; exit 1; }
echo "HOST-CORES $(nproc) LOAD $(cut -d' ' -f1-3 /proc/loadavg)"
# The CPU shares arm: the job scope is not delegated, so the hogs take nice +10 (the bench says so).
cd cmux-tui
build() {
  out=$(cargo test --locked --profile gate -p acpmux --test duress_daemon --no-run --message-format=json 2>build.err) || { tail -40 build.err; fail "build $1"; }
  BIN=$(echo "$out" | python3 -c 'import sys,json
for l in sys.stdin:
  try: m=json.loads(l)
  except: continue
  if m.get("reason")=="compiler-artifact" and m.get("executable") and "duress_daemon" in m["target"]["name"]: print(m["executable"])' | tail -1)
  [ -x "$BIN" ] || fail "no test binary $1"
  echo "BUILT $1 $BIN"
}
run() { # name weights
  d=$(mktemp -d); echo "ARM-START $1 $(date -u +%T) load=$(cut -d' ' -f1 /proc/loadavg)"
  if [ "$2" = 1 ]; then
    ACPMUX_DURESS=1 ACPMUX_DURESS_LEGS=bigchat ACPMUX_DURESS_CPU_WEIGHTS=1 FAST_CHECKS_OUT=$d \
      "$BIN" --ignored --nocapture duress_bench legs=bigchat > $d/log 2>&1
  else
    ACPMUX_DURESS=1 ACPMUX_DURESS_LEGS=bigchat FAST_CHECKS_OUT=$d "$BIN" --ignored --nocapture duress_bench legs=bigchat > $d/log 2>&1
  fi
  echo "ARM-RC $1 $?"; grep -E "DURESS-SUMMARY|skipped|spawn failed" $d/log | head -20; grep -o '"cpuWeights":"[^"]*"' $d/log | head -1
  echo "BENCH-JSON-BEGIN $1"; cat $d/duress-bench.json 2>/dev/null; echo; echo "BENCH-JSON-END $1"
}
build B; run B1 0; run C1 1
git -C "$ROOT" apply -R "$ROOT/fix78137.diff" || fail "reverse 78137"
build A; run A1 0
git -C "$ROOT" apply "$ROOT/fix78137.diff" || fail "reapply 78137"
build B2; run C2 1; run B2 0
git -C "$ROOT" apply -R "$ROOT/fix78137.diff" && build A2 && run A2 0
echo JOB-DONE
