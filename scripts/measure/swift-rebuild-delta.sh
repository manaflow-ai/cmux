#!/usr/bin/env bash
# One-file Swift edit, three ways, on one fleet Mac (docs/cmux-next/live-code.md):
#   cold    : reload.sh --tag build of the checkout, fresh derived data
#   warm    : the same build again after a comment is added to CmuxNextDesign/Text/TitleRoll.swift
#   patch   : the same edit compiled as a live-code patch (scripts/live-code/patch.py), no relink
# result.txt in OUT has the seconds of each.
#   scripts/measure/swift-rebuild-delta.sh OUT
set -uo pipefail
out="$(mkdir -p "${1:?usage: swift-rebuild-delta.sh OUT}" && cd "$1" && pwd)"
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
for sub in ghostty ghostty-next; do
  [ -e "$sub/.git" ] || git submodule update --init --depth 1 "$sub"
done
if [ ! -f GhosttyKit.xcframework/Info.plist ]; then
  rm -rf GhosttyKit.xcframework
  if [ -z "${GHOSTTYKIT_ARCHIVE_CACHE_DIR:-}" ] && [ -n "${CI_SHARED_CACHE_DIR:-}" ]; then
    export GHOSTTYKIT_ARCHIVE_CACHE_DIR="$CI_SHARED_CACHE_DIR/ghosttykit-archives"
  fi
  ./scripts/download-prebuilt-ghosttykit.sh
fi
file=Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Text/TitleRoll.swift
res="$out/result.txt"; : > "$res"
echo "commit $(git rev-parse --short HEAD) host $(hostname -s)" >> "$res"
t=$SECONDS
CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag swift-delta --config debug --build-only > "$out/cold.log" 2>&1
echo "cold_build_s $((SECONDS - t)) exit_ok=$?" >> "$res"
printf '\n// swift-delta %s\n' "$RANDOM" >> "$file"
t=$SECONDS
CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag swift-delta --config debug --build-only > "$out/warm.log" 2>&1
echo "warm_one_file_build_s $((SECONDS - t))" >> "$res"
log="$(sed -n 's/^==> log: //p' "$out/warm.log" | tail -n 1)"
if [ -f "$log" ]; then
  printf '\n// swift-delta %s\n' "$RANDOM" >> "$file"
  t=$SECONDS
  python3 scripts/live-code/patch.py --log "$log" --module CmuxNextDesign --live "$out/live" "$file" > "$out/patch.log" 2>&1
  echo "patch_compile_link_s $((SECONDS - t)) rc=$?" >> "$res"
  tail -n 3 "$out/patch.log" >> "$res"
fi
cat "$res"
