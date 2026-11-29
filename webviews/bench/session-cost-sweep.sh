#!/usr/bin/env bash
# l10n-allow-file: bench driver, not shipped UI.
# The renderer's per-session cost at N chats listed (fanout-agents-on-mac): the agent page's state layer under the
# session list's traffic, at a fixed total change rate (5/s, what Leo's Mac saw) and at a fixed per-chat rate (each
# chat changes once a minute, so the total grows with N), and one change's cost in the list stores.
#   bash bench/session-cost-sweep.sh [N,N,...]
set -euo pipefail
cd "$(dirname "$0")/.."
NS="${1:-25,100,300,2000,12000}"
IFS=, read -r -a ns <<<"$NS"
for n in "${ns[@]}"; do
  echo "SWEEP fixed-total n=$n $(bun bench/session-change-cpu.bench.ts "$n" --seconds 60 --rate 5 --lag-every 25 | tail -1)"
  per=$(awk -v n="$n" 'BEGIN { r = n / 60; if (r < 0.2) r = 0.2; printf "%.3f", r }')
  echo "SWEEP per-chat n=$n rate=$per $(bun bench/session-change-cpu.bench.ts "$n" --seconds 60 --rate "$per" --lag-every 0 | tail -1)"
  echo "SWEEP store n=$n $(bun bench/session-store-change.bench.ts "$n" 100 2>&1 | tail -3 | tr '\n' ' ')"
done
