#!/usr/bin/env bash
# Peak memory footprint of scripts/cmux-next/media/make-gif.swift, the GIF a fleet look makes from its clip, on a
# SECONDS-long synthetic clip (default 60) at the look's 50 fps and 720 px (look_flow.py GIF_FPS, GIF_WIDTH).
# Prints make-gif-peak-footprint-bytes, the GIF's size, and a read-back of the GIF (frames, delay, loop), and writes
# the same lines to one report: .build/make-gif-mem/report.txt (cmux-ci run --artifact .build/make-gif-mem/report.txt).
# Why: looks spiked to 7-26 GiB footprint at their GIF step while holding 0.25-0.5 GiB (cmuxterm-hq#59870).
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
"$work/check" "$work/out.gif"
