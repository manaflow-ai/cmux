#!/usr/bin/env bash
set -uo pipefail
cd cmux-tui
ACPMUX_TEST_SHARD=rest cargo test -p acpmux --lib -- acpmux_mcp::tests::instructions_stay_short 2>&1 | grep -E "bytes|test result|panicked" | cut -c1-300
