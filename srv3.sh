#!/bin/bash
cd "$(dirname "$0")/cmux-tui"
S="cargo test -p acpmux --lib -- server::ephemeral_restart_tests --test-threads=1"
echo "=== AFTER $(date -u +%T)"; ACPMUX_TEST_SHARD=server CARGO_BUILD_JOBS=24 nice -n 10 $S > ../after.raw 2>&1; echo "exit=$?"; grep -aE "^test |test result|panicked|^error" -A2 ../after.raw | tail -20
git apply -R ../.duress-fix.patch && echo "=== BEFORE $(date -u +%T)"; ACPMUX_TEST_SHARD=server CARGO_BUILD_JOBS=24 nice -n 10 $S > ../before.raw 2>&1; echo "exit=$?"; grep -aE "^test |test result|panicked|^error" -A2 ../before.raw | tail -20
git apply ../.duress-fix.patch; git status --short | grep -v "^??"; echo "=== DONE $(date -u +%T)"
