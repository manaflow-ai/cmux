#!/usr/bin/env bash
# cmux-next.yml swift-test: "Run main-thread-heavy suites in their own process".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
#
# Each suite starts only when its run limit fits before the job's deadline (JOB_END_EPOCH, set by the
# job's "Select Xcode" step via scripts/ci/job_deadline.sh). Before this, a job whose earlier shards
# crashed ran suite after suite into the job's timeout-minutes, and the runner cancelled it with no
# verdict. Now the suites that do not fit are named in one red and the job ends with its results.
set -uo pipefail
# shellcheck source=../job_deadline.sh
source ../../../scripts/ci/job_deadline.sh
swift_test_debug_info_args=()
if [[ "${CMUX_SWIFT_TEST_USE_DEBUG_INFO_ARGS:-}" == 1 && -f ../../../scripts/ci/swift-test-debug-info.sh ]]; then
  # shellcheck source=../swift-test-debug-info.sh
  source ../../../scripts/ci/swift-test-debug-info.sh
fi
status=0
skipped=()
runs="$(python3 ../../../scripts/cmux-next/main-thread-heavy-suites.py Tests --targets "$SWIFT_TARGETS" --runs)" || exit 1
while read -r suite hang stuck; do
  [[ -n "$suite" ]] || continue
  end="$(job_deadline_epoch)"
  if [[ -n "$end" ]] && (( $(date +%s) + hang + ${JOB_DEADLINE_LEAVE_SECONDS:-90} > end )); then
    skipped+=("$suite")
    continue
  fi
  echo "::group::$suite (run limit ${hang} s, stuck limit ${stuck} s)"
  # Only the suite's own test bundle starts; without this every bundle of the package does (swift_test_product.py).
  product="$(python3 ../../../scripts/ci/swift_test_product.py . "$suite")" || product=""
  log="$(mktemp -t heavy-suite.XXXXXX)"
  if ! CMUX_NEXT_TEST_HANG_SECONDS="$hang" CMUX_NEXT_TEST_STUCK_SECONDS="$stuck" \
      ../../../scripts/cmux-next/swift-test-with-hang-sampler.sh ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --skip-build --no-parallel ${product:+--test-product "$product"} --filter "${suite//./\\.}\\b" < /dev/null 2>&1 | tee "$log"; then
    status=1
    echo "::error title=main-thread-heavy suite red::$suite"
  # `swift test` ends with 0 when its filter matches no test. A suite whose tests are all skipped still counts them.
  elif ! grep -aqE 'Test run with [1-9][0-9]* test|Executed [1-9][0-9]* test' "$log"; then
    status=1
    echo "::error title=main-thread-heavy suite ran no test::$suite"
  fi
  rm -f "$log"
  echo "::endgroup::"
done < <(printf '%s\n' "$runs")
if (( ${#skipped[@]} > 0 )); then
  status=1
  echo "::error title=main-thread-heavy suites not run::${#skipped[@]} suites did not fit before the job's deadline at $(job_deadline_hhmm "$end") (JOB_END_EPOCH): ${skipped[*]}"
fi
exit "$status"
