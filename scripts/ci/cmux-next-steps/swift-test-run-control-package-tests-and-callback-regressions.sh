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
status=0
../../../scripts/cmux-next/swift-test-with-hang-sampler.sh ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --skip-build --filter 'CmuxNextControlTests' \
  --skip CLISurfaceParityTests --skip "$MAIN_THREAD_HOLDERS" || status=$?
held=0
../../../scripts/cmux-next/swift-test-with-hang-sampler.sh ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --skip-build --no-parallel --filter "$MAIN_THREAD_HOLDERS" || held=$?
(( status == 0 && held == 0 ))
