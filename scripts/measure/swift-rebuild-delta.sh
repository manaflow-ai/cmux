#!/usr/bin/env bash
# One-file Swift edit, three ways, on one fleet Mac (docs/cmux-next/live-code.md). Every build is the
# live-code build (scripts/live-code/build.sh), so patch.py has the compile commands to reuse:
#   cold    : build.sh of the checkout
#   warm    : build.sh again after a comment is added to CmuxNextDesign/Text/LabelText.swift
#   patch   : the same kind of edit compiled by scripts/live-code/patch.py into the running build, no relink
# result.txt in OUT has the seconds of each.
#   scripts/measure/swift-rebuild-delta.sh OUT
set -uo pipefail
out="$(mkdir -p "${1:?usage: swift-rebuild-delta.sh OUT}" && cd "$1" && pwd)"
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# The builds go to log files; measure_quiet prints a line every 5 min so the fleet does not stop the step as
# silent (CMUX_CI_MEASURE_SILENT_MAX 45 min: a cold host sat 45 min in the cold build on 2026-12-08).
. scripts/measure/build-progress.sh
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
file=Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Text/LabelText.swift
res="$out/result.txt"; : > "$res"
echo "commit $(git rev-parse --short HEAD) host $(hostname -s)" >> "$res"
export CMUX_DEV_BACKEND_MODE=local
# Breakdown of the warm rebuild: swift-driver job timing and xcodebuild per-task timing (same flags cold and warm).
export CMUX_SWIFT_INCREMENTAL_DIAGNOSTICS=1
t=$SECONDS
measure_quiet cold "$out/cold.log" ./scripts/live-code/build.sh "$out/cold" swift-delta debug; rc=$?
echo "cold_build_s $((SECONDS - t)) rc=$rc" >> "$res"
printf "\n// swift-delta %s\n" "$RANDOM" >> "$file"
t=$SECONDS
measure_quiet warm "$out/warm.log" ./scripts/live-code/build.sh "$out/warm" swift-delta debug; rc=$?
echo "warm_one_file_build_s $((SECONDS - t)) rc=$rc" >> "$res"
# Where the warm seconds go: the build timing summary and the driver, compile and link lines of both passes.
grep -hE "Build Timing Summary|^[A-Za-z][A-Za-z ]+\(.*\) +[0-9.]+ ?s|[0-9.]+ seconds|Total Time|CompileSwiftSources|SwiftDriver|Ld |Job finished|Compiling" "$out/warm.log" "$out/warm/reload.log" "$out/warm/reload-2.log" 2>/dev/null | cut -c1-200 | head -120 > "$out/warm-breakdown.txt"
echo "--- warm breakdown ($(wc -l < "$out/warm-breakdown.txt") lines)" >> "$res"; head -60 "$out/warm-breakdown.txt" >> "$res"
git checkout -- "$file"
printf "\n// swift-delta %s\n" "$RANDOM" >> "$file"
t=$SECONDS
python3 scripts/live-code/patch.py --log "$out/warm/xcodebuild.log" --live "$out/live" "$file" > "$out/patch.log" 2>&1; rc=$?
echo "patch_compile_link_s $((SECONDS - t)) rc=$rc" >> "$res"
tail -n 1 "$out/patch.log" >> "$res"
git checkout -- "$file"
# New function: a new func plus a call to it from an existing body, patched into the same live build. The edit
# must change the file (a no-op edit would pass for free), and the patch library must define both symbols.
python3 - "$file" <<"PY"
import sys
p = sys.argv[1]; s = open(p).read()
old = "shape.wraps && shape.truncatesLastVisibleLine ? size.height : nil"
assert old in s, "edit target moved: update swift-rebuild-delta.sh"
s = s.replace(old, "shape.wraps && shape.truncatesLastVisibleLine ? swiftDeltaHeight(size) : nil", 1)
s += "\nprivate func swiftDeltaHeight(_ size: NSSize) -> CGFloat { size.height }\n"
open(p, "w").write(s)
PY
git diff --stat -- "$file" >> "$res"
t=$SECONDS
python3 scripts/live-code/patch.py --log "$out/warm/xcodebuild.log" --live "$out/live" "$file" > "$out/patch-newfunc.log" 2>&1; rc=$?
echo "patch_new_function_s $((SECONDS - t)) rc=$rc" >> "$res"
tail -n 1 "$out/patch-newfunc.log" >> "$res"
dylib="$(sed -n "s/^patch.py: \(.*\.dylib\) lookup_s.*/\1/p" "$out/patch-newfunc.log" | tail -n 1)"
if [ -f "$dylib" ]; then
  echo "new_function_symbol_in_dylib $(nm -gU "$dylib" 2>/dev/null | grep -c swiftDeltaHeight) layoutHeight_replaced $(nm -gU "$dylib" 2>/dev/null | grep -c layoutHeight)" >> "$res"
else
  echo "new_function_symbol_in_dylib no-dylib" >> "$res"
fi
git checkout -- "$file"
# In-app: launch the warm build, patch liveCodeProbe() (CmuxNextControl/Routing/LiveCodeProbe.swift) and read the
# running app's debug.live_probe answer change, so the harness sees the patched function run, not only its symbol.
app="$(sed -n "/^App path:/{n;s/^ *//;p;}" "$out/warm/reload.log" | tail -n 1)"
t=$SECONDS
if [ -d "$app" ]; then
  python3 scripts/measure/live-probe.py --app "$app" --log "$out/warm/xcodebuild.log" --out "$out" > "$out/live-probe.log" 2>&1; rc=$?
else
  echo "no app at '$app'" > "$out/live-probe.log"; rc=1
fi
echo "patched_function_runs_in_app_s $((SECONDS - t)) rc=$rc" >> "$res"
grep "^live_probe" "$out/live-probe.log" >> "$res" || tail -n 3 "$out/live-probe.log" >> "$res"
git checkout -- Packages/macOS/CmuxNext/Sources/CmuxNextControl/Routing/LiveCodeProbe.swift
cat "$res"
exit "$rc"
