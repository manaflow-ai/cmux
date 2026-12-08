#!/usr/bin/env bash
# pr-media-gif-memory.sh: ffmpeg's peak resident memory making pr-media.py's gif of one synthetic clip, the old
# one-pass graph (split before palettegen, which held every frame: tens of GB on a build Mac, 2026-12-03) against
# gif_passes' two passes (palette into a file, then the frames). Same clip, same fps/width/dither.
#
# usage: scripts/measure/pr-media-gif-memory.sh [SECONDS]   (default 90; a 1280x800 60 fps testsrc2 clip)
# CI:    cmux-ci test -- 'set -o pipefail; scripts/measure/pr-media-gif-memory.sh 90'
set -uo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
command -v ffmpeg >/dev/null && [ -x /usr/bin/time ] || { command -v apt-get >/dev/null && sudo apt-get update -qq && sudo apt-get install -y -qq ffmpeg time >/dev/null; } || { echo "no ffmpeg"; exit 3; }
ffmpeg -nostdin -loglevel error -y -f lavfi -i testsrc2=size=1280x800:rate=60:duration=${1:-90} -c:v libx264 -preset ultrafast -pix_fmt yuv420p clip.mp4
echo "clip: ${1:-90} s, 1280x800, 60 fps"
peak() { if [ "$(uname)" = Darwin ]; then /usr/bin/time -l "$@" 2>&1 >/dev/null | awk '/maximum resident/{printf "%.0f MB\n", $1/1048576}'; else /usr/bin/time -v "$@" 2>&1 >/dev/null | awk -F: '/Maximum resident/{printf "%.0f MB\n", $2/1024}'; fi; }
CH="fps=50,scale=w='min(900\,iw)':h=-1:flags=lanczos"
echo -n "before (one pass, split): "; peak ffmpeg -nostdin -loglevel error -y -i clip.mp4 -filter_complex "$CH,split[frames][forpalette];[forpalette]palettegen=stats_mode=diff[palette];[frames][palette]paletteuse=dither=bayer:bayer_scale=3" -loop 0 before.gif
echo -n "after pass 1 (palette): "; peak ffmpeg -nostdin -loglevel error -y -t 120 -i clip.mp4 -filter_complex "$CH,palettegen=stats_mode=diff" -frames:v 1 -update 1 p.png
echo -n "after pass 2 (frames):  "; peak ffmpeg -nostdin -loglevel error -y -t 120 -i clip.mp4 -i p.png -filter_complex "[0:v]$CH[f];[f][1:v]paletteuse=dither=bayer:bayer_scale=3" -loop 0 after.gif
ls -l before.gif after.gif | awk '{print $5, $9}'
cmp -s before.gif after.gif && echo identical || echo "gifs differ (expected: same palette stats, separate runs)"
