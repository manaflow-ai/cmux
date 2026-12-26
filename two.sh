#!/bin/bash
# Throwaway: how often two tests fail alone, with neighbours, quiet and under load.
set -u
export ACPMUX_TEST_SHARD=rest
cd "$(dirname "$0")/cmux-tui" || exit 9
out=$(cargo test -p acpmux --features hub-carrier --lib --no-run 2>&1) || { echo "$out" | tail -40; exit 8; }
bin=$(echo "$out" | sed -nE 's/.*Executable.*\((.*)\)$/\1/p' | head -1)
case "$bin" in /*) ;; *) bin="$PWD/$bin";; esac
cd crates/acpmux || exit 9
n=$( (nproc || sysctl -n hw.ncpu) 2>/dev/null | head -1)
echo "RUNS=${RUNS:-50} cores=$n bin=$bin"
C=gauges::tests::a_quiet_runtimes_canary_watch_sleeps_until_a_worker_wakes
H=hub_carrier_pipe_host::tests::held_broker_calls_live_through_repeated_updates_under_load
arm() { # name, args...
  local name=$1 bad=0 cf=0 hf=0 i; shift
  for i in $(seq "${RUNS:-50}"); do
    if ! "$bin" --nocapture "$@" > /tmp/two.$$ 2>&1; then
      bad=$((bad+1)); grep -q "$C .*FAILED\|the watch looked" /tmp/two.$$ && cf=$((cf+1)); grep -q "was cut" /tmp/two.$$ && hf=$((hf+1))
      [ $bad -le 3 ] && grep -aE "DIAG|the watch looked|left:|was cut|^    [a-z_:]+$" /tmp/two.$$ | sort | uniq -c | sort -rn | head -14 | cut -c1-260
    fi
  done
  echo "ARM $name runs=${RUNS:-50} red=$bad canary_red=$cf held_red=$hf"
}
arm canary-alone --exact $C
arm held-alone --exact $H
arm neighbours gauges:: hub_carrier_pipe_host::
burn=(); for _ in $(seq $((n*2))); do ( while :; do :; done ) & burn+=($!); done
arm load-canary-alone --exact $C
arm load-held-alone --exact $H
arm load-neighbours gauges:: hub_carrier_pipe_host::
arm load-neighbours-links gauges:: hub_carrier_pipe_host:: peer_rest hub_carrier_mux hub_carrier_quiet hub_carrier_kept
kill "${burn[@]}" 2>/dev/null
echo TWO-DONE
