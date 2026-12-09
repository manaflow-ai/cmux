#!/usr/bin/env bash
# ForkView::dropping under stop + checkpoint load, before and after manaflow-ai/cmux#78126: runs the
# ignored test store::fork_view::tests::contention_under_stop_and_checkpoint (a background scan
# holding the lock ~1.3 s of every 1.8 s, a stop every 300 ms, 16 readers paging logs) at HEAD
# ("after") and with base=SHA's lock code put back ("before"), alternating A B / B A per round.
#
#   cmux-ci run --class exclusive --measurement --script scripts/measure/fork-lock-contention.sh \
#     --ref HEAD_SHA --arg base=BASE_SHA [--arg rounds=2] [--arg seconds=15]
#
# Prints one `FORK-LOCK <variant> {json}` line per run: attach (read) p50/p95/max ms and count,
# stop (delete) p50/max ms and count.
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
base=""; rounds=2; seconds=15
for arg in "$@"; do case "$arg" in
  base=*) base="${arg#base=}" ;; rounds=*) rounds="${arg#rounds=}" ;; seconds=*) seconds="${arg#seconds=}" ;;
  *) echo "fork-lock-contention.sh: unknown argument $arg" >&2; exit 2 ;;
esac; done
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
files=(cmux-tui/crates/acpmux/src/worker_lock.rs cmux-tui/crates/acpmux/src/worker_lock_tests.rs
  cmux-tui/crates/acpmux/src/store/fork_view.rs cmux-tui/crates/acpmux/src/qos.rs)
log="${TMPDIR:-/tmp}/fork-lock-contention.log"; : >"$log"
run() { # the whole cargo output goes to $log; a failed build or test prints its tail and stops
  local status=0
  (cd cmux-tui && FORK_LOCK_SECONDS="$seconds" RUSTFLAGS="${RUSTFLAGS:-} --cfg acpmux_tests_rest" \
    cargo test --locked -p acpmux --lib contention_under_stop_and_checkpoint -- --ignored --nocapture) \
    >>"$log" 2>&1 || status=$?
  if (( status )); then echo "fork-lock-contention.sh: $1 failed (exit $status); last lines of $log:" >&2
    tail -40 "$log" >&2; exit "$status"; fi
  sed -n "s/^FORK-LOCK /FORK-LOCK $1 /p" "$log" | tail -1
}
if [[ -z "$base" ]]; then run after; exit 0; fi
git cat-file -e "$base^{commit}" 2>/dev/null || git fetch --quiet --depth=1 origin "$base"
patch="$(mktemp)"
git diff "$base" HEAD -- "${files[@]}" >"$patch"
trap 'git checkout HEAD -- "${files[@]}"' EXIT
for r in $(seq 1 "$rounds"); do
  if (( r % 2 )); then order="before after"; else order="after before"; fi
  for v in $order; do
    git checkout HEAD -- "${files[@]}"
    if [[ "$v" == before ]]; then git apply -R "$patch"; fi
    run "$v"
  done
done
