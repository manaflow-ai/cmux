#!/usr/bin/env bash
# Throwaway A/B (lane/hidden-rebuild-ab, never merged): does #62516's hidden rebuild cost a hidden page CPU under load?
# Arm A: hiddenRebuild live; arm B: rebuild held off (sessionStorage gap). Page forced hidden. Interleaved A,B x N.
set -uo pipefail
root="$(git rev-parse --show-toplevel)"
n="${1:-3}"; seconds="${2:-60}"
outdir="$root/artifacts/hidden-rebuild-ab"; mkdir -p "$outdir"
for i in $(seq 1 "$n"); do
  for arm in A B; do
    "$root/scripts/measure/__hrab-replay.sh" --arm "$arm" --seconds "$seconds" --out "$outdir/$arm-$i.json" || true
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(sys.argv[2], {k:d.get(k) for k in ("arm","frame_p95_ms","renderer_main_busy_pct","renderer_main_cpu_pct","renderer_process_cpu_pct","navigations","rebuild_lines","load_per_core","error")})' "$outdir/$arm-$i.json" "$i" || true
  done
done
