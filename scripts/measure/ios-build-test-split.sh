#!/usr/bin/env bash
# Before/after for Xcode's build/test split, one harness, one Mac (Leo, 2026-11-29, ask-8897af0345: "the xcode build to
# test test without building whatever"). On two fresh DerivedData folders it times the same CmuxMobileKit suite RUNS
# times each way:
#   split: one `xcodebuild build-for-testing`, then RUNS x `xcodebuild test-without-building` (what
#          scripts/ci/cmux-next-ios-sim.sh test and chief-live-perf, and the reliability matrix's tick cells, now run)
#   test:  RUNS x `xcodebuild test` (what they ran before; each run builds, or re-plans the build, first)
# The split runs first, so a warm file cache favours the old way, not the change.
#
#   bash scripts/measure/ios-build-test-split.sh [SUITE] [RUNS]
#   cmux-ci test --setup kernel-free --timeout 5400 -- bash scripts/measure/ios-build-test-split.sh
#
# Writes split.json, the table and the xcodebuild logs to $FAST_CHECKS_OUT (or artifacts/ios-build-test-split) and the
# table to stdout.
set -uo pipefail

suite="${1:-CmuxMobileChiefTests}"
runs="${2:-3}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
. scripts/measure/remove-scratch.sh
tmp="$(mktemp -d "${TMPDIR:-/tmp}/ios-split.XXXXXX")"
# Both DerivedData folders go on every exit, not only after the last run (mktemp-trap.test.py);
# measure_remove_scratch also removes a tree with read-only files in it.
trap 'measure_remove_scratch "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
out="${FAST_CHECKS_OUT:-$root/artifacts/ios-build-test-split}"
mkdir -p "$out"
export DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
echo "host $(hostname -s), $(sysctl -n hw.physicalcpu) cores, $(xcodebuild -version | head -1), suite $suite, runs $runs"

t=$SECONDS
bash scripts/ci/ios_link_ffi.sh "$(sysctl -n hw.physicalcpu)" || { echo "error: no CmuxMobileLinkFFI.xcframework" >&2; exit 1; }
echo "FFI: $((SECONDS - t)) s (not counted)"
udid="$(python3 -I scripts/ci/ios_sim_udid.py)" || exit 1
xcrun simctl boot "$udid" >/dev/null 2>&1 || true
width="$(sysctl -n hw.physicalcpu)"

xcb() {  # xcb DD ACTION LOG: one xcodebuild of the suite; its seconds go in $secs, its exit in $rc (no subshell)
  local dd=$1 action=$2 log=$3 t0=$SECONDS
  (cd cmux-next-ios/CmuxMobileKit && TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH="$width" \
    xcodebuild "$action" -scheme CmuxMobileKit-Package -destination "id=$udid,arch=arm64" -enableCodeCoverage NO \
    -derivedDataPath "$dd" CODE_SIGNING_ALLOWED=NO -quiet "-only-testing:$suite") >"$log" 2>&1
  rc=$?
  secs=$((SECONDS - t0))
  [[ $rc == 0 ]] || tail -40 "$log"
}

rows=() split=() plain=() status=0 rc=0 secs=0
xcb "$tmp/dd-split" build-for-testing "$out/split-build.log"; s=$secs
rows+=("split | build-for-testing | $s s | exit $rc"); split+=("$s")
if [[ $rc != 0 ]]; then
  # No products, so test-without-building has nothing to run: each run would only wait out the runner's connect timeout
  # (about 360 s, "The test runner hung before establishing connection", run 46591026873) and time a hang.
  echo "no number: build-for-testing failed (exit $rc, log $out/split-build.log); neither way was timed" | tee "$out/split.md" >&2
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
  exit 1
fi
for i in $(seq 1 "$runs"); do
  xcb "$tmp/dd-split" test-without-building "$out/split-test-$i.log"; s=$secs; [[ $rc == 0 ]] || status=1
  rows+=("split | test-without-building $i | $s s | exit $rc"); split+=("$s")
done
for i in $(seq 1 "$runs"); do
  xcb "$tmp/dd-test" test "$out/test-$i.log"; s=$secs; [[ $rc == 0 ]] || status=1
  rows+=("test | test $i | $s s | exit $rc"); plain+=("$s")
done
sum() { local n=0 x; for x in "$@"; do n=$((n + x)); done; echo $n; }
total_split=$(sum ${split[@]+"${split[@]}"}) total_test=$(sum ${plain[@]+"${plain[@]}"})
{
  echo "| way | xcodebuild | wall | exit |"
  echo "|---|---|---|---|"
  for r in ${rows[@]+"${rows[@]}"}; do echo "| $r |"; done
  echo
  [[ $status == 0 ]] || echo "no number: a run failed (exit column); the times below are not a comparison"
  echo "split total ${total_split} s (build-for-testing ${split[0]} s + ${runs} test-without-building), test total ${total_test} s (${runs} x test); first run: split $((split[0] + split[1])) s, test ${plain[0]} s"
} | tee "$out/split.md"
python3 -I -c 'import json,sys; a=sys.argv; print(json.dumps({"suite": a[1], "runs": int(a[2]), "split_s": [int(x) for x in a[3].split()], "test_s": [int(x) for x in a[4].split()], "host": a[5]}))' \
  "$suite" "$runs" "${split[*]-}" "${plain[*]-}" "$(hostname -s)" | tee "$out/split.json"
xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
exit $status
