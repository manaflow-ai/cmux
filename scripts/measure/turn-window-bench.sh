#!/usr/bin/env bash
# Opening a very long chat in the daemon: today's open (a newest page, then older pages until 20 turns show)
# against windows of its newest turns (`_acpmux/events` `turns`, `hub/turn_window.rs`), on a chat coord-sim
# generates. Runs on Linux or macOS:
#   cmux-ci test --not-tests --timeout 3600 -- bash scripts/measure/turn-window-bench.sh [events=7000000]
# Prints WINDOW lines (wall ms, CPU ms, bytes sent, reads, turns, records, lines parsed) per arm and round.
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$here"
events=7000000
for arg in "$@"; do
  case "$arg" in
    events=*) events="${arg#events=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
work="$(mktemp -d "${TMPDIR:-/tmp}/turn-window-bench.XXXXXX")"
trap 'rm -rf "$work"' EXIT
cargo build --release -q --manifest-path cmux-tui/crates/coord-sim/Cargo.toml --target-dir "$here/.build/coord-sim-target"
started=$SECONDS
"$here/.build/coord-sim-target/release/coord-sim" gen --out "$work/gen" --coordinators 1 --events "$events" \
  --format acpmux --harness claude --seed 1 | tail -n 5
echo "WINDOW gen events $events seconds $(( SECONDS - started ))"
ACPMUX_TEST_SHARD=hub ACPMUX_WINDOW_BENCH_SESSIONS="$work/gen/acpmux-home/sessions" \
  cargo test --release --manifest-path cmux-tui/Cargo.toml -p acpmux --lib turn_window_bench -- \
  --ignored --nocapture --test-threads=1 2>&1 | grep -E '^WINDOW|panicked|error|test result'
