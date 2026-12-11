#!/usr/bin/env bash
# The Workspaces list over a shaped link, read from the daemon's real socket: before (live pages,
# one after another, on the shared stream), snapshot (snapshot pages, one after another) and after
# (snapshot pages on the list's own channel, several at once, resumed across links).
#
# Run from the repo root on Linux or macOS. It builds cmux-tui-core's test binary (the daemon's
# real Mux and socket server holding ROWS workspaces) and link_list_bench, then prints one
# `CELL name {json}` line per run. ROWS (default 3000), LIMIT seconds per run (default 240),
# CELLS (a regex of cell names; default all), RUNS (times each cell runs; default 1),
# POLICIES (default "before snapshot after").
set -uo pipefail
root="$(pwd)"
rows="${ROWS:-3000}"
limit="${LIMIT:-240}"
work="$(mktemp -d)"
trap 'touch "$work/big.sock.stop" "$work/small.sock.stop" "$work/heavy.sock.stop"; sleep 1; rm -rf "$work"' EXIT

echo "LIST-BENCH building $(date -u +%T)"
(cd cmux-tui && cargo test -p cmux-tui-core --lib --no-run 2>&1 | grep -vE '^(warning|  |\s*$|\s+[|=0-9])' | tail -40) || exit 1
(cd cmux-next-ios/rust && cargo build --release -p cmux-mobile-link --features testing --example link_list_bench 2>&1 | tail -3) || exit 1
echo "LIST-BENCH built $(date -u +%T)"
bench="${CARGO_TARGET_DIR_IOS:-$root/cmux-next-ios/rust/target}/release/examples/link_list_bench"
[ -x "$bench" ] || bench="$(find "$root/cmux-next-ios/rust/target" "${CARGO_TARGET_DIR:-/nonexistent}" -name link_list_bench -path '*release/examples*' -type f 2>/dev/null | head -1)"
[ -x "$bench" ] || { echo "no bench binary"; exit 1; }

serve() { # name rows [name bytes]
  (cd cmux-tui && CMUX_LIST_BENCH_SOCKET="$work/$1.sock" CMUX_LIST_MATRIX_WORKSPACES="$2" CMUX_LIST_BENCH_NAME_BYTES="${3:-0}" \
    cargo test -p cmux-tui-core --lib list_bench_serves_a_mac_on_a_socket -- --ignored --nocapture >"$work/$1.log" 2>&1 &)
  for _ in $(seq 1 900); do [ -S "$work/$1.sock" ] && grep -q LIST-BENCH "$work/$1.log" && return 0; sleep 1; done
  echo "daemon $1 did not start"; tail -20 "$work/$1.log"; return 1
}
serve big "$rows" || exit 1
[ -n "${CELLS:-}" ] || serve small 300 || exit 1
# A list as heavy on the wire as a Mac whose workspaces have tabs: the rig's rows are empty, so
# each name is padded (about 2.3 MB, some 36 pages of 64 KiB).
serve heavy "$rows" "${HEAVY_NAME_BYTES:-600}" || exit 1

cell() { # name sock policies... -- flags
  local name="$1" sock="$2"; shift 2
  [[ "$name" =~ ^(${CELLS:-.*})$ ]] || return 0
  local policies=()
  while [ "$1" != "--" ]; do policies+=("$1"); shift; done
  shift
  for run in $(seq 1 "${RUNS:-1}"); do
  for policy in "${policies[@]}"; do
    ( out="$("$bench" --daemon-sock "$work/$sock.sock" --policy "$policy" --limit "$limit" "$@" 2>"$work/$name-$policy.err" | tail -1)"
      echo "CELL $name $policy ${out:-FAILED $(tail -2 "$work/$name-$policy.err" | tr '\n' ' ')}" ) &
  done
  wait
  done
}
read -r -a all <<<"${POLICIES:-before snapshot after}"
cell cellular            big "${all[@]}" -- --row turn --relay-rtt 60 --mbit 8
cell cellular-chat       big "${all[@]}" -- --row turn --relay-rtt 60 --mbit 8 --chat-kbs 1000
cell relay               big "${all[@]}" -- --row turn-tls --relay-rtt 300 --mbit 1.5
cell relay-chat          big "${all[@]}" -- --row turn-tls --relay-rtt 300 --mbit 1.5 --chat-kbs 1000
cell loss2               big "${all[@]}" -- --row turn --relay-rtt 300 --mbit 1.5 --loss 0.02
cell loss2-chat          big "${all[@]}" -- --row turn --relay-rtt 300 --mbit 1.5 --loss 0.02 --chat-kbs 1000
cell drop30              big "${all[@]}" -- --row turn-tls --relay-rtt 300 --mbit 1.5 --drop-s 30
cell drop30-chat         big "${all[@]}" -- --row turn-tls --relay-rtt 300 --mbit 1.5 --drop-s 30 --chat-kbs 1000
cell drop60              big "${all[@]}" -- --row turn-tls --relay-rtt 300 --mbit 1.5 --drop-s 60
cell drop60-chat         big "${all[@]}" -- --row turn-tls --relay-rtt 300 --mbit 1.5 --drop-s 60 --chat-kbs 1000
cell drop10-chat         big "${all[@]}" -- --row turn-tls --relay-rtt 300 --mbit 1.5 --drop-s 10 --chat-kbs 1000
cell storm               big "${all[@]}" -- --row turn-tls --relay-rtt 300 --mbit 0.4 --chat-kbs 1000 --browser-kbs 400
cell street-traffic-cell big "${all[@]}" -- --row turn --relay-rtt 60 --mbit 8 --chat-kbs 170 --browser-kbs 700 --file-kbs 500
cell street-traffic-relay big "${all[@]}" -- --row turn-tls --relay-rtt 300 --mbit 1.5 --chat-kbs 170 --browser-kbs 700 --file-kbs 500
cell street-signal15     big "${all[@]}" -- --row turn-tls --relay-rtt 300 --mbit 1.5 --chat-kbs 170 --browser-kbs 700 --probe-s 15
cell street-signal15-drop30 big "${all[@]}" -- --row turn-tls --relay-rtt 300 --mbit 1.5 --chat-kbs 170 --browser-kbs 700 --probe-s 15 --drop-s 30
# Measured on the street (2026-12-10): the usual round trip over the relay is 65 ms, a streaming
# chat takes 120 to 160 KB/s of a link that carries about 1.25 Mbit, and the list got what was
# left (8 pages of 64 KiB in 31 s).
bad=(--row turn --relay-rtt 65 --mbit 1.25 --chat-kbs 140)
cell measured-bad            big   "${all[@]}" -- "${bad[@]}"
cell measured-bad-loss2      big   "${all[@]}" -- "${bad[@]}" --loss 0.02
cell measured-bad-drop30     big   "${all[@]}" -- "${bad[@]}" --drop-s 30
cell heavy-cellular          heavy "${all[@]}" -- --row turn --relay-rtt 60 --mbit 8
cell heavy-measured-bad      heavy "${all[@]}" -- "${bad[@]}"
cell heavy-measured-bad-loss2 heavy "${all[@]}" -- "${bad[@]}" --loss 0.02
cell heavy-measured-bad-drop30 heavy "${all[@]}" -- "${bad[@]}" --drop-s 30
cell heavy-measured-bad-video heavy "${all[@]}" -- "${bad[@]}" --browser-kbs 700 --file-kbs 500
cell heavy-relay-drop30-chat heavy "${all[@]}" -- --row turn-tls --relay-rtt 300 --mbit 1.5 --drop-s 30 --chat-kbs 1000
cell heavy-storm             heavy "${all[@]}" -- --row turn-tls --relay-rtt 300 --mbit 0.4 --chat-kbs 1000 --browser-kbs 400
cell small-cellular      small before after -- --row turn --relay-rtt 60 --mbit 8
cell small-cellular-chat small before after -- --row turn --relay-rtt 60 --mbit 8 --chat-kbs 1000
cell small-pathswitch    small before after -- --row dpi --relay-rtt 60 --mbit 8
cell small-relay-busy    small before after -- --row turn-tls --relay-rtt 300 --mbit 1.5 --chat-kbs 170 --browser-kbs 700
echo "LIST-BENCH-DONE"
