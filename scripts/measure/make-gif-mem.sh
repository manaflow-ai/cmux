#!/usr/bin/env bash
# Peak memory footprint of scripts/cmux-next/media/make-gif.swift, the GIF a fleet look makes from its clip, on a
# SECONDS-long synthetic clip (default 60) at the look's 50 fps and 720 px (look_flow.py GIF_FPS, GIF_WIDTH).
# Prints make-gif-peak-footprint-bytes, the GIF's size, and a read-back of the GIF (frames, delay, loop), and writes
# the same lines to one report: .build/make-gif-mem/report.txt (cmux-ci run --artifact .build/make-gif-mem/report.txt).
# First it checks make-gif's output on short clips (make-gif-mem[CASE]: lines; any failure stops the run): one with no
# change is one frame as long as the clip, one held then partly moving matches the clip, and frames make-gif cannot
# read (MAKE_GIF_UNREADABLE) keep their time.
#   scripts/measure/make-gif-mem.sh [SECONDS]
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
seconds="${1:-60}"
work="$(mktemp -d)"
out="$root/.build/make-gif-mem"
mkdir -p "$out"
exec > >(tee "$out/report.txt")
trap 'rm -rf "$work"' EXIT
swiftc -O -o "$work/clip" "$root/scripts/measure/make-gif-mem-clip.swift"
swiftc -O -o "$work/check" "$root/scripts/measure/make-gif-mem-check.swift"
swiftc -O -o "$work/make-gif" "$root/scripts/cmux-next/media/make-gif.swift"
"$work/clip" "$work/still.mp4" 3 still
"$work/make-gif" "$work/still.mp4" "$work/still.gif" 50 720
still=$("$work/check" "$work/still.gif" "$work/still.mp4" still)
echo "$still"
[[ "$still" == *"]: frames=1 "* ]] || { echo "make-gif-mem[still]: a clip with no change should be one frame"; exit 1; }
"$work/clip" "$work/partial.mp4" 4 partial
"$work/make-gif" "$work/partial.mp4" "$work/partial.gif" 50 720
"$work/check" "$work/partial.gif" "$work/partial.mp4" partial
MAKE_GIF_UNREADABLE=0,1,7,150,199 "$work/make-gif" "$work/partial.mp4" "$work/unreadable.gif" 50 720
"$work/check" "$work/unreadable.gif" "$work/partial.mp4" unreadable
"$work/clip" "$work/in.mp4" "$seconds"
echo "make-gif-mem: clip ${seconds}s, $(stat -f %z "$work/in.mp4") bytes"
start=$(date +%s)
/usr/bin/time -l "$work/make-gif" "$work/in.mp4" "$work/out.gif" 50 720 2> "$work/time.txt"
end=$(date +%s)
peak=$(awk '/peak memory footprint/ {print $1}' "$work/time.txt")
rss=$(awk '/maximum resident set size/ {print $1}' "$work/time.txt")
echo "make-gif-peak-footprint-bytes $peak"
echo "make-gif-max-rss-bytes $rss"
echo "make-gif-seconds $((end - start))"
echo "make-gif-gif-bytes $(stat -f %z "$work/out.gif")"
"$work/check" "$work/out.gif" "$work/in.mp4"
