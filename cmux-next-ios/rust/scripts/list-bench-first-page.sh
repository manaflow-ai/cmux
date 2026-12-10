#!/usr/bin/env bash
# How large the first page of a long list should be, over the link measured on a bad day: the
# setup's first page asked for N rows (live, as today, with the snapshot's first page after it;
# or as the snapshot's own first page, so the rows are live from it and none is sent twice).
# Run from the repo root. SIZES (default "1488 3550"). One `CELL rows name policy {json}` line a run.
set -uo pipefail
root="$(pwd)"
limit="${LIMIT:-300}"
work="$(mktemp -d)"
stop() { for sock in "$work"/*.sock; do touch "$sock.stop"; done; sleep 1; rm -rf "$work"; }
trap stop EXIT
(cd cmux-tui && cargo test -p cmux-tui-core --lib --no-run 2>&1 | tail -3) || exit 1
(cd cmux-next-ios/rust && cargo build --release -p cmux-mobile-link --features testing --example link_list_bench 2>&1 | tail -3) || exit 1
bench="$(find "$root/cmux-next-ios/rust/target" "${CARGO_TARGET_DIR:-/nonexistent}" -name link_list_bench -path '*release/examples*' -type f 2>/dev/null | head -1)"
[ -x "$bench" ] || { echo "no bench binary"; exit 1; }
serve() {
  (cd cmux-tui && CMUX_LIST_BENCH_SOCKET="$work/$1.sock" CMUX_LIST_MATRIX_WORKSPACES="$1" \
    cargo test -p cmux-tui-core --lib list_bench_serves_a_mac_on_a_socket -- --ignored --nocapture >"$work/$1.log" 2>&1 &)
  for _ in $(seq 1 900); do [ -S "$work/$1.sock" ] && grep -q LIST-BENCH "$work/$1.log" && return 0; sleep 1; done
  echo "daemon $1 did not start"; return 1
}
run() { # rows name flags...
  local rows="$1" name="$2"; shift 2
  ( out="$("$bench" --daemon-sock "$work/$rows.sock" --policy after --limit "$limit" "$@" 2>"$work/$rows-$name.err" | tail -1)"
    echo "CELL $rows $name after ${out:-FAILED $(tail -2 "$work/$rows-$name.err" | tr '\n' ' ')}" ) &
  # SERIAL=1: one run at a time. Runs side by side share the daemon, which holds few snapshots at
  # once: a run whose snapshot another run pushed out starts over, and its later times mean nothing.
  [ -n "${SERIAL:-}" ] && wait
}
for rows in ${SIZES:-1488 3550}; do
  serve "$rows" || exit 1
  links=("bad --relay-rtt 1500 --mbit 0.13 --chat-kbs 150" "bad3800 --relay-rtt 3800 --mbit 0.13 --chat-kbs 150" "relay --relay-rtt 300 --mbit 1.5")
  [ -n "${ONLY_BAD:-}" ] && links=("bad --relay-rtt 1500 --mbit 0.13 --chat-kbs 150")
  for link in "${links[@]}"; do
    set -- $link; name="$1"; shift
    run "$rows" "$name-today" --row turn-tls "$@"
    for first in ${FIRSTS:-10 25 50 100 300}; do
      [ -z "${NO_LIVE:-}" ] && run "$rows" "$name-live-$first" --row turn-tls "$@" --first-limit "$first"
      run "$rows" "$name-snap-$first" --row turn-tls "$@" --first-limit "$first" --first-snapshot 1
    done
    wait
  done
  touch "$work/$rows.sock.stop"
done
echo "LIST-BENCH-DONE"
