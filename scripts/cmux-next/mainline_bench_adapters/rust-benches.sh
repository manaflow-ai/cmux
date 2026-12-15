#!/usr/bin/env bash
# mainline-bench suites over cmux-tui's Rust benches (scripts/cmux-next/mainline-bench.json).
#   rust-benches.sh               the `harness = false` benches that finish in seconds (no criterion in the lockfile)
#   rust-benches.sh terminal-feed cmux-terminal-projection's feed_throughput (PR #84296's build log, painted, ... ms/MiB)
# Each bench runs MAINLINE_BENCH_RUNS (5) times, rounds interleaved; run.py writes the median of the runs.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
cd "$root"
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
runs="${MAINLINE_BENCH_RUNS:-5}"
adapt=(python3 scripts/cmux-next/mainline_bench_adapters/run.py --runs "$runs")
raw=()
[ -n "${MAINLINE_BENCH_RAW:-}" ] && raw=(--raw-dir "$MAINLINE_BENCH_RAW/${1:-rust}")
t0=$SECONDS
case "${1:-rust}" in
  rust)
    # crate:bench. Left out (fleet, 2026-12-15): acpmux's benches (a cold build of acpmux took 33 min on 6 cores),
    # api-compat's rex_parity (146 s a run), cmux-launch-record (outside the cmux-tui workspace).
    benches=(cmux-chat-markdown:parse cmux-palette-ranker:rank cmux-api-compat:version_pin)
    [ -f cmux-tui/crates/cmux-git/benches/parse.rs ] && benches+=(cmux-git:parse)
    cmds=() prefixes=()
    for pb in "${benches[@]}"; do
      crate="${pb%%:*}" bench="${pb#*:}"
      [ -f "cmux-tui/crates/$crate/benches/$bench.rs" ] || continue
      # One build per bench, with the flags its run uses: `-p a -p b` together unifies features differently and
      # the first run would rebuild.
      (cd cmux-tui && cargo bench --locked --no-run -p "$crate" --bench "$bench" 2>&1 | tail -n 2)
      cmds+=(--cmd "cd cmux-tui && cargo bench -q --locked -p $crate --bench $bench")
      prefixes+=(--prefix "rust.${crate//-/_}.$bench")
    done
    echo "mainline-bench: rust build $((SECONDS - t0)) s" >&2
    "${adapt[@]}" --format rust --out .mainline-bench/rust-benches.jsonl "${raw[@]}" "${prefixes[@]}" "${cmds[@]}"
    ;;
  terminal-feed)
    # The test's dev-dependency on Ghostty VT builds from the ghostty-next submodule.
    [ -f ghostty-next/build.zig ] || git submodule update --init ghostty-next
    (cd cmux-tui && cargo test --locked --release -p cmux-terminal-projection --test feed_throughput --no-run 2>&1 | tail -n 3)
    echo "mainline-bench: terminal-feed build $((SECONDS - t0)) s" >&2
    "${adapt[@]}" --format feedbench --out .mainline-bench/terminal-feed.jsonl "${raw[@]}" --prefix terminal_feed \
      --cmd "cd cmux-tui && cargo test -q --locked --release -p cmux-terminal-projection --test feed_throughput -- --ignored --nocapture"
    ;;
  *) echo "rust-benches.sh: unknown suite $1" >&2; exit 2 ;;
esac
echo "mainline-bench: ${1:-rust} $((SECONDS - t0)) s" >&2
