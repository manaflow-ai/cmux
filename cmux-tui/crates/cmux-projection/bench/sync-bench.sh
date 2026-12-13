#!/usr/bin/env bash
# One job per (tree, link, regen); all in parallel; 5 runs each.
B=${SYNC_BENCH_ROOT:?set SYNC_BENCH_ROOT (trees/, target/)}
BIN=${SYNC_BENCH_BIN:-$B/target/release/examples/sync_bench}
for tree in r1 r15; do
 for link in "lan 1 1000" "home 20 100" "slow 80 20"; do
  set -- $link
  for ex in "" "--exclude-regen"; do
   tag=$tree-$1${ex:+-noregen}
   OUT=$B/results/$tag.jsonl nice -n 5 "$BIN" "$B/trees/$tree" --rtt-ms $2 --mbps $3 --runs 5 \
     --arms working,full,fullcap $ex --max-secs 20 --state-root "$B/state-$tag" --label "$tag" \
     > "$B/results/$tag.log" 2>&1 &
  done
 done
done
wait
echo ALL-DONE
