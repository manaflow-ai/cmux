#!/usr/bin/env bash
# The agent toolbar narrowing and widening on a 120 Hz screen, filmed, with the display's measured refresh and the
# clip's real frame rate printed (Leo, 2026-12-16: "83132 need to see 120hz screen and vid"; cmux#83132).
# A thin wrapper: it holds scripts/ci/frame-pacing/vdisplay.m's 120 Hz virtual main display (as
# scripts/measure/webviews-bench-120hz.sh does), then runs window-resize-feel.sh in window mode from a narrow
# start (the corner drag widens the window by 300 pt and back, so the toolbar crosses its narrow widths), and reads
# the film's frame rate with ffprobe.
#   cmux-ci run --class exclusive --measurement --label measure --label gui-session-v1 --display \
#     --script scripts/measure/agent-toolbar-120hz.sh --ref <sha> [--arg=--start=20,30,640,680] \
#     --artifact agent-toolbar-120hz.tar
# Prints "VDISPLAY ready ..." (the helper's own line, p50_ms 8.33 at 120 Hz), "TOOLBAR-120 measured_hz=H clip_fps=F
# clip=PATH", and exits with the film step's status. The film is the app's own display recorder (debug.motion).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
start="--start=20,30,640,680"
for arg in "$@"; do case "$arg" in --start=*) start="$arg" ;; esac; done
out="$(mktemp -d)"
vdisplay_pid=""
cleanup() {
  if [[ -n "$vdisplay_pid" ]]; then kill "$vdisplay_pid" 2>/dev/null || true; wait "$vdisplay_pid" 2>/dev/null || true; fi
}
trap cleanup EXIT
vd="$out/vdisplay"
mkdir -p "$vd/VDisplay.app/Contents/MacOS"
xcrun clang -fobjc-arc -O2 -Wno-deprecated-declarations -framework AppKit -framework CoreVideo \
  scripts/ci/frame-pacing/vdisplay.m -o "$vd/VDisplay.app/Contents/MacOS/VDisplay"
cp scripts/ci/frame-pacing/VDisplay-Info.plist "$vd/VDisplay.app/Contents/Info.plist"
codesign -s - --force "$vd/VDisplay.app" 2>/dev/null || true
GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh \
  "$vd/VDisplay.app/Contents/MacOS/VDisplay" 120 3600 main 1920x1200 > "$vd/out" 2> "$vd/err" &
vdisplay_pid=$!
for _ in $(seq 30); do
  grep -q '^ready\|^error' "$vd/out" 2>/dev/null && break
  kill -0 "$vdisplay_pid" 2>/dev/null || break
  sleep 1  # bounded wait for the helper's own ready line
done
ready="$(grep -m1 '^ready' "$vd/out" 2>/dev/null || true)"
echo "VDISPLAY ${ready:-never reported: $(head -c 300 "$vd/out" "$vd/err" 2>/dev/null)}"
p50="$(printf '%s\n' "$ready" | awk '{print $3}')"
measured="$(awk -v p="${p50:-0}" 'BEGIN{ if (p>0) printf "%.1f", 1000/p; else print 0 }')"
rc=0
./scripts/measure/window-resize-feel.sh --mode=window "$start" --steps 240 || rc=$?
clip=""
if [[ -f window-resize-feel.tar ]]; then
  mkdir -p "$out/films" && tar -xf window-resize-feel.tar -C "$out/films"
  clip="$(find "$out/films" -name '*.mov' | head -n 1)"
fi
fps="none"
if [[ -n "$clip" ]] && command -v ffprobe >/dev/null; then
  fps="$(ffprobe -v error -select_streams v:0 -show_entries stream=avg_frame_rate -of csv=p=0 "$clip" | awk -F/ '{ if ($2>0) printf "%.2f", $1/$2; else print $1 }')"
fi
mkdir -p artifacts
[[ -n "$clip" ]] && cp "$clip" artifacts/agent-toolbar-120hz.mov
# The run's report.json, run.log and app.log ride along, so a failed run says why (the first one left only 16 KB, none of it readable).
[[ -d "$out/films" ]] && (cd "$out/films" && find . \( -name report.json -o -name run.log -o -name app.log \) -print0 | tar -cf "$OLDPWD/artifacts/logs.tar" --null -T -) || true
tar -cf agent-toolbar-120hz.tar -C artifacts . 2>/dev/null || true
echo "TOOLBAR-120 measured_hz=$measured clip_fps=$fps clip=${clip:-none}"
exit "$rc"
