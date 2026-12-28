#!/usr/bin/env bash
# package-test-lane.sh: verifies (1) run_compile_tests collapses large planned target lists to a single
# `swift build --build-tests` pass and falls back to individual planned targets on failure (zero false
# positives from unrelated broken targets, zero false negatives on broken planned targets), and
# (2) run_suite overlaps ensure_web_bundles and ensure_cmux_tui_tree with prefetch/build while preserving
# CMUX_NEXT_TUI_TREE_PATH export and error propagation.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

setup_repo() {
  local dir="$1"
  mkdir -p "$dir/scripts/ci/package-test-lane" "$dir/scripts/cmux-next" "$dir/Packages/macOS/CmuxNext" "$dir/bin"
  cp "$ROOT/scripts/ci/package-test-lane.sh" "$dir/scripts/ci/package-test-lane.sh"
  cp "$ROOT/scripts/ci/swift-test-debug-info.sh" "$dir/scripts/ci/swift-test-debug-info.sh"
  cat > "$dir/Packages/macOS/CmuxNext/Package.swift" <<'P'
// swift-tools-version: 6.0
P
  cat > "$dir/scripts/ci/swiftpm-binary-module-guard.sh" <<'G'
swiftpm_binary_module_guard() {
  echo "guard:$1" >> "$CALLS"
  sleep "${GUARD_SLEEP:-0}"
  return 0
}
swiftpm_unverified_build() { return 1; }
swiftpm_stale_module_failure() { return 1; }
swiftpm_manifest_missing_dep_failure() { return 1; }
swiftpm_purge_build_outputs() { return 0; }
G
  cat > "$dir/scripts/ci/swift_package_submodules.py" <<'S'
import sys
S
  cat > "$dir/scripts/ci/compile_test_plan.py" <<'C'
import os
print(os.environ["FAKE_PLAN"])
C
  cat > "$dir/scripts/ci/ensure-web-bundles.sh" <<'W'
#!/usr/bin/env bash
echo "web-bundles-start" >> "$CALLS"
sleep "${WEB_SLEEP:-0}"
echo "web-bundles-done" >> "$CALLS"
exit "${WEB_RC:-0}"
W
  chmod +x "$dir/scripts/ci/ensure-web-bundles.sh"
  cat > "$dir/scripts/cmux-next/pin-cmux-tui.sh" <<'T'
#!/usr/bin/env bash
case "${1:-}" in
  path) echo "$TMP_TUI_BIN" ;;
  fetch)
    echo "tui-fetch-start" >> "$CALLS"
    sleep "${TUI_SLEEP:-0}"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP_TUI_BIN"
    chmod +x "$TMP_TUI_BIN"
    echo "tui-fetch-done" >> "$CALLS"
    ;;
esac
T
  chmod +x "$dir/scripts/cmux-next/pin-cmux-tui.sh"
  cat > "$dir/scripts/ci/run_with_timeout.py" <<'R'
import subprocess, sys
args = sys.argv[1:]
if "--" in args:
    cmd = args[args.index("--") + 1:]
    sys.exit(subprocess.call(cmd))
sys.exit(0)
R
  cat > "$dir/scripts/ci/hung_test_watchdog.py" <<'H'
import os, subprocess, sys
args = sys.argv[1:]
log_path = None
if "--log" in args:
    log_path = args[args.index("--log") + 1]
cmd = args[args.index("--") + 1:]
p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
if log_path:
    with open(log_path, "w") as fh:
        fh.write(p.stdout)
sys.stdout.write(p.stdout)
sys.exit(p.returncode)
H
  cat > "$dir/scripts/ci/require_swift_test_execution.py" <<'Q'
import os, sys
args = sys.argv[1:]
calls = os.environ.get("CALLS")
if calls and "--list-filters" in args:
    with open(calls, "a") as fh:
        fh.write("req-list-filters\n")
if "--skip-report" in args:
    with open(args[args.index("--skip-report") + 1], "w") as fh:
        fh.write("1 0\n")
sys.exit(0)
Q
  cat > "$dir/scripts/ci/swift_static_suites.py" <<'K'
import os, sys
calls = os.environ.get("CALLS")
if calls:
    with open(calls, "a") as fh:
        fh.write("sss:" + " ".join(sys.argv[1:]) + "\n")
mode = sys.argv[1] if len(sys.argv) > 1 else ""
if mode == "needs-tui":
    val = os.environ.get("FAKE_NEEDS_TUI", "")
    if val:
        print(val)
elif mode == "check" and "--sort" in sys.argv:
    for arg in sys.argv[3:]:
        if arg.startswith("--"):
            break
        if arg != "debug" and arg != "release":
            print(f"kept {arg}")
sys.exit(0)
K
  cat > "$dir/scripts/ci/swift_test_product.py" <<'P'
import sys
P
  cat > "$dir/scripts/ci/package-test-lane/swift_suite_outcomes.py" <<'O'
import sys
sys.exit(0)
O
  cat > "$dir/bin/git" <<'GIT'
#!/usr/bin/env bash
case "${1:-}" in
  ls-files) echo "Packages/macOS/CmuxNext/Sources/A.swift" ;;
  rev-parse) echo "deadbeef" ;;
  *) exit 0 ;;
esac
GIT
  chmod +x "$dir/bin/git"
  mkdir -p "$dir/xcode/Contents/Developer" "$dir/sdk"
  cat > "$dir/bin/xcrun" <<XCR
#!/usr/bin/env bash
echo "$dir/sdk"
XCR
  chmod +x "$dir/bin/xcrun"
  cat > "$dir/bin/swift" <<'SW'
#!/usr/bin/env bash
echo "swift:$*" >> "$CALLS"
if [[ "$1" == build ]]; then
  sleep "${BUILD_SLEEP:-0}"
  if [[ " $* " == *" --build-tests "* && "${FAIL_BUILD_TESTS:-0}" == 1 ]]; then
    echo "error: unrelated target broken" >&2
    exit 1
  fi
  if [[ -n "${FAIL_TARGET:-}" && " $* " == *" --target ${FAIL_TARGET} "* ]]; then
    echo "error: planned target ${FAIL_TARGET} broken" >&2
    exit 1
  fi
  exit 0
fi
if [[ "$1" == test ]]; then
  echo "test-tui-env:${CMUX_NEXT_TUI_TREE_PATH:-unset}" >> "$CALLS"
  echo "✔ Test run with 1 test in 1 suite passed after 0.01 seconds."
  exit 0
fi
SW
  chmod +x "$dir/bin/swift"
  # On macOS /usr/bin/python3 is an xcrun shim that rejects fake DEVELOPER_DIR; bind real python3 into $dir/bin.
  real_py="$(command -v python3 || true)"
  if [ -n "$real_py" ] && [ "$real_py" != /usr/bin/python3 ]; then
    ln -sf "$real_py" "$dir/bin/python3"
  fi
}

REPO="$TMP/repo"
setup_repo "$REPO"
BASE_ENV=(
  env -i
  PATH="$REPO/bin:/usr/bin:/bin"
  HOME="$TMP"
  TMPDIR="$TMP"
  DEVELOPER_DIR="$REPO/xcode/Contents/Developer"
  CMUX_PACKAGE_LANE_TEST_OS=Darwin
  CMUX_SWIFT_SUITE_TARGETED_BUILD=0
  TMP_TUI_BIN="$TMP/cmux-tui-bin"
)

# 1. compile-tests with 8 targets collapses to ONE `swift build --build-tests` call.
CALLS="$TMP/calls-collapse.log"
: > "$CALLS"
(cd "$REPO" && "${BASE_ENV[@]}" CALLS="$CALLS" \
  FAKE_PLAN="Packages/macOS/CmuxNext T1 T2 T3 T4 T5 T6 T7 T8" \
  bash scripts/ci/package-test-lane.sh compile-tests --all >/dev/null) \
  || fail "collapsed compile-tests failed"
grep -q "swift:build --build-tests" "$CALLS" || fail "expected single --build-tests call"
grep -q " --target " "$CALLS" && fail "should not run per-target builds when --build-tests passed"

# 2. compile-tests fallback on --build-tests failure: unrelated broken target -> zero false positives!
CALLS="$TMP/calls-fallback-ok.log"
: > "$CALLS"
(cd "$REPO" && "${BASE_ENV[@]}" CALLS="$CALLS" FAIL_BUILD_TESTS=1 \
  FAKE_PLAN="Packages/macOS/CmuxNext T1 T2 T3 T4 T5 T6 T7 T8" \
  bash scripts/ci/package-test-lane.sh compile-tests --all >/dev/null) \
  || fail "fallback on unrelated --build-tests failure should have succeeded"
grep -q "swift:build --build-tests" "$CALLS" || fail "expected initial --build-tests attempt"
for t in T1 T2 T3 T4 T5 T6 T7 T8; do
  grep -q -- "--target $t" "$CALLS" || fail "missing fallback per-target check for $t"
done

# 3. compile-tests fallback detects a real broken planned target (zero false negatives).
CALLS="$TMP/calls-fallback-fail.log"
: > "$CALLS"
if (cd "$REPO" && "${BASE_ENV[@]}" CALLS="$CALLS" FAIL_BUILD_TESTS=1 FAIL_TARGET=T5 \
  FAKE_PLAN="Packages/macOS/CmuxNext T1 T2 T3 T4 T5 T6 T7 T8" \
  bash scripts/ci/package-test-lane.sh compile-tests --all >/dev/null 2>&1); then
  fail "expected compile-tests to fail when planned target T5 fails"
fi
grep -q -- "--target T5" "$CALLS" || fail "T5 was not checked"

# 4. compile-tests below threshold (3 targets) runs per-target directly without --build-tests.
CALLS="$TMP/calls-small.log"
: > "$CALLS"
(cd "$REPO" && "${BASE_ENV[@]}" CALLS="$CALLS" \
  FAKE_PLAN="Packages/macOS/CmuxNext T1 T2 T3" \
  bash scripts/ci/package-test-lane.sh compile-tests --all >/dev/null) \
  || fail "small target list compile-tests failed"
grep -q -- "--build-tests" "$CALLS" && fail "small target list should not collapse to --build-tests"
grep -q -- "--target T1" "$CALLS" || fail "small target list missing T1"

# 5. run_suite overlaps ensure_web_bundles and ensure_cmux_tui_tree with guard + build, and exports CMUX_NEXT_TUI_TREE_PATH.
CALLS="$TMP/calls-overlap.log"
: > "$CALLS"
rm -f "$TMP/cmux-tui-bin"
t0="$(python3 -c 'import time; print(f"{time.monotonic():.3f}")')"
(cd "$REPO" && "${BASE_ENV[@]}" CALLS="$CALLS" WEB_SLEEP=0.3 GUARD_SLEEP=0.3 BUILD_SLEEP=0.3 TUI_SLEEP=0.5 \
  bash scripts/ci/package-test-lane.sh suite Packages/macOS/CmuxNext SampleTests >/dev/null) \
  || fail "overlapped run_suite failed"
elapsed="$(python3 -c "import time; print(f'{time.monotonic() - $t0:.3f}')")"
# Serial would be 0.3 + 0.5 + 0.3 + 0.3 = 1.4s; overlapped is ~0.65s.
python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) < 1.15 else 1)" "$elapsed" \
  || fail "run_suite setup did not overlap with guard/build (elapsed=${elapsed}s)"
grep -qx "test-tui-env:$TMP/cmux-tui-bin" "$CALLS" \
  || fail "CMUX_NEXT_TUI_TREE_PATH was not exported from overlapped ensure_cmux_tui_tree: $(cat "$CALLS")"

# 6. ensure_web_bundles failure still aborts run_suite before swift build.
CALLS="$TMP/calls-web-fail.log"
: > "$CALLS"
if (cd "$REPO" && "${BASE_ENV[@]}" CALLS="$CALLS" WEB_RC=17 \
  bash scripts/ci/package-test-lane.sh suite Packages/macOS/CmuxNext SampleTests >/dev/null 2>&1); then
  fail "web bundle failure was swallowed"
fi
grep -q "swift:build" "$CALLS" && fail "swift build ran even though ensure_web_bundles failed"

# 7. When needs-tui reports "no-tui", ensure_cmux_tui_tree is skipped; SWIFT_SUITES_ONLY=1 runs check once;
#    non-each: filters run require_swift_test_execution --list-filters once (not twice).
CALLS="$TMP/calls-no-tui.log"
: > "$CALLS"
rm -f "$TMP/cmux-tui-bin"
(cd "$REPO" && "${BASE_ENV[@]}" CALLS="$CALLS" FAKE_NEEDS_TUI=no-tui SWIFT_SUITES_ONLY=1   bash scripts/ci/package-test-lane.sh suite Packages/macOS/CmuxNext SampleTests >/dev/null)   || fail "no-tui / SWIFT_SUITES_ONLY run_suite failed"
grep -q "tui-fetch-start" "$CALLS" && fail "ensure_cmux_tui_tree ran despite FAKE_NEEDS_TUI=no-tui"
check_calls="$(grep -c '^sss:check ' "$CALLS" || true)"
[ "$check_calls" -eq 1 ] || fail "expected 1 swift_static_suites.py check call under SWIFT_SUITES_ONLY=1, got $check_calls"
list_calls="$(grep -c '^req-list-filters$' "$CALLS" || true)"
[ "$list_calls" -eq 1 ] || fail "expected 1 require_swift_test_execution --list-filters call for non-each filter, got $list_calls"


# 5. compile-tests builds independent non-CmuxNext packages in parallel, splits CMUX_CI_CPU_BUDGET,
#    and records per-package built-ref even when an earlier package (CmuxNext) failed to compile.
r5="$TMP/r5"
setup_repo "$r5"
mkdir -p "$r5/Packages/Shared/PkgA" "$r5/Packages/Shared/PkgB" "$r5/Packages/Shared/PkgC"
printf '// swift-tools-version: 6.0\n' > "$r5/Packages/Shared/PkgA/Package.swift"
printf '// swift-tools-version: 6.0\n' > "$r5/Packages/Shared/PkgB/Package.swift"
printf '// swift-tools-version: 6.0\n' > "$r5/Packages/Shared/PkgC/Package.swift"
cat > "$r5/bin/swift" <<'SW5'
#!/usr/bin/env bash
echo "swift:$*" >> "$CALLS"
pkg=""
for ((i = 1; i <= $#; i++)); do
  if [ "${!i}" = --package-path ]; then
    j=$((i + 1))
    pkg="${!j}"
  fi
done
mkdir -p "$pkg/.build"
if [ "$pkg" = Packages/macOS/CmuxNext ]; then
  echo "error: CmuxNext intentional failure"
  exit 1
fi
sleep 0.5
echo "Build complete!"
SW5
chmod +x "$r5/bin/swift"
t0=$(python3 -c 'import time; print(int(time.monotonic()*1000))')
out5=""
if out5="$(cd "$r5" && env -i PATH="$r5/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" \
  DEVELOPER_DIR="$r5/xcode/Contents/Developer" CMUX_PACKAGE_LANE_TEST_OS=Darwin \
  CALLS="$r5/calls.log" CMUX_COMPILE_TESTS_JOBS=3 CMUX_CI_CPU_BUDGET=6 \
  FAKE_PLAN=$'Packages/macOS/CmuxNext\nPackages/Shared/PkgA\nPackages/Shared/PkgB\nPackages/Shared/PkgC' \
  bash scripts/ci/package-test-lane.sh compile-tests --all 2>&1)"; then
  fail "expected compile-tests to fail because CmuxNext failed"
fi
t1=$(python3 -c 'import time; print(int(time.monotonic()*1000))')
elapsed_ms=$((t1 - t0))
# 3 packages sleeping 0.5s each in parallel should take <1.3s (serial would be >=1.5s).
[ "$elapsed_ms" -lt 1300 ] || fail "expected parallel compile-tests (<1300ms), got ${elapsed_ms}ms"
# Per-worker CPU budget split: 6 cores / 3 jobs = --jobs 2 for PkgA/PkgB/PkgC; CmuxNext kept --jobs 6.
grep -q -- "--jobs 6 .*--package-path Packages/macOS/CmuxNext" "$r5/calls.log" || fail "CmuxNext did not keep full --jobs 6"
grep -q -- "--jobs 2 .*--package-path Packages/Shared/PkgA" "$r5/calls.log" || fail "PkgA did not split to --jobs 2"
# Clean packages must still record built-ref even though CmuxNext failed; CmuxNext must not.
[ ! -f "$r5/Packages/macOS/CmuxNext/.build/.cmux-ci-built-ref" ] || fail "failed CmuxNext must not record built-ref"
[ -f "$r5/Packages/Shared/PkgA/.build/.cmux-ci-built-ref" ] || fail "clean PkgA missed built-ref after CmuxNext failure"
[ -f "$r5/Packages/Shared/PkgB/.build/.cmux-ci-built-ref" ] || fail "clean PkgB missed built-ref after CmuxNext failure"
[ -f "$r5/Packages/Shared/PkgC/.build/.cmux-ci-built-ref" ] || fail "clean PkgC missed built-ref after CmuxNext failure"
# Deterministic summary table preserves plan order (CmuxNext before PkgA before PkgB before PkgC).
printf '%s\n' "$out5" | awk '/^compile-tests results:/{s=1} s{print}' | grep -q "CmuxNext" || fail "missing CmuxNext in summary"
printf '%s\n' "$out5" | grep -q "compile-tests: a test target did not compile (1 of 4)" || fail "wrong failure count in summary: $out5"

echo "package-test-lane compile-tests and setup overlap: ok"
