#!/usr/bin/env bash
# A progressive read's numbers over a shaped link, read from the daemon's real socket: when the
# snapshot's first page came (the rows are live from there), when the phone held the list's first
# 300 rows (`rows300_ms`: drawn at every page; `rows300_steps_ms`: at the pages a read that is
# not progressive draws, 1, 2, 4, 8, ...), and when the list was whole (`whole_ms`: where the rows
# of a read that is not progressive start to change).
#
# Run from the repo root. SIZES (default "301 600 1488 3550"), LIMIT seconds a run (default 400).
# Prints one `CELL rows name policy {json}` line a run.
set -uo pipefail
root="$(pwd)"
limit="${LIMIT:-400}"
work="$(mktemp -d)"
stop() { for sock in "$work"/*.sock; do touch "$sock.stop"; done; sleep 1; rm -rf "$work"; }
trap stop EXIT

echo "LIST-BENCH building $(date -u +%T)"
(cd cmux-tui && cargo test -p cmux-tui-core --lib --no-run 2>&1 | tail -3) || exit 1
(cd cmux-next-ios/rust && cargo build --release -p cmux-mobile-link --features testing --example link_list_bench 2>&1 | tail -3) || exit 1
echo "LIST-BENCH built $(date -u +%T)"
bench="$(find "$root/cmux-next-ios/rust/target" "${CARGO_TARGET_DIR:-/nonexistent}" -name link_list_bench -path '*release/examples*' -type f 2>/dev/null | head -1)"
[ -x "$bench" ] || { echo "no bench binary"; exit 1; }

serve() { # rows
  (cd cmux-tui && CMUX_LIST_BENCH_SOCKET="$work/$1.sock" CMUX_LIST_MATRIX_WORKSPACES="$1" \
    cargo test -p cmux-tui-core --lib list_bench_serves_a_mac_on_a_socket -- --ignored --nocapture >"$work/$1.log" 2>&1 &)
  for _ in $(seq 1 900); do [ -S "$work/$1.sock" ] && grep -q LIST-BENCH "$work/$1.log" && return 0; sleep 1; done
  echo "daemon $1 did not start"; tail -20 "$work/$1.log"; return 1
}
cell() { # rows name -- flags
  local rows="$1" name="$2"; shift 3
  for policy in before after; do
    ( out="$("$bench" --daemon-sock "$work/$rows.sock" --policy "$policy" --limit "$limit" "$@" 2>"$work/$rows-$name-$policy.err" | tail -1)"
      echo "CELL $rows $name $policy ${out:-FAILED $(tail -2 "$work/$rows-$name-$policy.err" | tr '\n' ' ')}" ) &
  done
  wait
}
for rows in ${SIZES:-301 600 1488 3550}; do
  serve "$rows" || exit 1
  cell "$rows" lan            -- --row turn --relay-rtt 2 --mbit 100
  cell "$rows" cellular       -- --row turn --relay-rtt 60 --mbit 8
  cell "$rows" relay          -- --row turn-tls --relay-rtt 300 --mbit 1.5
  cell "$rows" relay-chat     -- --row turn-tls --relay-rtt 300 --mbit 1.5 --chat-kbs 1000
  # The link measured on a bad day: about 4 s a 64 KiB page, a round trip of 1.5 s (and of 3.8 s,
  # its worst), with a chat taking about 150 KB/s beside the list.
  cell "$rows" measured-bad      -- --row turn-tls --relay-rtt 1500 --mbit 0.13 --chat-kbs 150
  cell "$rows" measured-bad-3800 -- --row turn-tls --relay-rtt 3800 --mbit 0.13 --chat-kbs 150
  cell "$rows" measured-bad-drop30 -- --row turn-tls --relay-rtt 1500 --mbit 0.13 --chat-kbs 150 --drop-s 30
  touch "$work/$rows.sock.stop"
done
echo "LIST-BENCH-DONE"
