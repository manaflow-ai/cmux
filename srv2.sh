#!/bin/bash
cd "$(dirname "$0")/cmux-tui"
ACPMUX_TEST_SHARD=server CARGO_BUILD_JOBS=24 nice -n 10 cargo test -p acpmux --lib -- server::ephemeral_restart_tests server::latency_gauges_tests --test-threads=1 2>&1 | grep -aE "^test |test result|panicked" -A3 | tail -40
echo "=== DONE"
