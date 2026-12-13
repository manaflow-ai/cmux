#!/bin/bash
# Scratch (not for merge): interleaved same-worker A/B of the acpmux initialized handoff gap.
# usage: p82-ab.sh ROUNDS label=SHA ...  Each round runs every label once, in order, through
# rust-test-bench.sh (which overlays source= and puts the checkout back after each run).
main() {
  local rounds=$1; shift
  local here; here=$(cd "$(dirname "$0")" && pwd)
  local bench="$here/rust-test-bench.sh"
  local i p label sha
  for i in $(seq 1 "$rounds"); do
    for p in "$@"; do
      label=${p%%=*}; sha=${p#*=}
      bash "$bench" acpmux handoff_gap::handoff_gap_initialized_across_take_overs_under_load "source=$sha" target=test:durable_agents 2>&1 \
        | grep -E 'handoff-gap-initialized:|HANDOFF_GAP_INITIALIZED|panicked|RUST-TEST-BENCH (host|result|load)' | sed "s/^/AB $label$i /"
    done
  done
  echo "AB done"
}
main "$@"; exit
