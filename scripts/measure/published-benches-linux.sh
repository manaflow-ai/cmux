#!/usr/bin/env bash
# The published benchmarks (RFD 0167 row 18): resume, move, fork, build and the long session under
# load, on a fleet Linux host. cmuxterm-hq docs/benchmarks/README.md publishes what this prints.
#   cmux-ci test --setup rust --requires-linux -- scripts/measure/published-benches-linux.sh [parts=resume,fork,move,build,soak] [samples=20] [soak_secs=120] [soak_ticked=1] [moves=5]
# soak_secs=28800 is the 8 h session. It is ticked, not soaked: its turns run back to back at the paced session's
# turn counts (tests/published_bench.rs), so it takes minutes; soak_ticked=0 is the old wall-time run. Fleet only.
# Prints PUBLISHED-BENCH <json> lines (schema cmux.published-bench.v1), one per part, then all of them
# as one JSON object ({"rows": [...]}) on the last line.
set -euo pipefail
parts=resume,fork,move,build,soak
samples=20
soak_secs=120
soak_ticked=1
moves=5
for arg in "$@"; do
  case "$arg" in
    parts=*) parts="${arg#parts=}" ;;
    samples=*) samples="${arg#samples=}" ;;
    soak_secs=*) soak_secs="${arg#soak_secs=}" ;;
    soak_ticked=*) soak_ticked="${arg#soak_ticked=}" ;;
    moves=*) moves="${arg#moves=}" ;;
    *) echo "published-benches-linux.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
has() { [[ ",$parts," == *",$1,"* ]]; }
if [[ "$(uname -s)" != Linux ]] && { has resume || has fork || has soak; }; then
  echo "published-benches-linux.sh: resume, fork and soak require a Linux worker" >&2
  exit 2
fi
root="$(git rev-parse --show-toplevel)"
cd "$root"
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
command -v clang >/dev/null || { sudo apt-get update -qq && sudo apt-get install -y -qq clang libclang-dev pkg-config; }
export PATH="$HOME/.cargo/bin:$PATH"
out="$(mktemp -d)"
: >"$out/rows.log"
trap 'rm -rf "$out"' EXIT
cd "$root/cmux-tui"

if has build; then
  # Cold: a fresh target dir, the registry already fetched (what a fleet runner's first build of a
  # head pays). Warm: one source file touched, the incremental rebuild an edit pays.
  cargo fetch --locked >/dev/null 2>&1 || true
  cold="$out/cold-target"
  # A failed build prints its errors and gives no row; the other parts still run.
  build() {
    CARGO_TARGET_DIR="$cold" cargo build --locked --release -p acpmux --bin acpmux >"$out/build.log" 2>&1 \
      || { echo "cargo build failed:"; grep -E -A12 '^error' "$out/build.log" | head -n 80; return 1; }
  }
  start=$(date +%s.%N)
  if build && mid=$(date +%s.%N) && touch crates/acpmux/src/main.rs && build; then
  end=$(date +%s.%N)
  python3 - "$start" "$mid" "$end" <<'PY'
import json, os, socket, sys
start, mid, end = map(float, sys.argv[1:])
print("PUBLISHED-BENCH " + json.dumps({
    "schema": "cmux.published-bench.v1", "bench": "build",
    "what": "cargo build --locked --release -p acpmux --bin acpmux: cold (fresh target dir, registry fetched), then warm after touching src/main.rs",
    "cold_s": round(mid - start, 1), "warm_s": round(end - mid, 1),
    "host": {"name": socket.gethostname(), "cpus": os.cpu_count()}}))
PY
  fi
  rm -rf "$cold"
fi | tee -a "$out/rows.log"

bench_status=0
if has resume || has fork || has soak; then
  tests=()
  has resume && tests+=(resume)
  has fork && tests+=(fork)
  has soak && tests+=(soak)
  PUBLISHED_BENCH_SAMPLES="$samples" PUBLISHED_BENCH_SOAK_SECS="$soak_secs" PUBLISHED_BENCH_SOAK_TICKED="$soak_ticked" \
    cargo test --locked -p acpmux --release --test published_bench -- --ignored --nocapture \
    --test-threads 1 --exact ${tests[@]+"${tests[@]}"} >"$out/bench.log" 2>&1 || bench_status=$?
  # The test harness prints `test NAME ... ` before a test's own output, on the same line.
  grep -oE 'PUBLISHED-BENCH \{.*\}' "$out/bench.log" | tee -a "$out/rows.log" || true
  grep -E '^test result' "$out/bench.log" || true
  # A build or test failure prints its own end, so a run with no row says why.
  if [[ "$bench_status" != 0 ]]; then
    echo "published_bench exited ${bench_status}:"
    tail -n 40 "$out/bench.log"
  fi
fi

move_status=0
expected_moves=0
if has move; then
  # Two real daemons on one host: `acpmux session move` of a chat with history, an image, picks, a
  # draft and a composer; the move_matrix test times the CLI call. Its three cells, $moves times.
  move_tests=(
    move_matrix::a_claude_style_chat_moves_with_every_payload
    move_matrix::a_codex_style_chat_moves_with_every_payload
    move_matrix::a_hibernated_claude_style_chat_moves_and_resumes
  )
  expected_moves=$((moves * ${#move_tests[@]}))
  : >"$out/move.log"
  for _ in $(seq "$moves"); do
    if ! cargo test --locked -p acpmux --release --test transfer_cli -- --nocapture \
      --test-threads 1 --exact "${move_tests[@]}" >"$out/move-run.log" 2>&1; then
      move_status=1
      echo "move_matrix failed:"
      tail -n 30 "$out/move-run.log"
    fi
    grep -E '^MATRIX [^ ]+ moved ' "$out/move-run.log" >>"$out/move.log" || true
  done
  python3 - "$out/move.log" <<'PY' | tee -a "$out/rows.log"
import json, os, re, socket, sys
UNIT = {"ns": 1e-9, "µs": 1e-6, "us": 1e-6, "ms": 1e-3, "s": 1}
samples, red = [], 0
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    # `MATRIX <harness> moved green: <Duration Debug> <receipt>`; anything else is a red cell.
    m = re.search(r" moved green: ([0-9.]+)(ns|µs|us|ms|s)(?![A-Za-z])", line)
    if m:
        samples.append(round(float(m.group(1)) * UNIT[m.group(2)] * 1000, 1))
    else:
        red += 1
        print("move: not a green move:", line[:200].rstrip(), file=sys.stderr)
samples.sort()
at = lambda p: samples[round((len(samples) - 1) * p)] if samples else None
print("PUBLISHED-BENCH " + json.dumps({
    "schema": "cmux.published-bench.v1", "bench": "move",
    "what": "acpmux session move between two daemons on one host (move_matrix: claude, codex, hibernated claude)",
    "move_ms": {"n": len(samples), "p50": at(0.5), "p95": at(0.95), "max": samples[-1] if samples else None},
    "red": red, "host": {"name": socket.gethostname(), "cpus": os.cpu_count()}}))
PY
fi

{ grep -h '^PUBLISHED-BENCH ' "$out/rows.log" || true; } | python3 -c '
import json, sys
parts, expected_moves, bench_status, move_status = sys.argv[1:]
rows = [json.loads(line.split(" ", 1)[1]) for line in sys.stdin]
print(json.dumps({"rows": rows}))
missing = set(parts.split(",")) - {row["bench"] for row in rows}
if missing:
    print("Missing benchmark rows: " + ", ".join(sorted(missing)), file=sys.stderr)
    sys.exit(1)
for row in rows:
    if row["bench"] == "move" and (row["move_ms"]["n"] != int(expected_moves) or row["red"]):
        print(f"Expected {expected_moves} successful timed moves", file=sys.stderr)
        sys.exit(1)
sys.exit(int(bench_status != "0" or move_status != "0"))
' "$parts" "$expected_moves" "$bench_status" "$move_status"
