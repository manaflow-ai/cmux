#!/bin/bash
set +e
cd "$(dirname "$0")/cmux-tui"
export CARGO_BUILD_JOBS=24
T="cargo test -p acpmux --test send_across_restart -- an_ephemeral_run_mid_turn restarts_under_live_ephemeral_runs cli_daemon_restart_reattaches streaming_send_and_active_wait --include-ignored --nocapture --test-threads=1"
S="cargo test -p acpmux --lib -- server::ephemeral_restart_tests --test-threads=1"
echo "=== AFTER-SERVER $(date -u +%T)"; ACPMUX_TEST_SHARD=server nice -n 10 $S 2>&1 | tee -a ../raw.log | grep -aE "^test |test result|panicked" | tail -20
echo "=== AFTER $(date -u +%T)"; nice -n 10 $T 2>&1 | tee -a ../raw.log | grep -aE "^test |test result|panicked|duress:|round [0-9]+ turn|^the run|stayed" | tail -40
git apply -R ../.duress-fix.patch && echo "=== BEFORE-SERVER $(date -u +%T)"; ACPMUX_TEST_SHARD=server nice -n 10 $S 2>&1 | tee -a ../raw.log | grep -aE "^test |test result|panicked" | tail -20
echo "=== BEFORE $(date -u +%T)"; nice -n 10 $T 2>&1 | tee -a ../raw.log | grep -aE "^test |test result|panicked|duress:|round [0-9]+ turn|stayed" | tail -60
git apply ../.duress-fix.patch
echo "=== DONE $(date -u +%T)"
