#!/usr/bin/env bash
# Runs one webviews bench (webviews/bench/*.bench.ts) in headed Chrome on a 120 Hz virtual main display, so its frame
# rows (frames over 8.33 ms, missed 120 Hz frames) read a display that ticks at 120 Hz. Headless Chromium draws at
# 60 Hz, and the fleet minis' own screens are 60 Hz: this holds scripts/ci/frame-pacing/vdisplay.m's virtual display
# (as scripts/measure/transcript-fling.sh does) and sets BENCH_HEADED=1 (webviews/bench/browsers.ts).
# Runs alone on the worker because it holds a display:
#   cmux-ci run --class exclusive --measurement --label measure --label gui-session-v1 \
#     --script scripts/measure/webviews-bench-120hz.sh --ref <sha> --arg=bench/chat-felt-scroll.bench.ts \
#     [--arg=--vdisplay=HZ] [--arg=BENCH_ARG ...]
# The log's first "webviews-bench-120hz: display:" line is the helper's ready line, with its measured tick interval
# (p50_ms, 8.33 at 120 Hz); a host where the helper does not compile or never reports runs the bench on the real
# display and says so. Exits with the bench's own status.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
. scripts/measure/remove-scratch.sh
bench="" vdisplay_hz="120" bench_args=()
for arg in "$@"; do
  case "$arg" in
    --vdisplay=*) vdisplay_hz="${arg#--vdisplay=}" ;;
    *) if [[ -z "$bench" ]]; then bench="$arg"; else bench_args+=("$arg"); fi ;;
  esac
done
[[ -n "$bench" ]] || { echo "usage: webviews-bench-120hz.sh BENCH_FILE [--vdisplay=HZ] [ARG ...]" >&2; exit 2; }
out="$(mktemp -d)"
vdisplay_pid=""
# shellcheck disable=SC2329 # run by the trap below
cleanup() {
  if [[ -n "$vdisplay_pid" ]]; then kill "$vdisplay_pid" 2>/dev/null || true; wait "$vdisplay_pid" 2>/dev/null || true; fi  # the helper this script started
  measure_remove_scratch "$out"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# Steps run with a per-step HOME: bun and node live under the account's real home (as transcript-fling.sh).
account_home="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
for tool_dir in "$account_home/.bun/bin" "$account_home/.local/node/bin"; do
  [ -n "$account_home" ] && [ -d "$tool_dir" ] && export PATH="$tool_dir:$PATH"
done
RUNNER_TEMP="$out" GITHUB_PATH="$out/bun-path" ./scripts/cmux-next/private-bun.sh
PATH="$(tail -n 1 "$out/bun-path"):$PATH"
export PATH
if [[ -n "$vdisplay_hz" && "$vdisplay_hz" != 0 ]]; then
  vd="$out/vdisplay"
  mkdir -p "$vd/VDisplay.app/Contents/MacOS"
  if xcrun clang -fobjc-arc -O2 -Wno-deprecated-declarations -framework AppKit -framework CoreVideo \
      scripts/ci/frame-pacing/vdisplay.m -o "$vd/VDisplay.app/Contents/MacOS/VDisplay" 2> "$vd/clang.err"; then
    cp scripts/ci/frame-pacing/VDisplay-Info.plist "$vd/VDisplay.app/Contents/Info.plist"
    codesign -s - --force "$vd/VDisplay.app" 2>/dev/null || true
    "$vd/VDisplay.app/Contents/MacOS/VDisplay" "$vdisplay_hz" 3600 main 1920x1200 > "$vd/out" 2> "$vd/err" &
    vdisplay_pid=$!
    for _ in $(seq 20); do
      grep -q '^ready\|^error' "$vd/out" 2>/dev/null && break
      kill -0 "$vdisplay_pid" 2>/dev/null || break
      sleep 1  # bounded wait for the helper's own ready line
    done
    echo "webviews-bench-120hz: display: $(grep -m1 '^ready\|^error' "$vd/out" 2>/dev/null || echo 'the virtual display never reported; measuring on the real display')"
  else
    echo "webviews-bench-120hz: the virtual display helper did not compile; measuring on the real display"
  fi
fi
cd webviews
[[ -d node_modules ]] || bun install --frozen-lockfile
BENCH_HEADED=1 bun run "$bench" ${bench_args[@]+"${bench_args[@]}"}
