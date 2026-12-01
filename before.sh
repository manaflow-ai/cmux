#!/bin/bash
cd "$(dirname "$0")/cmux-tui"
git apply -R ../.duress-fix.patch || exit 1
echo "=== BEFORE $(date -u +%T)"
RUSTC_WRAPPER= CARGO_BUILD_JOBS=24 nice -n 10 cargo test -p acpmux --test send_across_restart -- an_ephemeral_run_mid_turn restarts_under_live_ephemeral_runs --include-ignored --nocapture --test-threads=1 > ../before.raw 2>&1; echo "exit=$?"
grep -aE "^test |test result|duress:|panicked|^error|round [0-9]+" ../before.raw | tail -40
git apply ../.duress-fix.patch; echo "=== DONE $(date -u +%T)"
