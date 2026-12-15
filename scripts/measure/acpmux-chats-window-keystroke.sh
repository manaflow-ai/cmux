#!/usr/bin/env bash
# acpmux chats window, the cost of one query keystroke at 1,000 and 11,000 chats: runs the ignored
# test chats::window::scale_tests::bench_keystroke_latency_and_allocations_at_scale (each title and
# content keystroke's time, allocations and peak bytes, through the crate's test allocator) at HEAD
# ("head") and, with base=SHA, with that commit's window.rs, window_tests.rs and palette ranker put
# back ("base"), alternating base/head per round on the same host.
#
#   cmux-ci test --route fleet --not-tests -- \
#     bash scripts/measure/acpmux-chats-window-keystroke.sh [rounds=3] [base=SHA]
#
# Prints the bench's `BENCH chats=N ...` lines, each prefixed with its variant and round.
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
base=""; rounds=3
for arg in "$@"; do case "$arg" in
  base=*) base="${arg#base=}" ;; rounds=*) rounds="${arg#rounds=}" ;;
  *) echo "acpmux-chats-window-keystroke.sh: unknown argument $arg" >&2; exit 2 ;;
esac; done
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
export RUSTFLAGS="${RUSTFLAGS:-} --cfg acpmux_tests_rest"

files=(
  cmux-tui/crates/acpmux/src/chats/window.rs
  cmux-tui/crates/acpmux/src/chats/window_tests.rs
  cmux-tui/crates/cmux-palette-ranker/src/lib.rs
)
saved="$(mktemp -d)"
for f in "${files[@]}"; do mkdir -p "$saved/$(dirname "$f")"; cp "$f" "$saved/$f"; done
restore() { for f in "${files[@]}"; do cp "$saved/$f" "$f"; done; }
trap restore EXIT
# A fleet job's checkout is a depth-1 clone with no remote: base's files come over HTTPS there.
base_file() {
  if git cat-file -e "$base^{commit}" 2>/dev/null; then
    git show "$base:$1"
  else
    curl -fsSL --retry 3 "https://raw.githubusercontent.com/manaflow-ai/cmux/$base/$1"
  fi
}

run() {
  local variant="$1" round="$2" log
  log="$(mktemp)"
  if [ "$variant" = base ]; then
    for f in "${files[@]}"; do base_file "$f" >"$f.base"; mv "$f.base" "$f"; done
  else
    restore
  fi
  if ! cargo test --manifest-path cmux-tui/Cargo.toml -p acpmux --lib \
    chats::window::scale_tests::bench_keystroke_latency_and_allocations_at_scale \
    -- --ignored --nocapture --test-threads=1 >"$log" 2>&1; then
    tail -40 "$log" >&2
    exit 1
  fi
  sed -n "s/^BENCH /BENCH $variant round=$round /p" "$log"
}

echo "host $(hostname) cores $(nproc 2>/dev/null || sysctl -n hw.ncpu) load $(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || uptime)"
for round in $(seq 1 "$rounds"); do
  if [ -z "$base" ]; then
    run head "$round"
  elif [ $((round % 2)) -eq 1 ]; then
    run base "$round"; run head "$round"
  else
    run head "$round"; run base "$round"
  fi
done
