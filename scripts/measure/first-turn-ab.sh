#!/usr/bin/env bash
# A new chat's first turn through one acpmux daemon, with the startup gate on and off: N runs each,
# p50 and p95 of session/new, the first update and the end of the turn (ms from the client's `initialize`).
#   gate on : the daemon was just started, so session/new waits on `startup_ready` (hub/startup.rs).
#   gate off: the daemon has been ready for a while (it reports `daemon status` ready before the run).
# Each "on" run starts a fresh daemon; "off" runs share one that is already ready, one fresh folder each.
#   cmux-ci test --setup rust -- 'scripts/measure/first-turn-ab.sh runs=10'
# Arguments: runs=N (10). Needs Claude Code (`claude`) on PATH, or node/npm to install it. Prints one line per
# run, per arm the p50/p95, and a JSON object on its own line (FIRST-TURN-SUMMARY).
set -euo pipefail
runs=10
for arg in "$@"; do
  case "$arg" in
    runs=*) runs="${arg#runs=}" ;;
    *) echo "first-turn-ab: unknown argument $arg" >&2; exit 2 ;;
  esac
done
root="$(git rev-parse --show-toplevel)"
cd "$root"
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
command -v clang >/dev/null || { sudo apt-get update -qq && sudo apt-get install -y -qq clang libclang-dev pkg-config; }
export PATH="$HOME/.cargo/bin:$PATH"
[[ "$(git config --bool core.sparseCheckout)" != true ]] || git sparse-checkout disable
out="$(mktemp -d /tmp/ftab.XXXXXX)"
pids=()
cleanup() { for p in ${pids[@]+"${pids[@]}"}; do kill "$p" 2>/dev/null || true; done; rm -rf "$out"; }
trap cleanup EXIT
if ! command -v claude >/dev/null; then
  npm install -g -s --prefix "$out/npm" @anthropic-ai/claude-code >/dev/null
  export PATH="$out/npm/bin:$PATH"
fi
echo "first-turn-ab: $(claude --version) HEAD=$(git rev-parse HEAD)"
(cd cmux-tui && cargo build --locked --release -p acpmux --bin acpmux 2>&1 | tail -n 1)
bin="${CARGO_TARGET_DIR:-$root/cmux-tui/target}/release/acpmux"
client="$root/scripts/measure/first-turn-ab-client.py"
start_daemon() { # DIR: prints nothing, sets $daemon_pid
  mkdir -p -m 700 "$1" "$1/home" "$1/work"
  scrub=()
  while read -r name; do scrub+=(-u "$name"); done < <(env | grep -o -E '^(ACPMUX|CMUX)[A-Z_]*' || true)
  env ${scrub[@]+"${scrub[@]}"} ACPMUX_HOME="$1/home" ACPMUX_SOCKET="$1/s.sock" "$bin" daemon run >"$1/daemon.log" 2>&1 &
  daemon_pid=$!; pids+=("$daemon_pid")
  for _ in $(seq 100); do [[ -S "$1/s.sock" ]] && break; sleep 0.05; done
  [[ -S "$1/s.sock" ]] || { echo "first-turn-ab: daemon did not bind"; tail -n 20 "$1/daemon.log"; exit 1; }
}
: >"$out/rows.jsonl"
# Warm-up: Claude Code's first run on a host writes its config; not counted.
start_daemon "$out/warm"
ACPMUX_SOCKET="$out/warm/s.sock" timeout 120 python3 -I "$client" "$out/warm/work/w" warm >/dev/null || true
kill "$daemon_pid" 2>/dev/null || true
# Gate on: a fresh daemon per run, the client connects as soon as the socket binds.
# Gate off: one daemon, ready (settled) before its runs.
start_daemon "$out/off"
sleep 5
for ((r = 0; r < runs; r++)); do
  start_daemon "$out/on$r"
  ACPMUX_SOCKET="$out/on$r/s.sock" timeout 120 python3 -I "$client" "$out/on$r/work/r" on | tee -a "$out/rows.jsonl" || true
  kill "$daemon_pid" 2>/dev/null || true
  ACPMUX_SOCKET="$out/off/s.sock" timeout 120 python3 -I "$client" "$out/off/work/r$r" off | tee -a "$out/rows.jsonl" || true
done
python3 -I - "$out/rows.jsonl" <<'PY'
import json, math, sys
arms = {}
for line in open(sys.argv[1]):
    row = json.loads(line)
    if row.get("ok"):
        arms.setdefault(row["arm"], []).append(row)
def pct(v, p):
    v = sorted(v)
    return v[min(len(v) - 1, math.ceil(p / 100 * len(v)) - 1)]
summary = {}
for arm, rows in sorted(arms.items()):
    summary[arm] = {"n": len(rows)}
    for key in ("session_new_ms", "first_update_ms", "turn_end_ms"):
        v = [r[key] for r in rows]
        summary[arm][key] = {"p50": pct(v, 50), "p95": pct(v, 95)}
    print(f"first-turn-ab: gate {arm} n={len(rows)} " + " ".join(f"{k} p50={s['p50']} p95={s['p95']}" for k, s in summary[arm].items() if k != "n"))
print("FIRST-TURN-SUMMARY " + json.dumps(summary))
PY
