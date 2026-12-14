#!/usr/bin/env bash
# The Workspaces list beside chat traffic on the bad link: 1 Mbit/s, 300 ms, round trips that
# spike to 3 s every 20 s. One CELL line per run.
set -uo pipefail
cd cmux-next-ios/rust
cargo build --release -p cmux-mobile-link --features testing --example link_list_bench 2>&1 | tail -2
bench="$(find "${CARGO_TARGET_DIR:-target}" target -name link_list_bench -path '*release/examples*' -type f 2>/dev/null | head -1)"
[ -x "$bench" ] || { echo "no bench binary"; exit 1; }
run() { # name args...
  local name="$1"; shift
  for i in 1 2 3; do
    out="$(timeout 400 "$bench" --row turn-tls --relay-rtt 300 --mbit 1 --pages 45 --page-kb 19 --limit 300 --spike-every-s 20 "$@" 2>/dev/null | tail -1)"
    echo "CELL $name run=$i $out"
  done
}
for policy in before after; do
  for chat in ${CHAT_KBS:-0 3 12 40 130 600}; do
    run "$policy-chat$chat" --policy "$policy" --chat-kbs "$chat"
  done
done
echo "LISTBENCH-EXIT 0"
