#!/usr/bin/env bash
# Host runtime workers A/B at one N, from the repo root (sessions-2000-attached):
#   cmux-ci test --setup rust --timeout 7200 --artifact DIR -- bash cmux-tui/crates/coord-sim/src/fanin/workers_ab.sh [N] [WINDOW_S] [HOSTS] [ROUNDS] [WORKERS...]
# Builds acpmux once (frame pointers), then runs ci.sh at N per arm: `default` (tokio: one worker per CPU per host,
# 10x the box's CPUs over 10 sim hosts) and each WORKERS count via FANIN_HOST_WORKERS. The default arm also profiles
# host h00 (FANIN_PERF_ROLE=h00). Each arm's files land in $FAST_CHECKS_OUT/<arm>/; summary.txt has fan-out p95 per arm.
set -uo pipefail
N=${1:-2000}; WINDOW=${2:-120}; HOSTS=${3:-10}; ROUNDS=${4:-3}; shift $(( $# < 4 ? $# : 4 ))
ARMS=(default "${@:-3}")
ROOT=$(pwd); OUT=${FAST_CHECKS_OUT:-/tmp/fanin-out}; mkdir -p "$OUT"
export CARGO_TARGET_DIR=$ROOT/target-fanin RUSTFLAGS="${RUSTFLAGS:-} -C force-frame-pointers=yes"
(cd cmux-tui && cargo build --release -p acpmux --bin acpmux) || { echo "AB: acpmux build failed"; exit 1; }
export FANIN_ACPMUX_BIN=$CARGO_TARGET_DIR/release/acpmux
for arm in "${ARMS[@]}"; do
  mkdir -p "$OUT/$arm"
  if [ "$arm" = default ]; then
    env -u FANIN_HOST_WORKERS FANIN_PERF_ROLE=h00 FAST_CHECKS_OUT="$OUT/$arm" bash cmux-tui/crates/coord-sim/src/fanin/ci.sh "$N" "$WINDOW" "$HOSTS" "$ROUNDS" perf
  else
    FANIN_HOST_WORKERS=$arm FAST_CHECKS_OUT="$OUT/$arm" bash cmux-tui/crates/coord-sim/src/fanin/ci.sh "$N" "$WINDOW" "$HOSTS" "$ROUNDS"
  fi
  echo "AB arm $arm exit $?"
done
for arm in "${ARMS[@]}"; do
  f=$(ls "$OUT/$arm"/*fanin-summary*.json 2>/dev/null | head -1)
  echo "$arm: $( [ -n "$f" ] && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(d)[:600])' "$f" || echo no summary)"
done | tee "$OUT/summary.txt"
