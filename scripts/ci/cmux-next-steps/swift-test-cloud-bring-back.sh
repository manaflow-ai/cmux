#!/usr/bin/env bash
# cmux-next.yml swift-test: "Run CloudBringBack cases in fresh processes", run from Packages/macOS/CmuxNext
# (the step's working-directory); swift-test-fleet-step.sh runs it the same way on the fleet route.
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
#
# The broad pass skips CloudBringBackTests (swift-test-package-tests.sh), so this is where its tests run, each in
# its own `swift test` process (docs/ci/cmux-next-workflow-notes.md#note-232). The tests are the ones the built
# test products list (`swift test list --skip-build`), so a test added to the suite runs here with no edit to
# this file. Until 2026-12-02 this was a fixed list of the 12 tests the suite had on 2026-10-18 (#21612), and
# the 11 added after that ran in no lane. A list that fails, or that names no CloudBringBackTests test, fails
# the step: no case ran. So does a case whose process ran no test (its filter matched none), which would
# otherwise read as a pass.
set -euo pipefail
list="$(mktemp -t cloud-bring-back-list.XXXXXX)" list_errors="$(mktemp -t cloud-bring-back-list-errors.XXXXXX)"
log="$(mktemp -t cloud-bring-back-case.XXXXXX)"
trap 'rm -f "$list" "$list_errors" "$log" "$log.skips"' EXIT
list_status=0
SWIFT_BACKTRACE=enable=no python3 ../../../scripts/ci/run_with_timeout.py \
  --timeout-seconds "${CMUX_SWIFT_TEST_SUITE_TIMEOUT_SECONDS:-300}" \
  -- swift test list --skip-build < /dev/null > "$list" 2> "$list_errors" || list_status=$?
if [[ "$list_status" -ne 0 ]]; then
  cat "$list_errors" >&2
  echo "::error title=CloudBringBack cases::swift test list --skip-build exited $list_status; no CloudBringBack case ran"
  exit 1
fi
# One ID per test, as `swift test list` prints it: Target.CloudBringBackTests/name() or name(_:) for one that
# takes arguments.
id_re='^[A-Za-z_][A-Za-z0-9_]*\.CloudBringBackTests/[A-Za-z_][A-Za-z0-9_]*(\([A-Za-z0-9_:]*\))?$'
cases=()
while IFS= read -r id; do
  [[ "$id" =~ $id_re ]] && cases+=("$id")
done < "$list"
if (( ${#cases[@]} == 0 )); then
  echo "::error title=CloudBringBack cases::swift test list names no CloudBringBackTests test; no CloudBringBack case ran"
  exit 1
fi
echo "CloudBringBack cases: ${#cases[@]} from swift test list"
status=0
failed=()
for id in "${cases[@]}"; do
  # The whole ID, and nothing after it but Swift Testing's source-location part: one test, never another whose
  # name starts with this one's.
  filter="${id//./\\.}"
  filter="${filter//(/\\(}"
  filter="^${filter//)/\\)}(\$|/)"
  echo "Running isolated CloudBringBack case: $id"
  case_status=0
  ../../../scripts/cmux-next/swift-test-with-hang-sampler.sh --skip-build --no-parallel --filter "$filter" \
    | tee "$log" || case_status=$?
  # A test that ran or that its traits skipped (the same-tree cmux-tui missing) is a result; a run of no test is not.
  if (( case_status == 0 )) &&
      ! python3 ../../../scripts/ci/require_swift_test_execution.py --log "$log" --skip-report "$log.skips" > /dev/null; then
    case_status=1
    echo "::error title=CloudBringBack case ran no test::$id: its filter $filter matched no test"
  fi
  if (( case_status != 0 )); then
    (( status == 0 )) && status=$case_status
    failed+=("$id")
    echo "Cloud bring-back case failed: $id (status $case_status)"
  fi
done
if (( ${#failed[@]} > 0 )); then
  echo "::error title=CloudBringBack cases red::${#failed[@]} of ${#cases[@]}: ${failed[*]}"
fi
exit "$status"
