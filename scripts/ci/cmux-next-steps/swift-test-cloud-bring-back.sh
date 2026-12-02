#!/usr/bin/env bash
# cmux-next.yml swift-test: "Run CloudBringBack cases in fresh processes", run from Packages/macOS/CmuxNext
# (the step's working-directory); swift-test-fleet-step.sh runs it the same way on the fleet route.
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
#
# The broad pass skips CloudBringBackTests (swift-test-package-tests.sh), so this is where its tests run. The tests
# are the ones the built test products list (`swift test list --skip-build`), so a test added to the suite runs
# here with no edit to this file. Until 2026-12-02 this was a fixed list of the 12 tests the suite had on
# 2026-10-18 (#21612), and the 11 added after that ran in no lane.
#
# With this tree's cmux-tui, each test runs in its own `swift test` process: a round trip launches two daemons and
# can starve the next test's 60-second action deadline (docs/ci/cmux-next-workflow-notes.md#note-232). Without it,
# the suite's trait skips every test and no daemon starts, so they all run in one process: a process that only
# prints "skipped" took about 28 s. The cmux-tui is looked up once here (as the broad pass does, note-402), not by
# each process's SameTreeDaemonBinary (pin-cmux-tui.sh path, 7-10 s).
#
# A list that fails, or that names no CloudBringBackTests test, fails the step: no test ran. So does a process
# that reports fewer tests than it was given (a filter that matched nothing makes `swift test` pass with 0 tests).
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

tree_path="${CMUX_NEXT_TUI_TREE_PATH:-}"
if [[ -z "$tree_path" ]]; then
  tree_path="$(../../../scripts/cmux-next/pin-cmux-tui.sh path 2>/dev/null)" || tree_path=""
fi
if [[ -n "$tree_path" && -x "$tree_path" ]]; then
  groups=("${cases[@]}")
  echo "CloudBringBack cases: ${#cases[@]} from swift test list, each in its own process (same-tree cmux-tui $tree_path)"
else
  # SameTreeDaemonBinary reads a path that is no binary as "looked, none here" and does not look again.
  tree_path=/dev/null/no-same-tree-here
  joined="$(printf '%s|' "${cases[@]}")"
  groups=("${joined%|}")
  echo "CloudBringBack cases: ${#cases[@]} from swift test list, in one process: no same-tree cmux-tui, so the suite skips them all"
fi
export CMUX_NEXT_TUI_TREE_PATH="$tree_path"

status=0
failed=()
for group in "${groups[@]}"; do
  # Each whole ID, and nothing after it but Swift Testing's source-location part: those tests, never another
  # whose name starts with one of theirs.
  filter="${group//./\\.}"
  filter="${filter//(/\\(}"
  filter="^(${filter//)/\\)})(\$|/)"
  IFS='|' read -ra members <<< "$group"
  if (( ${#members[@]} == 1 )); then
    echo "Running isolated CloudBringBack case: $group"
  else
    echo "Running ${#members[@]} CloudBringBack cases in one process: ${members[*]}"
  fi
  case_status=0
  ../../../scripts/cmux-next/swift-test-with-hang-sampler.sh --skip-build --no-parallel --filter "$filter" \
    | tee "$log" || case_status=$?
  # A test that ran or that its traits skipped is a result; a test the process never reported is not.
  if (( case_status == 0 )); then
    reported=0
    if python3 ../../../scripts/ci/require_swift_test_execution.py --log "$log" --skip-report "$log.skips" > /dev/null; then
      read -r ran skipped < "$log.skips"
      reported=$((ran + skipped))
    fi
    if (( reported < ${#members[@]} )); then
      case_status=1
      echo "::error title=CloudBringBack case ran no test::$group: the process reported $reported of ${#members[@]} tests (filter $filter)"
    fi
  fi
  if (( case_status != 0 )); then
    (( status == 0 )) && status=$case_status
    failed+=("${members[@]}")
    echo "Cloud bring-back case failed: $group (status $case_status)"
  fi
done
if (( ${#failed[@]} > 0 )); then
  echo "::error title=CloudBringBack cases red::${#failed[@]} of ${#cases[@]}: ${failed[*]}"
fi
exit "$status"
