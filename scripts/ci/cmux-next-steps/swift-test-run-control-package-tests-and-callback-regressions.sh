#!/usr/bin/env bash
# cmux-next.yml swift-test: "Run control package tests and callback regressions".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -uo pipefail
swift_test_debug_info_args=()
if [[ "${CMUX_SWIFT_TEST_USE_DEBUG_INFO_ARGS:-}" == 1 && -f ../../../scripts/ci/swift-test-debug-info.sh ]]; then
  # shellcheck source=../swift-test-debug-info.sh
  source ../../../scripts/ci/swift-test-debug-info.sh
fi
# A suite that runs the main run loop inside a test (CFRunLoopRunInMode, RunLoop.main.run) keeps the main actor to itself
# for as long as that run lasts: every main-actor test beside it stands still. In the shared run about 300 tests start at
# once, so the control requests of up to 40 of them passed their 20 s deadline ("browser.page.right did not finish within
# 19999 ms", 2026-12-25: 32 of a base run's 38 issues). MAIN_THREAD_HOLDERS names such suites by hand and two were missing;
# the sources say which they are, so they are read here and run one at a time with the named ones.
nested=""
while IFS= read -r file; do
  while IFS= read -r suite; do nested="${nested:+$nested|}$suite"; done \
    < <(sed -nE 's/^[^\/"]*(struct|class|enum|actor) ([A-Za-z0-9_]+Tests)([^A-Za-z0-9_].*)?$/\2/p' "$file")
done < <(grep -rlE --include='*.swift' '(^|[^A-Za-z0-9_])(CFRunLoopRun(InMode)?|RunLoop\.(main|current)\.run)\(' Tests/CmuxNextControlTests | sort)
if [[ -n "$nested" ]]; then
  MAIN_THREAD_HOLDERS="$MAIN_THREAD_HOLDERS|CmuxNextControlTests\\.($nested)\\b"
  echo "suites with a nested main run loop, run one at a time: ${nested//|/ }"
fi
status=0
../../../scripts/cmux-next/swift-test-with-hang-sampler.sh ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --skip-build --filter 'CmuxNextControlTests' \
  --skip CLISurfaceParityTests --skip "$MAIN_THREAD_HOLDERS" || status=$?
held=0
../../../scripts/cmux-next/swift-test-with-hang-sampler.sh ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --skip-build --no-parallel --filter "$MAIN_THREAD_HOLDERS" || held=$?
(( status == 0 && held == 0 ))
