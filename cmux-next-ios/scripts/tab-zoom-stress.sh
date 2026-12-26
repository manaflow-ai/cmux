#!/usr/bin/env bash
# The Safari-layout tab transitions bench (TabZoomStressUITests) on a fleet simulator.
#
# Runs the whole matrix: every transition T1-T8 of the tab grid's zoom and its grid transitions, both card shapes
# (safari, viewport: the `tabs.cardShape` developer switch; a build without the switch draws safari for both), and
# both fixtures (S: a 150-tab workspace whose terminals print, whose chats stream, under a busy Mac; M: 6 idle tabs),
# at least 10 repetitions each, measured by the app's own frame log (CMUX_TABS_FRAME_LOG, a DEBUG/Demo build).
# The UI tests build the app in the Demo configuration (optimized, with the DEBUG developer surface).
#
# Usage:
#   cmux-next-ios/scripts/tab-zoom-stress.sh [--ref SHA] [--via auto|slot|fleet] [--only TEST[,TEST...]]
#                                            [--out DIR] [--video] [--report EVIDENCE.zip|DIR]
#
#   --ref SHA     the commit to measure (pushed; default HEAD, which must be pushed)
#   --via         scripts/ci/ios-sim-run's route: a warm ios-live slot first, then the fleet (default auto)
#   --only        some of testStressSafari, testStressViewport, testEasySafari, testEasyViewport (default all four)
#   --out DIR     where the evidence and the report go (default artifacts/tab-zoom-stress/<UTC time>-<sha8>)
#   --video       also record the simulator's screen (ui-video.mp4); recording loads the host, so compare frame
#                 times between runs made the same way
#   --report X    no run: report an evidence.zip (or a folder of console logs) from an earlier run
#
# Output: one `TABZOOM_BENCH {json}` line per repetition (fixture, shape, transition, its missed frames, its start
# latency from the input, frames over 8.3 ms, main-thread turns over a frame, the display rate), a summary table per
# fixture, shape and transition, and the verdict. Files in --out: evidence.zip, bench.jsonl (the lines), report.md.
#
# Exit: 0 when bar 1 (no missed frame: no interval over 1.5 display frames from a transition's first moving frame to
# its settle) and bar 2 (start latency <= 34 ms for T1, T2, T4, T5, <= 67 ms for T3, T6, T7, T8, worst case) hold in
# every repetition; 1 when either fails; 2 when the run produced no measurements.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
top="$(git -C "$here" rev-parse --show-toplevel)"
die() { echo "tab-zoom-stress: $*" >&2; exit 2; }

ref=""; via="auto"; only=""; out=""; video=0; report=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --ref) ref="${2:?--ref SHA}"; shift 2 ;;
    --via) via="${2:?--via auto|slot|fleet}"; shift 2 ;;
    --only) only="${2:?--only TEST[,TEST...]}"; shift 2 ;;
    --out) out="${2:?--out DIR}"; shift 2 ;;
    --video) video=1; shift ;;
    --report) report="${2:?--report EVIDENCE.zip|DIR}"; shift 2 ;;
    -h|--help) awk 'NR > 1 && /^set -/ {exit} NR > 1' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument $1 (--help)" ;;
  esac
done
[[ "$via" =~ ^(auto|slot|fleet)$ ]] || die "--via auto|slot|fleet"

# The fixture and shape of each test asked for, so a test that crashed before its first line fails the run.
expect=""
IFS=, read -r -a tests <<<"${only:-testStressSafari,testStressViewport,testEasySafari,testEasyViewport}"
for t in "${tests[@]}"; do
  [[ "$t" =~ ^test(Stress|Easy)(Safari|Viewport)$ ]] || die "--only: $t is not one of the four tests"
  fixture=M; [[ "${BASH_REMATCH[1]}" == Stress ]] && fixture=S
  shape=safari; [[ "${BASH_REMATCH[2]}" == Viewport ]] && shape=viewport
  expect+="${expect:+,}$fixture/$shape"
done

if [[ -n "$report" ]]; then
  exec python3 -I "$here/tab_zoom_stress_report.py" "$report" --expect "$expect" ${out:+--out "$out"}
fi

cd "$top"
if [[ -z "$ref" ]]; then
  ref="$(git rev-parse HEAD)"
  git branch -r --contains "$ref" 2>/dev/null | grep -q . || die "HEAD ($ref) is not pushed: push it, or pass --ref SHA"
fi
ref="$(git rev-parse "$ref^{commit}")"
out="${out:-artifacts/tab-zoom-stress/$(date -u +%Y%m%dT%H%M%SZ)-${ref:0:8}}"
mkdir -p "$out"

ui="TabZoomStressUITests"
if [[ -n "$only" ]]; then
  ui=""
  IFS=, read -r -a tests <<<"$only"
  for t in "${tests[@]}"; do
    ui+="${ui:+,}TabZoomStressUITests/$t"
  done
fi
args=(--ref "$ref" --arg test --arg "ui=$ui" --arg config=demo --artifact "$out/evidence.zip" --timeout 10800)
[[ "$video" -eq 1 ]] && args+=(--arg video)
echo "tab-zoom-stress: $ref, ui=$ui, via $via, out $out" >&2
status=0
"$top/scripts/ci/ios-sim-run" --via "$via" "${args[@]}" || status=$?
[[ -f "$out/evidence.zip" ]] || die "the run left no evidence.zip (exit $status)"
python3 -I "$here/tab_zoom_stress_report.py" "$out/evidence.zip" --expect "$expect" --out "$out"
