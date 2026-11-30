#!/usr/bin/env bash
# Phone to Mac reconnect time (phase 1 of ask-65a499bd46). Leo, 2026-11-30 ~05:50Z: "no, but this is specifically
# phoen to mac and back. it doesnt reconnect fast enough, it doesnt stay healthy fast enough, it doesnt recover well
# enough, ..."
#
# Time-to-usable, p50 and p95 with n>=16, after: the app back in the foreground from the background (5 s, 1 min,
# 10 min, 1 h); Wi-Fi to cellular and back; airplane mode on and off; Mac sleep/wake; a relay or hub restart.
# Targets: from the background, under 1 s to cached content and under 2 s to live; a path change with no visible drop.
#
# leg=link (default, Linux or macOS, no simulator): the real Rust phone client and Mac host in one process behind
# cmux-fault's shapers (cmux-next-ios/rust/crates/cmux-mobile-host/tests/pair_matrix_ios_mac.rs), one process per
# condition, all at once (each condition's statics are its own process's), after one build.
#   scripts/measure/phone-mac-reconnect.sh [cells=bg-5,bg-60,wifi-cell,cell-wifi,airplane,handoff,sleep,failover]
#     [n=16] [paths=direct,relay] [loads=idle,duress] [jobs=4] [seed=0]
#   Long cells (bg-600 and bg-3600 at n=16 are 2.7 h and 16 h in one process): one fleet job per seed range, e.g.
#   for s in 0 4 8 12; do cmux-ci test --timeout 18000 -- bash scripts/measure/phone-mac-reconnect.sh \
#     cells=bg-3600 n=4 seed=$s paths=direct loads=idle; done   # then merge the logs with the report script
# leg=sim (a Mac with Xcode, or the fleet simulator queue): ResumeFromSwitchUITests foreground cells (1 s and 5 s n=20,
# 60 s n=16, 300 s n=3), app foreground to the first terminal frame and first input:
#   cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA --arg test \
#     --arg ui=ResumeFromSwitchUITests/testTerminalAway1and5,ResumeFromSwitchUITests/testTerminalAway60 --artifact artifacts/ios-sim/evidence.zip
#   then: scripts/measure/phone-mac-reconnect-report.py LOGS... --markdown OUT.md --json OUT.json
#
# Out: .build/phone-mac-reconnect/{CELL.log,lines.txt,report.md,report.json}; the report's JSON is what the NOW source
# (leo-workspace tools/now_phone_mac_reconnect_source.py) reads. Results doc: docs/perf/phone-mac-reconnect.md.
set -euo pipefail
cells="bg-5,bg-60,wifi-cell,cell-wifi,airplane,handoff,sleep,failover" n=16 paths="direct,relay" loads="idle,duress"
jobs=4 seed=0 leg=link
for kv in "$@"; do
  case "$kv" in
    cells=*) cells="${kv#*=}" ;;
    n=*) n="${kv#*=}" ;;
    paths=*) paths="${kv#*=}" ;;
    loads=*) loads="${kv#*=}" ;;
    jobs=*) jobs="${kv#*=}" ;;
    seed=*) seed="${kv#*=}" ;;
    leg=*) leg="${kv#*=}" ;;
    *) echo "phone-mac-reconnect.sh: unknown arg '$kv' (cells=, n=, paths=, loads=, jobs=, seed=, leg=)" >&2; exit 2 ;;
  esac
done
cell_re='(loss|latency|handoff|sleep|failover|airplane|wifi-cell|cell-wifi|bg-[0-9]+)'
[[ "$cells" =~ ^$cell_re(,$cell_re)*$ ]] || { echo "phone-mac-reconnect.sh: cells=bg-SECONDS,wifi-cell,cell-wifi,airplane,handoff,sleep,failover" >&2; exit 2; }
[[ "$n" =~ ^[1-9][0-9]{0,2}$ && "$jobs" =~ ^[1-9][0-9]?$ && "$seed" =~ ^[0-9]{1,9}$ ]] || { echo "phone-mac-reconnect.sh: n, jobs, seed are numbers" >&2; exit 2; }
[[ "$paths" =~ ^(direct|relay)(,(direct|relay))?$ && "$loads" =~ ^(idle|duress)(,(idle|duress))?$ ]] || { echo "phone-mac-reconnect.sh: paths=direct,relay loads=idle,duress" >&2; exit 2; }
[[ "$leg" == link ]] || { echo "phone-mac-reconnect.sh: leg=link here; the simulator leg is the cmux-ci run in this header" >&2; exit 2; }

root="$(git rev-parse --show-toplevel)"
cd "$root"
export PATH="$HOME/.cargo/bin:$PATH"
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
work="$root/.build/phone-mac-reconnect"
mkdir -p "$work"
rm -f "$work"/*.log "$work/lines.txt"
target="${PHONE_MAC_RECONNECT_TARGET_DIR:-$work/target}"
echo "RECONNECT-MACHINE host=$(hostname) os=$(uname -sr) cores=$(getconf _NPROCESSORS_ONLN) rev=$(git rev-parse HEAD)"

# One build. cargo -j 2 by default: a lane session cgroup caps memory at 5 GB, and -j 4 was OOM-killed on cmux-mobile-link
# (2026-11-30, exit 137); CARGO_BUILD_JOBS overrides.
started=$SECONDS
(cd cmux-next-ios/rust && CARGO_TARGET_DIR="$target" CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}" \
  cargo test --release --locked -p cmux-mobile-host --test pair_matrix_ios_mac --no-run --message-format=json 2>"$work/build.log" |
  python3 -I -c 'import json, sys
for line in sys.stdin:
    try: d = json.loads(line)
    except ValueError: continue
    if d.get("reason") == "compiler-artifact" and d.get("executable") and d["target"]["name"] == "pair_matrix_ios_mac": print(d["executable"])' \
  >"$work/bench-path.txt") || { tail -40 "$work/build.log"; exit 1; }
bench="$(tail -n 1 "$work/bench-path.txt")"
[[ -x "$bench" ]] || { tail -40 "$work/build.log"; echo "phone-mac-reconnect.sh: no bench binary" >&2; exit 1; }
echo "RECONNECT-BUILD seconds=$((SECONDS - started)) bench=$bench"

# Each condition its own process, `jobs` at a time. A bench's timings are wall clock on an otherwise idle rig, so
# keep jobs well under the core count; the canary in transport-pair-matrix.sh is the cross-run check.
IFS=, read -r -a cell_list <<<"$cells"
started=$SECONDS
run_cell() {
  local cell="$1"
  (cd cmux-next-ios/rust/crates/cmux-mobile-host && PAIRMATRIX_N="$n" PAIRMATRIX_SEED_BASE="$seed" PAIRMATRIX_CONDITIONS="$cell" \
    PAIRMATRIX_LOADS="$loads" PAIRMATRIX_PATHS="$paths" PAIRMATRIX_HOST_OS="$(uname -s | tr '[:upper:]' '[:lower:]')" \
    "$bench" --ignored --nocapture --test-threads 1 pair_matrix_ios_mac >"$work/$cell.log" 2>&1)
  echo "RECONNECT-CELL $cell exit=$? cells=$(grep -c '^PAIRCELL ' "$work/$cell.log" || true)"
}
for cell in "${cell_list[@]}"; do
  while (( $(jobs -rp | wc -l) >= jobs )); do wait -n || true; done
  run_cell "$cell" &
done
wait
echo "RECONNECT-RUN seconds=$((SECONDS - started))"
cat "$work"/*.log | grep -oE 'PAIRCELL(-NA)? \{.*' >"$work/lines.txt" || true
python3 -I scripts/measure/phone-mac-reconnect-report.py "$work/lines.txt" --markdown "$work/report.md" \
  --json "$work/report.json" --rev "$(git rev-parse HEAD)" \
  --command "scripts/measure/phone-mac-reconnect.sh cells=$cells n=$n paths=$paths loads=$loads seed=$seed (host $(hostname))" |
  sed 's/^/RECONNECT-TABLE /'
