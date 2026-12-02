#!/usr/bin/env bash
# orchestrator-16-ab.sh REF... : webviews/bench/orchestrator-16.bench.ts at each REF on this one machine, so commits
# compare in one harness (goal competitive-orchestrator-16; the probe's rows come from a new host each run).
# Each REF gets ORCH_ROUNDS (default 3) quiet-picked rounds, interleaved over PASSES (default 2) so a host stall hits
# both sides. Env passes through: PARENT_RATE, CHILD_RATE, CHANGE_RATE (a 2x duress run), ORCH_PROFILE=1.
# Run at a pushed PR head: cmux-ci test -- 'bash scripts/measure/orchestrator-16-ab.sh HEAD e46cd1ac'
set -euo pipefail
[ $# -ge 1 ] || { echo "usage: orchestrator-16-ab.sh REF..." >&2; exit 2; }
root=$(git rev-parse --show-toplevel)
work=$(mktemp -d)
trap 'for d in "$work"/*/; do git -C "$root" worktree remove --force "$d" 2>/dev/null || true; done; rm -rf "$work"' EXIT
git -C "$root" fetch -q --depth=200 origin feat-cmux-next 2>/dev/null || true
i=0
for ref in "$@"; do
  i=$((i + 1))
  sha=$(git -C "$root" rev-parse --verify -q "$ref^{commit}" || { git -C "$root" fetch -q --depth=1 origin "$ref" && git -C "$root" rev-parse FETCH_HEAD; })
  git -C "$root" worktree add -q --detach "$work/$i" "$sha"
  # The bench file is the head's so every side runs one harness.
  cp "$root/webviews/bench/orchestrator-16.bench.ts" "$work/$i/webviews/bench/orchestrator-16.bench.ts"
  (cd "$work/$i/webviews" && bun install --frozen-lockfile >/dev/null 2>&1 || bun install >/dev/null)
  echo "ref $i: $ref = ${sha:0:9}"
done
(cd "$work/1/webviews" && bash ../scripts/ci/ensure-system-chrome.sh >/dev/null 2>&1 || true)
echo "host $(hostname) nproc $(nproc) load $(cut -d' ' -f1-3 /proc/loadavg)"
for pass in $(seq 1 "${PASSES:-2}"); do
  i=0
  for ref in "$@"; do
    i=$((i + 1))
    echo "=== pass $pass ref $i ($ref)"
    (cd "$work/$i/webviews" && ORCH_ROUNDS="${ORCH_ROUNDS:-3}" timeout 900 bun bench/orchestrator-16.bench.ts 16 "${SECONDS_PER_ROUND:-20}" 2>&1 \
      | grep -E "PERF_ROW|round|self|incl|^ +[0-9.]+ ms|top" | head -400) || echo "bench failed: $?"
  done
done
