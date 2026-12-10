#!/usr/bin/env bash
# One-file Swift edit, three ways, on one fleet Mac (docs/cmux-next/live-code.md). Every build is the
# live-code build (scripts/live-code/build.sh), so patch.py has the compile commands to reuse:
#   cold    : build.sh of the checkout
#   warm    : build.sh again after a comment is added to CmuxNextDesign/Text/LabelText.swift
#   patch   : the same kind of edit compiled by scripts/live-code/patch.py into the running build, no relink
# result.txt in OUT has the seconds of each.
#   scripts/measure/swift-rebuild-delta.sh OUT
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/out-dir.sh"  # measure_out_dir: never an empty OUT
out="$(measure_out_dir swift-rebuild-delta.sh "${1:-}")" || exit 2
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
source scripts/measure/build-progress.sh  # measure_quiet: a quiet build still prints every 5 min (45-min silent stop)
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
grep -h "^live-code build: built in" "$out/warm.log" | sed "s/^/warm_/" >> "$res" || true
# Where the warm seconds go. build.sh runs reload.sh twice (build, then the relink), each quiet: warm.log holds only
# the progress lines, the xcodebuild output (timing summary, driver jobs) is in each pass's own "==> log:" file.
: > "$out/warm-breakdown.txt"
for pass in reload reload-2; do
  plog="$(sed -n 's/^==> log: //p' "$out/warm/$pass.log" 2>/dev/null | tail -n 1)"
  {
    echo "== $pass: $(grep -h '^==> reload succeeded' "$out/warm/$pass.log" 2>/dev/null | tail -n 1) ($plog)"
    if [ -n "$plog" ] && [ -f "$plog" ]; then
      grep -hE "Build Timing Summary|^[A-Za-z][A-Za-z ]+\(.*\) +[0-9.]+ ?s|[0-9.]+ seconds|Total Time|Job finished|CompileSwiftSources|SwiftDriver|Ld |Linking" "$plog" | cut -c1-200 | head -60
    fi
    if [ -n "$plog" ] && [ -f "$plog.incremental.json" ]; then echo "-- incremental receipt"; head -c 1500 "$plog.incremental.json"; echo; fi
  } >> "$out/warm-breakdown.txt"
done
echo "--- warm breakdown ($(wc -l < "$out/warm-breakdown.txt") lines)" >> "$res"; head -120 "$out/warm-breakdown.txt" >> "$res"
git checkout -- "$file"
printf "\n// swift-delta %s\n" "$RANDOM" >> "$file"
t=$SECONDS
measure_quiet patch "$out/patch.log" python3 scripts/live-code/patch.py --log "$out/warm/xcodebuild.log" --live "$out/live" "$file"; rc=$?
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
measure_quiet patch-newfunc "$out/patch-newfunc.log" python3 scripts/live-code/patch.py --log "$out/warm/xcodebuild.log" --live "$out/live" "$file"; rc=$?
echo "patch_new_function_s $((SECONDS - t)) rc=$rc" >> "$res"
tail -n 1 "$out/patch-newfunc.log" >> "$res"
dylib="$(sed -n "s/^patch.py: \(.*\.dylib\) lookup_s.*/\1/p" "$out/patch-newfunc.log" | tail -n 1)"
if [ -f "$dylib" ]; then
  # swiftDeltaHeight is private, so a local symbol: `nm -gU` (globals only) counted 0 for a dylib that has it.
  echo "new_function_symbol_in_dylib $(nm -U "$dylib" 2>/dev/null | grep -c swiftDeltaHeight) layoutHeight_replaced $(nm -gU "$dylib" 2>/dev/null | grep -c layoutHeight)" >> "$res"
else
  echo "new_function_symbol_in_dylib no-dylib" >> "$res"
fi
git checkout -- "$file"
# In-app: launch the warm build, patch liveCodeProbe() (CmuxNextControl/Routing/LiveCodeProbe.swift) and read the
# running app's debug.live_probe answer change, so the harness sees the patched function run, not only its symbol.
app="$(sed -n "/^App path:/{n;s/^ *//;p;}" "$out/warm/reload.log" | tail -n 1)"
t=$SECONDS
if [ -d "$app" ]; then
  measure_quiet live-probe "$out/live-probe.log" python3 scripts/measure/live-probe.py --app "$app" --log "$out/warm/xcodebuild.log" --out "$out"; rc=$?
else
  echo "no app at '$app'" > "$out/live-probe.log"; rc=1
fi
echo "patched_function_runs_in_app_s $((SECONDS - t)) rc=$rc" >> "$res"
grep -E "^(live_probe|patch.py)" "$out/live-probe.log" >> "$res" || tail -n 3 "$out/live-probe.log" >> "$res"
[ -f "$out/live-probe-live-code.log" ] && tail -n 5 "$out/live-probe-live-code.log" | sed "s/^/live-code.log: /" >> "$res"
git checkout -- Packages/macOS/CmuxNext/Sources/CmuxNextControl/Routing/LiveCodeProbe.swift
cat "$res"
exit "$rc"
