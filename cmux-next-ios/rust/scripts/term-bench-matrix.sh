#!/usr/bin/env bash
# A terminal over shaped links (link_term_bench): typing, full-screen redraws, a flood and a ^C,
# with the terminal's lines as text (today) and as one deflate stream, and with its output on
# the main stream or away from the chat (cmux-next-ios/verify/terminal-latency.md).
#
# Run from cmux-next-ios/rust on Linux or macOS. Prints one `CELL name mode {json}` line per
# run. CELLS (a regex of cell names; default all), RUNS (times each cell runs; default 1),
# FLOOD_KB (default 512), BATCH (flood lines per link message; default 1), PARALLEL (cells at
# once; default 3).
set -uo pipefail
cargo build --release -p cmux-mobile-link --features testing --example link_term_bench 2>&1 | tail -3 || exit 1
bench="${CARGO_TARGET_DIR:-target}/release/examples/link_term_bench"
[ -x "$bench" ] || bench="$(find . "${CARGO_TARGET_DIR:-/nonexistent}" -name link_term_bench -path '*release/examples*' -type f 2>/dev/null | head -1)"
[ -x "$bench" ] || { echo "no bench binary"; exit 1; }
flood="${FLOOD_KB:-512}"
running=0
cell() { # name mode flags...
  local name="$1" mode="$2"; shift 2
  [[ "$name" =~ ^(${CELLS:-.*})$ ]] || return 0
  for run in $(seq 1 "${RUNS:-1}"); do
    ( out="$("$bench" --flood-kb "$flood" --batch "${BATCH:-1}" "$@" 2>/dev/null | tail -1)"; echo "CELL $name $mode ${out:-FAILED}" ) &
    running=$((running + 1))
    if [ "$running" -ge "${PARALLEL:-3}" ]; then wait; running=0; fi
  done
}
modes() { # name flags...: text and stream on the main stream
  local name="$1"; shift
  cell "$name" text "$@" --compress 0
  cell "$name" stream "$@" --compress 1
}
lanes() { # name flags...: the same two with the output away from the chat
  local name="$1"; shift
  cell "$name" text-own "$@" --compress 0 --out-lane input
  cell "$name" stream-own "$@" --compress 1 --out-lane input
}
# Measured on the street (2026-12-10): 65 ms over the relay, about 1.25 Mbit, a chat streaming
# 120 to 160 KB/s beside it.
bad=(--row turn --relay-rtt 65 --mbit 1.25 --chat-kbs 140)
modes wifi               --row lan --lan-rtt 6
modes wifi-chat          --row lan --lan-rtt 6 --chat-kbs 140
modes cellular           --row turn --relay-rtt 60 --mbit 8
modes cellular-chat      --row turn --relay-rtt 60 --mbit 8 --chat-kbs 140
lanes cellular-chat      --row turn --relay-rtt 60 --mbit 8 --chat-kbs 140
modes relay              --row turn-tls --relay-rtt 300 --mbit 1.5
modes relay-chat         --row turn-tls --relay-rtt 300 --mbit 1.5 --chat-kbs 140
lanes relay-chat         --row turn-tls --relay-rtt 300 --mbit 1.5 --chat-kbs 140
modes measured-bad-quiet --row turn --relay-rtt 65 --mbit 1.25
modes measured-bad       "${bad[@]}"
lanes measured-bad       "${bad[@]}"
modes measured-bad-loss2 "${bad[@]}" --loss 2
wait
echo "TERM-BENCH-DONE"
