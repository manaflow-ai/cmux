#!/usr/bin/env bash
# One-file Swift edit, three ways, on one fleet Mac (docs/cmux-next/live-code.md). Every build is the
# live-code build (scripts/live-code/build.sh), so patch.py has the compile commands to reuse:
#   cold    : build.sh of the checkout
#   warm    : build.sh again after a comment is added to CmuxNextDesign/Text/TitleRoll.swift
#   patch   : the same kind of edit compiled by scripts/live-code/patch.py into the running build, no relink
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
export CMUX_DEV_BACKEND_MODE=local
# Breakdown of the warm rebuild: swift-driver job timing and xcodebuild per-task timing (same flags cold and warm).
export CMUX_SWIFT_INCREMENTAL_DIAGNOSTICS=1
# Breakdown of the warm rebuild: swift-driver job timing and xcodebuild per-task timing (same flags cold and warm).
export CMUX_SWIFT_INCREMENTAL_DIAGNOSTICS=1
t=$SECONDS
./scripts/live-code/build.sh "$out/cold" swift-delta debug > "$out/cold.log" 2>&1; rc=$?
echo "cold_build_s $((SECONDS - t)) rc=$rc" >> "$res"
printf '\n// swift-delta %s\n' "$RANDOM" >> "$file"
t=$SECONDS
./scripts/live-code/build.sh "$out/warm" swift-delta debug > "$out/warm.log" 2>&1; rc=$?
echo "warm_one_file_build_s $((SECONDS - t)) rc=$rc" >> "$res"
grep -E "Build Timing Summary|seconds|CompileSwiftSources|SwiftDriver|Ld " "$out/warm/xcodebuild.log" 2>/dev/null | head -80 > "$out/warm-breakdown.txt"
echo "warm_breakdown: $out/warm-breakdown.txt" >> "$res"
grep -E "Build Timing Summary|seconds|CompileSwiftSources|SwiftDriver|Ld " "$out/warm/xcodebuild.log" 2>/dev/null | head -80 > "$out/warm-breakdown.txt"
echo "warm_breakdown: $out/warm-breakdown.txt" >> "$res"
git checkout -- "$file"
printf '\n// swift-delta %s\n' "$RANDOM" >> "$file"
t=$SECONDS
python3 scripts/live-code/patch.py --log "$out/warm/xcodebuild.log" --live "$out/live" "$file" > "$out/patch.log" 2>&1; rc=$?
echo "patch_compile_link_s $((SECONDS - t)) rc=$rc" >> "$res"
tail -n 3 "$out/patch.log" >> "$res"
git checkout -- "$file"
# New function: a new func plus a call to it from an existing body, patched into the same live build.
python3 - "$file" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
s = s.replace("shape.wraps && shape.truncatesLastVisibleLine ? size.height : nil", "shape.wraps && shape.truncatesLastVisibleLine ? swiftDeltaHeight(size) : nil", 1)
s += "\nprivate func swiftDeltaHeight(_ size: NSSize) -> CGFloat { size.height }\n"
open(p, "w").write(s)
PY
t=$SECONDS
python3 scripts/live-code/patch.py --log "$out/warm/xcodebuild.log" --live "$out/live" "$file" > "$out/patch-newfunc.log" 2>&1; rc=$?
echo "patch_new_function_s $((SECONDS - t)) rc=$rc" >> "$res"
tail -n 3 "$out/patch-newfunc.log" >> "$res"
git checkout -- "$file"
# New function: a new func plus a call to it from an existing body, patched into the same live build.
python3 - "$file" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
s = s.replace("shape.wraps && shape.truncatesLastVisibleLine ? size.height : nil", "shape.wraps && shape.truncatesLastVisibleLine ? swiftDeltaHeight(size) : nil", 1)
s += "\nprivate func swiftDeltaHeight(_ size: NSSize) -> CGFloat { size.height }\n"
open(p, "w").write(s)
PY
t=$SECONDS
python3 scripts/live-code/patch.py --log "$out/warm/xcodebuild.log" --live "$out/live" "$file" > "$out/patch-newfunc.log" 2>&1; rc=$?
echo "patch_new_function_s $((SECONDS - t)) rc=$rc" >> "$res"
tail -n 3 "$out/patch-newfunc.log" >> "$res"
git checkout -- "$file"
cat "$res"
