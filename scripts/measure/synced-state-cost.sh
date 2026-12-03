#!/usr/bin/env bash
# Bytes written and ms per edit of the acpmux synced replica at about 6 MB of state.
# Run: cmux-ci test -- scripts/measure/synced-state-cost.sh   (prints one MEASURE line)
set -euo pipefail
cd "$(dirname "$0")/../.."
cargo test --manifest-path cmux-tui/Cargo.toml -p acpmux --release --lib \
  measure_bytes_and_ms_per_edit_at_six_megabytes -- --ignored --nocapture 2>&1 | grep -E 'MEASURE|test result|error'
