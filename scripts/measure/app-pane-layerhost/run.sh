#!/bin/bash
# App pane, layer-host route: show Doom's frames in a pane with CALayerHost (no capture) and time key to pixel
# against Doom's own window and a ScreenCaptureKit pane.
#
#   scripts/measure/app-pane-layerhost/run.sh OUT [SAMPLES]
#
# OUT gets latency-60hz-{direct,layerhost,sck}.json (the main display), cpu.txt (15 s of the attract demo per
# route) and, on a 120 Hz virtual display, latency-120hz.json and doom-120hz.mp4 (the three side by side, one
# key flipping all three markers). Builds Doom with scripts/cmux-next/doom-timedemo/build.sh (its -cacontext
# and F13 probe) and the two Swift tools here.
#
# The tools capture the display and post keys, so they must run under an app with Screen Recording and
# Accessibility: set LAUNCH to a command prefix that runs its arguments inside such an app (on a fleet Mac,
# the screen-stream eval's CmuxScreenEvalLauncher.app holds both); left empty they run as they are. Doom is started with `open`, so a GUI session
# is needed. Never on a person's Mac: it moves windows and adds a virtual display while it runs.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
out="$(mkdir -p "${1:?usage: run.sh OUT [SAMPLES]}" && cd "$1" && pwd)"
n="${2:-200}"
work="$out/.work"; mkdir -p "$work"
launch=(${LAUNCH:-})

EMSDK_INSTALL=0 bash "$repo/scripts/cmux-next/doom-timedemo/build.sh" "$work/doom" >/dev/null
doom="$(cd -P "$work/doom/current" && pwd)"   # open runs the resolved path; pgrep matches it
swiftc -O "$here/lhbench.swift" -o "$work/lhbench"
clang -fobjc-arc -c "$here/vdisplay.m" -o "$work/vdisplay.o"
swiftc -O -import-objc-header "$here/vdisplay.h" "$here/lhvideo.swift" "$work/vdisplay.o" -o "$work/lhvideo"

start_doom() {  # [-cacontext]: a fresh Doom (ends the one it started before); prints its pid
  if [[ -s "$work/doom.pid" ]]; then kill "$(cat "$work/doom.pid")" 2>/dev/null || true; sleep 0.5; fi
  rm -f "$work/ctx.txt"
  open -n -g "$doom/Doom.app" --args -iwad "$doom/wad/freedoom1.wad" -ontop "$@"
  for _ in $(seq 1 40); do
    if [[ $# -eq 0 || -s "$work/ctx.txt" ]] && pgrep -nf "$doom/Doom.app/Contents/MacOS/doom-window" >/dev/null; then break; fi
    sleep 0.25
  done
  sleep 1.5
  pgrep -nf "$doom/Doom.app/Contents/MacOS/doom-window" | tee "$work/doom.pid"
}

bench() {  # MODE SAMPLES HOLD
  local pid ctx=()
  [[ "$1" == layerhost ]] && ctx=(-cacontext "$work/ctx.txt")
  pid="$(start_doom "${ctx[@]+"${ctx[@]}"}")"
  "${launch[@]+"${launch[@]}"}" "$work/lhbench" --mode "$1" --doom-pid "$pid" --samples "$2" --hold "$3" \
    --ctxfile "$work/ctx.txt" --out "$out/latency-60hz-$1.json"
}

cputime() { ps -o cputime= -p "$1" | awk -F'[:.]' '{ print (NF==4 ? $1*3600+$2*60+$3+$4/100 : $1*60+$2+$3/100) }'; }

for mode in direct layerhost sck; do bench "$mode" "$n" 0; done

: >"$out/cpu.txt"
for mode in direct layerhost sck; do
  bench "$mode" 0 25 >/dev/null & job=$!
  sleep 6
  v="$(pgrep -nf "lhbench --mode $mode")"; d="$(pgrep -nf "$doom/Doom.app/Contents/MacOS/doom-window")"; ws="$(pgrep -x WindowServer)"
  a1="$(cputime "$v")"; b1="$(cputime "$ws")"; c1="$(cputime "$d")"
  sleep 15
  a2="$(cputime "$v")"; b2="$(cputime "$ws")"; c2="$(cputime "$d")"
  awk -v m="$mode" -v a1="$a1" -v a2="$a2" -v b1="$b1" -v b2="$b2" -v c1="$c1" -v c2="$c2" 'BEGIN {
    printf "%s viewer %.1f%% WindowServer %.1f%% Doom %.1f%% (CPU, 15 s)\n", m, (a2-a1)/15*100, (b2-b1)/15*100, (c2-c1)/15*100 }' \
    | tee -a "$out/cpu.txt"
  wait "$job"
done

pid="$(start_doom -cacontext "$work/ctx.txt")"
"${launch[@]+"${launch[@]}"}" "$work/lhvideo" --doom-pid "$pid" --ctxfile "$work/ctx.txt" --samples "$n" --hz 120 --out "$work/video"
cp "$work/video/latency.json" "$out/latency-120hz.json"
cp "$work/video/doom-120hz.mp4" "$out/doom-120hz.mp4"
kill "$pid" 2>/dev/null || true
