#!/usr/bin/env bash
# mainline-bench suites over webviews benches (scripts/cmux-next/mainline-bench.json).
#   webviews.sh micro       bench/*.bench.ts micro benches that print PERF_ROW lines and finish in seconds
#   webviews.sh diff-cache  bench/line-diff.bench.ts (PR #84160) and bench/sealed-pages.bench.ts (PR #84175)
#   webviews.sh hostpush    src/pages/settings/hostPushBench.test.tsx (PR #84241: push ms per settings page)
#   webviews.sh hotspot     scripts/hotspot-profiler.ts (PR #84263: CDP script/layout/recalc ms per scenario)
# Each bench runs MAINLINE_BENCH_RUNS (5) times, rounds interleaved; run.py writes the median of the runs.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
cd "$root"
suite="${1:?suite}"
runs="${MAINLINE_BENCH_RUNS:-5}"
out=".mainline-bench/webviews-$suite.jsonl"
adapt=(python3 scripts/cmux-next/mainline_bench_adapters/run.py --runs "$runs" --out "$out")
[ -n "${MAINLINE_BENCH_RAW:-}" ] && adapt+=(--raw-dir "$MAINLINE_BENCH_RAW/$suite")
t0=$SECONDS
(cd webviews && { bun install --frozen-lockfile >/dev/null 2>&1 || bun install >/dev/null; })
echo "mainline-bench: bun install $((SECONDS - t0)) s" >&2
bench_cmds() { # files under webviews/bench that exist at this commit
  for f in "$@"; do [ -f "webviews/bench/$f" ] && printf '%s\n' --cmd "cd webviews && bun bench/$f"; done
}
case "$suite" in
  micro)
    # About 45 s a round on a fleet worker (2026-12-15). Left out: god-length-curve (over 4 min), state-growth
    # (exits 1 on the fleet), agent-activity-groups (13 s for sub-0.1 ms rows), and benches with no PERF_ROW.
    mapfile -t cmds < <(bench_cmds fast-hotpaths.bench.ts session-store-change.bench.ts edit-turns-stream.bench.ts \
      agent-activity-filter-typing.bench.ts agent-activity-scrub.bench.ts live-turn-rows.bench.ts \
      markdown-estimate-lex.bench.ts transcript-view-rows.bench.ts page-row-store.bench.ts million-event-chat.bench.ts)
    "${adapt[@]}" --format perf-row --prefix webui "${cmds[@]}"
    ;;
  diff-cache)
    mapfile -t cmds < <(bench_cmds line-diff.bench.ts sealed-pages.bench.ts)
    "${adapt[@]}" --format perf-row --prefix webui "${cmds[@]}"
    ;;
  hostpush)
    "${adapt[@]}" --format hostpush --prefix settings_host_push \
      --cmd "cd webviews && HOST_PUSH_BENCH=1 bun test src/pages/settings/hostPushBench.test.tsx"
    ;;
  hotspot)
    # Heavy-tailed: layout_ms read 22 and 302 ms on identical code, so never fewer than 5 runs.
    [ "$runs" -lt 5 ] && runs=5
    # One production build of the pane for all runs: the first run builds it into $dist (about 70 s on a fleet
    # worker), the others serve it (--dist reuses a dir that has index.html).
    dist="$(mktemp -d "${TMPDIR:-/tmp}/mainline-hotspot-dist.XXXXXX")"
    trap 'rm -rf "$dist"' EXIT
    "${adapt[@]}" --runs "$runs" --format hotspot --prefix hotspot --timeout-s 240 \
      --cmd "cd webviews && bun scripts/hotspot-profiler.ts --json --dist '$dist'"
    ;;
  *) echo "webviews.sh: unknown suite $suite" >&2; exit 2 ;;
esac
echo "mainline-bench: $suite $((SECONDS - t0)) s" >&2
