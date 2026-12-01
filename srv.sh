#!/bin/bash
cd "$(dirname "$0")/cmux-tui"
S="cargo test -p acpmux --lib -- server::ephemeral_restart_tests --test-threads=1"
echo "=== AFTER-SERVER $(date -u +%T)"; ACPMUX_TEST_SHARD=server CARGO_BUILD_JOBS=24 nice -n 10 $S 2>&1 | grep -aE "^test |test result|panicked|^thread|assert" -A2 | tail -30
git apply -R ../.duress-fix.patch && echo "=== BEFORE-SERVER $(date -u +%T)"; ACPMUX_TEST_SHARD=server CARGO_BUILD_JOBS=24 nice -n 10 $S 2>&1 | grep -aE "^test |test result|panicked|^thread" -A2 | tail -30
git apply ../.duress-fix.patch; echo "=== DONE $(date -u +%T)"
