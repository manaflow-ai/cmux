#!/usr/bin/env bash
# check-release-compile.sh must not build into a DerivedData that another run
# left on the host. A shared /tmp/cmux-next-release-compile kept explicit
# precompiled modules (SwiftExplicitPrecompiledModules/CCmuxRdFFI-*.pcm) built
# from an older CCmuxAppFFI xcframework header; the next run with a new FFI pin
# failed with exit 65 ("cmux_rd_ffi.h has been modified since the module file
# was built") on cmuxs-Mac-mini-4 (steps c0601e588400 and 804c1cbc315c,
# 2026-10-06). A stub xcodebuild records the -derivedDataPath it gets.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d /tmp/cmux-release-dd-test.XXXXXX); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/steptmp" "$TMP/dev"
cat > "$TMP/bin/xcodebuild" <<EOF
#!/bin/bash
if [[ "\$1" == "-version" ]]; then echo "Xcode 26.6"; exit 0; fi
# The kept path's binary-module guard resolves packages first; not a build.
for arg in "\$@"; do [[ "\$arg" == -resolvePackageDependencies ]] && exit 0; done
while [[ \$# -gt 0 ]]; do
  [[ "\$1" == ARCHS=* ]] && printf '%s\n' "\$1" >> "$TMP/archs"
  [[ "\$1" == OTHER_SWIFT_FLAGS=* ]] && printf '%s\n' "\$1" >> "$TMP/swiftflags"
  [[ "\$1" == SWIFT_OPTIMIZATION_LEVEL=* || "\$1" == CMUX_SWIFT_OPT_* ]] && printf '%s\n' "\$1" >> "$TMP/sizeopts"
  if [[ "\$1" == "-derivedDataPath" ]]; then
    printf '%s\n' "\$2" >> "$TMP/paths"
    [[ -n "\$(ls -A "\$2" 2>/dev/null)" ]] && echo nonempty >> "$TMP/existed"
    mkdir -p "\$2/Build/Intermediates.noindex/SwiftExplicitPrecompiledModules"
  fi
  shift
done
if [[ "\${STUB_STALE_PCM:-0}" == 1 && ! -e "$TMP/retried" ]]; then
  touch "$TMP/retried"
  echo "error: file '/x/include/CCmuxRdFFI/cmux_rd_ffi.h' has been modified since the module file '/x/CCmuxRdFFI-1.pcm' was built"
  exit 65
fi
exit "\${STUB_XCODEBUILD_STATUS:-0}"
EOF
chmod +x "$TMP/bin/xcodebuild"

run() {
  env -i CMUX_NEXT_RELEASE_FLEET_CAS=off PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP/steptmp" \
    CMUX_CI_STEP_KEY=test-step DEVELOPER_DIR="$TMP/dev" \
    CMUX_XCODEBUILD_HEARTBEAT_SECONDS=1 "$@" \
    /bin/bash "$ROOT/scripts/cmux-next/check-release-compile.sh" ${RC_ARG:+"$RC_ARG"} >"$TMP/out" 2>&1
}
fail() { printf 'FAIL: %s\n' "$1"; cat "$TMP/out"; exit 1; }

# 1. With no argument, two runs on one host get two fresh DerivedData paths
#    (not the old shared /tmp/cmux-next-release-compile), inside the step's
#    TMPDIR, and each run removes its own path when it ends.
rm -f "$TMP/paths" "$TMP/existed"
run || fail "run 1 exited $?"
run || fail "run 2 exited $?"
[[ $(wc -l < "$TMP/paths") -eq 2 ]] || fail "want 2 xcodebuild builds, got $(wc -l < "$TMP/paths")"
first=$(sed -n 1p "$TMP/paths"); second=$(sed -n 2p "$TMP/paths")
[[ "$first" != /tmp/cmux-next-release-compile && "$first" != /private/tmp/cmux-next-release-compile ]] \
  || fail "default DerivedData is the host-shared $first"
[[ "$first" != "$second" ]] || fail "two runs shared the DerivedData $first"
[[ "$first" == "$TMP/steptmp/"* ]] || fail "default DerivedData $first is not in the step TMPDIR"
[[ ! -e "$TMP/existed" ]] || fail "a run started on a DerivedData that held earlier build state"
[[ ! -e "$first" && ! -e "$second" ]] || fail "a run left its DerivedData behind"

# 1b. In a fleet step (CI_JOB_DIR set) the fresh DerivedData goes in the step's job directory on the work
#     volume, not in its TMPDIR, a small disk image per step (lib/build-scratch.sh: steps 7208bc34b3e6,
#     163d9a39e69a, 54b87cad06b9 and 6d3b075b1117 failed with "No space left on device" on 2026-12-02), and is
#     still removed. A job directory the step cannot write (a step run as another user) gives its tmp/;
#     without a job directory it stays in TMPDIR.
rm -f "$TMP/paths"; mkdir -p "$TMP/work/jobs/j1"
run CMUX_CI_WORK_ROOT="$TMP/work" CI_JOB_DIR="$TMP/work/jobs/j1" || fail "fleet run exited $?"
fleet=$(sed -n 1p "$TMP/paths")
[[ "$fleet" == "$TMP/work/jobs/j1/cmux-next-release-compile."* ]] || fail "fleet DerivedData $fleet is not in the job directory"
[[ ! -e "$fleet" ]] || fail "a fleet run left its DerivedData behind"
grep -q "DerivedData $fleet (.* free on " "$TMP/out" || fail "the run did not log its DerivedData and free space"
rm -f "$TMP/paths"; mkdir -p "$TMP/work/jobs/j2/tmp"; chmod 0555 "$TMP/work/jobs/j2"
run CI_JOB_DIR="$TMP/work/jobs/j2" || { chmod 0755 "$TMP/work/jobs/j2"; fail "run with a read-only job directory exited $?"; }
chmod 0755 "$TMP/work/jobs/j2"
[[ "$(sed -n 1p "$TMP/paths")" == "$TMP/work/jobs/j2/tmp/cmux-next-release-compile."* ]] \
  || fail "with a read-only job directory the DerivedData is $(sed -n 1p "$TMP/paths"), not in its tmp/"
rm -f "$TMP/paths"
run CMUX_CI_WORK_ROOT="$TMP/work" || fail "fleet run without CI_JOB_DIR exited $?"
[[ "$(sed -n 1p "$TMP/paths")" == "$TMP/steptmp/"* ]] || fail "without a job directory the DerivedData left TMPDIR"

# 2. A failed build keeps its exit status and still removes its DerivedData.
rm -f "$TMP/paths"
status=0; run STUB_XCODEBUILD_STATUS=65 || status=$?
[[ $status -eq 65 ]] || fail "failed build exited $status (want 65)"
failed=$(sed -n 1p "$TMP/paths")
[[ ! -e "$failed" ]] || fail "a failed run left its DerivedData $failed"

# 3. An explicit path (including a kept owned-worker cache) is
#    used as given and kept for the caller.
rm -f "$TMP/paths"
RC_ARG="$TMP/explicit-dd" run || fail "explicit run exited $?"
[[ $(sed -n 1p "$TMP/paths") == "$TMP/explicit-dd" ]] || fail "explicit DerivedData not used"
[[ -d "$TMP/explicit-dd" ]] || fail "explicit DerivedData was removed"

# 4. A stale PCM in a kept path retries once, dropping derived outputs while
#    retaining downloaded packages. A normal compile failure never retries.
mkdir -p "$TMP/kept-dd/SourcePackages" "$TMP/kept-dd/Build/Products"
touch "$TMP/kept-dd/SourcePackages/package" "$TMP/kept-dd/Build/Products/stale.o"
rm -f "$TMP/paths" "$TMP/retried"
RC_ARG="$TMP/kept-dd" run STUB_STALE_PCM=1 || fail "stale PCM recovery exited $?"
[[ $(wc -l < "$TMP/paths") -eq 2 ]] || fail "stale PCM was not retried exactly once"
[[ -e "$TMP/kept-dd/SourcePackages/package" ]] || fail "recovery removed downloaded packages"
[[ ! -e "$TMP/kept-dd/Build/Products/stale.o" ]] || fail "recovery retained stale build products"
rm -f "$TMP/paths" "$TMP/retried"
status=0; RC_ARG="$TMP/kept-dd" run STUB_XCODEBUILD_STATUS=65 || status=$?
[[ $status -eq 65 && $(wc -l < "$TMP/paths") -eq 1 ]] || fail "ordinary failure retried or lost its status"
rm -f "$TMP/paths" "$TMP/retried"
status=0; RC_ARG="$TMP/kept-dd" run STUB_STALE_PCM=1 STUB_XCODEBUILD_STATUS=66 || status=$?
[[ $status -eq 66 && $(wc -l < "$TMP/paths") -eq 2 ]] || fail "retry failure lost its status or retried again"
rm -f "$TMP/paths" "$TMP/retried"
status=0; run STUB_STALE_PCM=1 || status=$?
[[ $status -eq 65 && $(wc -l < "$TMP/paths") -eq 1 ]] || fail "fresh path retried a stale PCM diagnostic"

# 5. Outside the glaeda pools release-derived-data-path.sh gives
#    $RUNNER_TEMP/cmux-next-release-compile, which hosted macOS runners keep
#    under /Users/runner/_work/_temp, not /tmp. The binary-module guard clears
#    it on a first build, so refusing it failed every such Release compile
#    ("refusing unexpected DerivedData path", from 2026-10-18). Other paths
#    under RUNNER_TEMP stay refused.
RT=$(mktemp -d /var/tmp/cmux-release-rt.XXXXXX); trap 'rm -rf "$TMP" "$RT"' EXIT
mkdir -p "$RT/cmux-next-release-compile/Build/Products" "$RT/cmux-next-release-compile/SourcePackages" "$RT/other/Build"
status=0
RUNNER_TEMP="$RT" /bin/bash "$ROOT/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$RT/cmux-next-release-compile" >"$TMP/out" 2>&1 || status=$?
[[ $status -eq 0 ]] || fail "RUNNER_TEMP DerivedData refused (exit $status)"
[[ ! -e "$RT/cmux-next-release-compile/Build" && -d "$RT/cmux-next-release-compile/SourcePackages" ]] \
  || fail "RUNNER_TEMP DerivedData was not cleared to its packages"
status=0
RUNNER_TEMP="$RT" /bin/bash "$ROOT/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$RT/other" >"$TMP/out" 2>&1 || status=$?
[[ $status -eq 2 && -d "$RT/other/Build" ]] || fail "an unrelated RUNNER_TEMP path was cleared (exit $status)"
mkdir -p "$RT/cmux-scheme-compile/Build"
RUNNER_TEMP="$RT" /bin/bash "$ROOT/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$RT/cmux-scheme-compile" >"$TMP/out" 2>&1 \
  || fail "the scheme compile's RUNNER_TEMP DerivedData was refused"
[[ ! -e "$RT/cmux-scheme-compile/Build" ]] || fail "the scheme compile's RUNNER_TEMP DerivedData was not cleared"
status=0
RUNNER_TEMP="$RT" /bin/bash "$ROOT/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$RT/cmux-next-x/../other" >"$TMP/out" 2>&1 || status=$?
[[ $status -eq 2 && -d "$RT/other/Build" ]] || fail "a .. path escaped the guard (exit $status)"

# 6. The guard gates an rm -rf. A RUNNER_TEMP that is empty, /, a top-level
#    directory or a home directory accepts nothing, and a path is judged where it resolves: a link
#    named like a lane's DerivedData cannot aim the clear elsewhere. Every path
#    here is under $RT or does not exist, so a broken guard removes nothing real.
clear_at() {
  status=0
  env -i PATH=/usr/bin:/bin "$@" /bin/bash "$ROOT/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$path" \
    >"$TMP/out" 2>&1 || status=$?
}
victim="$RT/victim"; mkdir -p "$victim/Build"
top="/$(printf '%s' "$RT" | cut -d/ -f2)"
missing="cmux-next-guard-test-$$-missing"
[[ ! -e "/$missing" && ! -e "$top/$missing" ]] || fail "test paths /$missing or $top/$missing exist"
home="/$(printf '%s' "$HOME" | cut -d/ -f2-3)"
[[ ! -e "$home/$missing" ]] || fail "test path $home/$missing exists"
for spec in "RUNNER_TEMP=/|/$missing" "RUNNER_TEMP=$top|$top/$missing" "RUNNER_TEMP=$home|$home/$missing" "RUNNER_TEMP=|$RT/cmux-next-release-compile" \
  "RUNNER_TEMP=relative|relative/cmux-next-release-compile"; do
  path=${spec#*|}; clear_at "${spec%%|*}"
  [[ $status -eq 2 ]] || fail "${spec%%|*} accepted $path (exit $status)"
done
ln -s "$victim" "$RT/cmux-next-linked"
path="$RT/cmux-next-linked"; clear_at RUNNER_TEMP="$RT"
[[ $status -eq 2 && -d "$victim/Build" ]] || fail "a lane-named link under RUNNER_TEMP cleared $victim (exit $status)"
ln -s "$victim" "$TMP/linked"
path="$TMP/linked"; clear_at RUNNER_TEMP="$RT"
[[ $status -eq 2 && -d "$victim/Build" ]] || fail "a link under /tmp cleared $victim (exit $status)"
path="$RT/./cmux-next-release-compile"; clear_at RUNNER_TEMP="$RT"
[[ $status -eq 2 ]] || fail "a . segment was accepted (exit $status)"
# A RUNNER_TEMP reached through a link is still RUNNER_TEMP.
ln -s "$RT" "$RT-link"; trap 'rm -rf "$TMP" "$RT" "$RT-link"' EXIT
mkdir -p "$RT/cmux-next-release-compile/Build"
path="$RT-link/cmux-next-release-compile"; clear_at RUNNER_TEMP="$RT-link"
[[ $status -eq 0 && ! -e "$RT/cmux-next-release-compile/Build" ]] || fail "a linked RUNNER_TEMP's DerivedData was refused (exit $status)"

# --archs picks the architecture xcodebuild compiles (nightly-next ships an
# x86_64 app); the default stays arm64, and a bad or misplaced flag is refused.
archs_run() {
  rm -f "$TMP/archs"; status=0
  env -i CMUX_NEXT_RELEASE_FLEET_CAS=off PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP/steptmp" \
    CMUX_CI_STEP_KEY=test-step DEVELOPER_DIR="$TMP/dev" CMUX_XCODEBUILD_HEARTBEAT_SECONDS=1 \
    /bin/bash "$ROOT/scripts/cmux-next/check-release-compile.sh" "$@" >"$TMP/out" 2>&1 || status=$?
}
archs_run; [[ $status -eq 0 && "$(cat "$TMP/archs")" == ARCHS=arm64 ]] || fail "default run compiled $(cat "$TMP/archs" 2>/dev/null) (exit $status)"
archs_run --archs x86_64; [[ $status -eq 0 && "$(cat "$TMP/archs")" == ARCHS=x86_64 ]] || fail "--archs x86_64 compiled $(cat "$TMP/archs" 2>/dev/null) (exit $status)"
archs_run --archs x86_64 "$TMP/kept-x86"; [[ $status -eq 0 && "$(cat "$TMP/archs")" == ARCHS=x86_64 ]] || fail "--archs x86_64 with a path compiled $(cat "$TMP/archs" 2>/dev/null) (exit $status)"
for bad in "--archs" "--archs i386" "$TMP/kept-x86 --archs x86_64"; do
  # shellcheck disable=SC2086 # each case is a word list
  archs_run $bad
  [[ $status -eq 2 && ! -e "$TMP/archs" ]] || fail "'$bad' was not refused (exit $status)"
done

# 7. The build setting is OTHER_SWIFT_FLAGS=$(inherited) [bench defines], never a doubled
#    "OTHER_SWIFT_FLAGS=OTHER_SWIFT_FLAGS=...": c6d2865fcf9 passed that to xcodebuild, which then read
#    "-DXcode..." as an input file and failed every plain Release compile (landq 2026-10-25, tip 7921f4febe78).
source "$ROOT/scripts/cmux-next/lib/swift-size-opt.sh"
swift_size_opt_xcodebuild_args > "$TMP/expected-sizeopts"
rm -f "$TMP/swiftflags" "$TMP/sizeopts"
run || fail "the plain release compile exited $?"
[[ "$(cat "$TMP/swiftflags")" == 'OTHER_SWIFT_FLAGS=$(inherited)' ]] \
  || fail "plain OTHER_SWIFT_FLAGS is '$(cat "$TMP/swiftflags")'"
cmp -s "$TMP/expected-sizeopts" "$TMP/sizeopts" \
  || fail "plain Release size settings did not match swift-size-opt.sh"
rm -f "$TMP/swiftflags" "$TMP/sizeopts"
RC_ARG=--bench-hooks run || fail "the bench-hooks release compile exited $?"
# The bench defines come from one shared file (lib/bench-swift-defines.sh, also reload.sh's).
# shellcheck source=../lib/bench-swift-defines.sh
source "$ROOT/scripts/cmux-next/lib/bench-swift-defines.sh"
[[ "$(cat "$TMP/swiftflags")" == "OTHER_SWIFT_FLAGS=\$(inherited) $CMUX_BENCH_SWIFT_DEFINES" ]] \
  || fail "bench OTHER_SWIFT_FLAGS is '$(cat "$TMP/swiftflags")'"
cmp -s "$TMP/expected-sizeopts" "$TMP/sizeopts" \
  || fail "bench-hooks Release size settings did not match swift-size-opt.sh"
rm -f "$TMP/swiftflags" "$TMP/sizeopts"
RC_ARG=--nightly run || fail "the nightly release compile exited $?"
cmp -s "$TMP/expected-sizeopts" "$TMP/sizeopts" \
  || fail "nightly size settings were not passed exactly"
rm -f "$TMP/swiftflags" "$TMP/sizeopts"
RC_ARG=--debug run || fail "the debug compile exited $?"
[[ ! -e "$TMP/sizeopts" ]] || fail "--debug unexpectedly passed Release size settings"

# 8. A measurement step builds the app in <checkout>/.build/DerivedData/cmux-measure (reload.sh,
#    measurement_derived_data_path), which its worker keeps between steps. A step that reused such a folder
#    failed with exit 65 on the lines below: the folder's module of the app FFI was older than the header.
#    Those lines are a stale module, another build error is not; and the clear takes that one folder of the
#    checkout the helper itself is in: no other folder of it, no folder of another checkout, no link.
printf '%s\n' "<unknown>:0: error: file '/checkout/.build/DerivedData/cmux-measure/Build/Products/Release/include/CAcpmuxClientFFI/acpmux_client.h' has been modified since the module file '/checkout/.build/DerivedData/cmux-measure/Build/Intermediates.noindex/SwiftExplicitPrecompiledModules/CAcpmuxClientFFI-B8DKNIPA8HRBV100IOQXLN9HL.pcm' was built" \
  "<unknown>:0: note: size changed from expected 10416 to 11312" "** BUILD FAILED **" > "$TMP/stale.log"
printf '%s\n' "/checkout/Packages/macOS/CmuxNext/Sources/CmuxNextAgentList/AcpmuxClient.swift:12:5: error: cannot find 'missing' in scope" \
  "** BUILD FAILED **" > "$TMP/other.log"
/bin/bash "$ROOT/scripts/cmux-next/stale-pcm-retry-needed.sh" "$TMP/stale.log" \
  || fail "a measurement step's stale module lines were not taken as a stale module"
if /bin/bash "$ROOT/scripts/cmux-next/stale-pcm-retry-needed.sh" "$TMP/other.log"; then
  fail "another build error was taken as a stale module"
fi
CO="$RT/checkout"; MEASURE="$CO/.build/DerivedData/cmux-measure"
mkdir -p "$CO/scripts/cmux-next" "$MEASURE/Build/Products" "$MEASURE/SourcePackages" \
  "$CO/.build/DerivedData/cmux-one/Build" "$RT/other-checkout/.build/DerivedData/cmux-measure/Build"
cp "$ROOT/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$CO/scripts/cmux-next/"
checkout_clear() {
  status=0
  env -i PATH=/usr/bin:/bin /bin/bash "$CO/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$1" >"$TMP/out" 2>&1 || status=$?
}
checkout_clear "$MEASURE"
[[ $status -eq 0 ]] || fail "the measurement DerivedData of the helper's own checkout was refused (exit $status)"
[[ ! -e "$MEASURE/Build" && -d "$MEASURE/SourcePackages" ]] || fail "the measurement DerivedData was not cleared to its packages"
checkout_clear "$CO/.build/DerivedData/cmux-one"
[[ $status -eq 2 && -d "$CO/.build/DerivedData/cmux-one/Build" ]] || fail "another DerivedData of the checkout was cleared (exit $status)"
checkout_clear "$RT/other-checkout/.build/DerivedData/cmux-measure"
[[ $status -eq 2 && -d "$RT/other-checkout/.build/DerivedData/cmux-measure/Build" ]] \
  || fail "another checkout's measurement DerivedData was cleared (exit $status)"
checkout_clear "$MEASURE/../cmux-one"
[[ $status -eq 2 && -d "$CO/.build/DerivedData/cmux-one/Build" ]] || fail "a .. path from the measurement DerivedData was cleared (exit $status)"
rm -rf "$MEASURE"; ln -s "$victim" "$MEASURE"
checkout_clear "$MEASURE"
[[ $status -eq 2 && -d "$victim/Build" ]] || fail "a link named like the measurement DerivedData cleared $victim (exit $status)"
# A warm DEV slot: its checkout (~/Projects/cmux-warm/slot-a) clears its own dd-live and dd-debug in
# ~/Library/Caches/cmux-warm/slot-a, never another slot's, another folder of its cache, or a link named like one;
# a checkout of the same name outside ~/Projects/cmux-warm clears none.
WH="$RT/warm-home"; WCO="$WH/Projects/cmux-warm/slot-a"; WDD="$WH/Library/Caches/cmux-warm/slot-a"
mkdir -p "$WCO/scripts/cmux-next" "$WDD/dd-live/Build" "$WDD/dd-live/SourcePackages" "$WDD/dd-debug/Build" \
  "$WDD/app/Build" "$WH/Library/Caches/cmux-warm/slot-b/dd-live/Build" "$RT/elsewhere/slot-a/scripts/cmux-next"
cp "$ROOT/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$WCO/scripts/cmux-next/"
cp "$ROOT/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$RT/elsewhere/slot-a/scripts/cmux-next/"
warm_clear() {
  status=0
  env -i PATH=/usr/bin:/bin HOME="$WH" /bin/bash "$1/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$2" >"$TMP/out" 2>&1 || status=$?
}
warm_clear "$WCO" "$WDD/dd-live"
[[ $status -eq 0 ]] || fail "the warm slot's own dd-live was refused (exit $status: $(cat "$TMP/out"))"
[[ ! -e "$WDD/dd-live/Build" && -d "$WDD/dd-live/SourcePackages" ]] || fail "the warm slot's dd-live was not cleared to its packages"
warm_clear "$WCO" "$WDD/dd-debug"
[[ $status -eq 0 && ! -e "$WDD/dd-debug/Build" ]] || fail "the warm slot's own dd-debug was not cleared (exit $status)"
warm_clear "$WCO" "$WDD/app"
[[ $status -eq 2 && -d "$WDD/app/Build" ]] || fail "another folder of the warm slot's cache was cleared (exit $status)"
warm_clear "$WCO" "$WH/Library/Caches/cmux-warm/slot-b/dd-live"
[[ $status -eq 2 && -d "$WH/Library/Caches/cmux-warm/slot-b/dd-live/Build" ]] || fail "another warm slot's dd-live was cleared (exit $status)"
mkdir -p "$WDD/dd-live/Build"
warm_clear "$RT/elsewhere/slot-a" "$WDD/dd-live"
[[ $status -eq 2 && -d "$WDD/dd-live/Build" ]] || fail "a slot-a checkout outside ~/Projects/cmux-warm cleared the warm dd-live (exit $status)"
rm -rf "$WDD/dd-debug"; ln -s "$victim" "$WDD/dd-debug"
warm_clear "$WCO" "$WDD/dd-debug"
[[ $status -eq 2 && -d "$victim/Build" ]] || fail "a link named like the warm slot's dd-debug cleared $victim (exit $status)"
# An ios-live slot: its test checkout (SLOT/test-src) clears one folder of its own slot's SLOT/test-dd,
# never test-dd itself, a folder below one, another slot's, or a link named like one.
SLOT="$RT/slots/1"; mkdir -p "$SLOT/test-src/scripts/cmux-next" "$SLOT/test-dd/dd-ui/Build" "$SLOT/test-dd/dd-ui/SourcePackages" \
  "$SLOT/test-dd/dd/Build/x" "$RT/slots/2/test-dd/dd-ui/Build" "$SLOT/checkout/scripts/cmux-next"
cp "$ROOT/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$SLOT/test-src/scripts/cmux-next/"
cp "$ROOT/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$SLOT/checkout/scripts/cmux-next/"
slot_clear() {
  status=0
  env -i PATH=/usr/bin:/bin /bin/bash "$1/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$2" >"$TMP/out" 2>&1 || status=$?
}
slot_clear "$SLOT/test-src" "$SLOT/test-dd/dd-ui"
[[ $status -eq 0 ]] || fail "the slot's own test DerivedData was refused (exit $status)"
[[ ! -e "$SLOT/test-dd/dd-ui/Build" && -d "$SLOT/test-dd/dd-ui/SourcePackages" ]] || fail "the slot's dd-ui was not cleared to its packages"
slot_clear "$SLOT/test-src" "$SLOT/test-dd"
[[ $status -eq 2 && -d "$SLOT/test-dd/dd/Build" ]] || fail "the slot's whole test-dd was cleared (exit $status)"
slot_clear "$SLOT/test-src" "$SLOT/test-dd/dd/Build"
[[ $status -eq 2 && -d "$SLOT/test-dd/dd/Build/x" ]] || fail "a folder below one of test-dd's was cleared (exit $status)"
slot_clear "$SLOT/test-src" "$RT/slots/2/test-dd/dd-ui"
[[ $status -eq 2 && -d "$RT/slots/2/test-dd/dd-ui/Build" ]] || fail "another slot's DerivedData was cleared (exit $status)"
slot_clear "$SLOT/checkout" "$SLOT/test-dd/dd"
[[ $status -eq 2 && -d "$SLOT/test-dd/dd/Build" ]] || fail "a checkout not named test-src cleared the slot's test-dd (exit $status)"
rm -rf "$SLOT/test-dd/dd"; ln -s "$victim" "$SLOT/test-dd/dd"
slot_clear "$SLOT/test-src" "$SLOT/test-dd/dd"
[[ $status -eq 2 && -d "$victim/Build" ]] || fail "a link named like a slot DerivedData cleared $victim (exit $status)"
# An empty path and / are refused. These two run with a stand-in rm that only records its call, so a broken
# guard removes nothing.
mkdir -p "$TMP/norm"
printf '%s\n' '#!/bin/bash' "echo \"\$*\" >> \"$TMP/rm-calls\"" > "$TMP/norm/rm"; chmod +x "$TMP/norm/rm"
no_rm_clear() {
  status=0
  env -i PATH="$TMP/norm:/usr/bin:/bin" /bin/bash "$CO/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$1" >"$TMP/out" 2>&1 || status=$?
}
no_rm_clear ""
[[ $status -ne 0 && ! -e "$TMP/rm-calls" ]] || fail "an empty path was accepted (exit $status)"
no_rm_clear /
[[ $status -eq 2 && ! -e "$TMP/rm-calls" ]] || fail "the path / was accepted (exit $status)"

printf 'release compile DerivedData tests: ok\n'
