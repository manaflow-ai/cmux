#!/bin/bash
set -uo pipefail
root=$PWD; cd cmux-tui
out=${FAST_CHECKS_OUT:-/tmp/ab-out}; mkdir -p "$out"
T="cargo test --locked --profile gate -p acpmux --test duress_daemon"
build() { if ! $T --no-run >"$out/build-$1.log" 2>&1; then echo "BUILD-FAILED $1"; grep -E "^error" -A8 "$out/build-$1.log" | head -60; tail -30 "$out/build-$1.log"; exit 1; fi; echo "BUILD-OK $1"; }
run() {
  d="$out/$1"; mkdir -p "$d"
  FAST_CHECKS_OUT="$d" ACPMUX_DURESS=1 ACPMUX_DURESS_LEGS=bigchat timeout 420 $T -- --ignored --nocapture duress_bench legs=bigchat >"$d/run.log" 2>&1 || echo "RUN-FAILED $1"
  echo "=== $1"; grep -E "DURESS-SUMMARY|panicked" "$d/run.log" | cut -c1-330 | head -3
  [ -f "$d/duress-bench.json" ] && { echo "BENCH-JSON-BEGIN $1"; cat "$d/duress-bench.json"; echo; echo "BENCH-JSON-END $1"; }
}
patch_on() { (cd "$root" && git apply .fix-9389.patch) || { echo PATCH-FAILED; exit 1; }; }
patch_off() { (cd "$root" && git apply -R .fix-9389.patch) || { echo UNPATCH-FAILED; exit 1; }; }
build base; run base1
patch_on; build fix; run fix1
patch_off; build base; run base2
patch_on; build fix; run fix2
echo AB-DONE
