#!/usr/bin/env bash
# acpmux chats window, the cost of one query keystroke at 1,000 and 11,000 chats: runs the ignored
# test chats::window::scale_tests::bench_keystroke_latency_and_allocations_at_scale (each title and
# content keystroke's time, allocations and peak bytes, through the crate's test allocator) at the
# commit it runs at, `rounds` times. Before and after: run it at the base commit and at the head.
#
#   cmux-ci test --route fleet --not-tests [--at SHA] -- \
#     bash scripts/measure/acpmux-chats-window-keystroke.sh [rounds=3]
#
# Prints the bench's `BENCH chats=N ...` lines, each prefixed with its round.
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
rounds=3
for arg in "$@"; do case "$arg" in
  rounds=*) rounds="${arg#rounds=}" ;;
  *) echo "acpmux-chats-window-keystroke.sh: unknown argument $arg" >&2; exit 2 ;;
esac; done
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
export RUSTFLAGS="${RUSTFLAGS:-} --cfg acpmux_tests_rest"

echo "host $(hostname) cores $(nproc 2>/dev/null || sysctl -n hw.ncpu) load $(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || uptime)"
log="$(mktemp)"
for round in $(seq 1 "$rounds"); do
  if ! cargo test --manifest-path cmux-tui/Cargo.toml -p acpmux --lib \
    chats::window::scale_tests::bench_keystroke_latency_and_allocations_at_scale \
    -- --ignored --nocapture --test-threads=1 >"$log" 2>&1; then
    tail -40 "$log" >&2
    exit 1
  fi
  sed -n "s/^BENCH /BENCH round=$round /p" "$log"
done
