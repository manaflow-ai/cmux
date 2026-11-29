#!/usr/bin/env bash
# Same-host before/after for bench/orchestrator-16.bench.ts: the PR's webviews/src files at BASE vs HEAD,
# alternated in one job so both sides see the same host. Usage: bench/orchestrator-16-ab.sh [BASE_REF]
# Env: AB_PASSES (default 3), AB_DURESS=1 also runs both sides at 2x rates. Restores HEAD's files on exit.
# AB_PATCH=FILE (a `git diff BASE HEAD -- webviews/src`) stands in for BASE on a depth-1 CI checkout:
# before is HEAD with FILE reversed.
set -uo pipefail
cd "$(dirname "$0")/.."
if [ -n "${AB_PATCH:-}" ]; then
  BASE="HEAD minus $AB_PATCH"
  mapfile -t FILES < <(git apply --numstat "$AB_PATCH" | cut -f3 | sed 's|^webviews/||')
else
  BASE=$(git merge-base "${1:-origin/feat-cmux-next}" HEAD)
  mapfile -t FILES < <(git diff --name-only "$BASE" HEAD -- src)
fi
[ ${#FILES[@]} -gt 0 ] || { echo "no webviews/src changes against $BASE"; exit 1; }
trap 'git checkout -q HEAD -- "${FILES[@]}"' EXIT
side() {
  git checkout -q HEAD -- "${FILES[@]}"
  [ "$1" = before ] || return 0
  if [ -n "${AB_PATCH:-}" ]; then (cd .. && git apply -R "$AB_PATCH"); else git checkout -q "$BASE" -- "${FILES[@]}"; fi
}
run() {
  local line
  line=$(bun bench/orchestrator-16.bench.ts 16 30 2>&1 | grep '^{' | tail -1)
  echo "$line" | jq -c '{p50:.frame_ms.p50,p95:.frame_ms.p95,p99:.frame_ms.p99,mean:.frame_ms.mean,idle_p99:.idle_frame_ms.p99,over16:.frames_over_16ms,events_per_s,changes_per_s}' 2>/dev/null || echo "(no summary) $line"
}
echo "base $BASE, files: ${FILES[*]}"
for pass in $(seq 1 "${AB_PASSES:-3}"); do
  for s in before after; do side $s; echo "$s pass $pass $(run)"; done
done
if [ "${AB_DURESS:-1}" = 1 ]; then
  for s in before after; do side $s; echo "duress-2x $s $(PARENT_RATE=40 CHILD_RATE=16 CHANGE_RATE=4 run)"; done
fi
