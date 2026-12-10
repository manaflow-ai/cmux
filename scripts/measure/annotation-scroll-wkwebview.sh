#!/usr/bin/env bash
# Fleet entry for the annotation scroll harness (a real WKWebView, real trackpad gestures):
# scripts/measure/annotation-scroll-wkwebview.swift driven by webviews/scripts/agent-pane/annotation-scroll-wkwebview.ts.
# Leo, 2026-12-09: "make it follow hte scroll a little more without regressing perf"; 2026-12-10: "the
# post-highlight Add to chat thing it needs to also follow". Runs the marker, then the selection's Add to chat
# toolbar (ANNOTATION_SCROLL_TARGET=toolbar), and packs the rows, the raw frames and one video per target
# (first idle run's window snapshots) into artifacts/annotation-scroll.tgz.
#
#   cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/annotation-scroll-wkwebview.sh \
#     --ab BASE,HEAD --artifact artifacts/annotation-scroll.tgz
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
out="$PWD/artifacts/annotation-scroll"
rm -rf "$out" && mkdir -p "$out/raw" "$out/frames"
driver_dir="$(mktemp -d)"
trap 'rm -rf "$driver_dir"' EXIT
driver="$driver_dir/annotation-scroll-wk"
swiftc -O scripts/measure/annotation-scroll-wkwebview.swift -o "$driver"
(cd webviews && bun install --frozen-lockfile >/dev/null)
targets="${ANNOTATION_SCROLL_TARGETS:-marker toolbar}"
for target in $targets; do
  (cd webviews && ANNOTATION_SCROLL_TARGET="$target" ANNOTATION_SCROLL_LABEL="$target" ANNOTATION_SCROLL_RAW="$out/raw" \
    bun scripts/agent-pane/annotation-scroll-wkwebview.ts "$driver" "$out/frames") | tee -a "$out/rows.txt"
done
if command -v ffmpeg >/dev/null; then
  for dir in "$out"/frames/*-stream-off; do
    [ -d "$dir" ] || continue
    ffmpeg -loglevel error -y -framerate 20 -i "$dir/f%04d.png" -vf "scale=trunc(iw/2)*2:trunc(ih/2)*2" \
      -c:v libx264 -pix_fmt yuv420p "$out/$(basename "$dir").mp4" || true
  done
fi
tar -czf artifacts/annotation-scroll.tgz -C artifacts annotation-scroll
grep ANNOTATION_SCROLL_ROW "$out/rows.txt"
