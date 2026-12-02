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
# The suite needs this tree's cmux-tui (SameTreeDaemonBinary), and nothing else in the swift-test job fetches it: the
# broad pass only asks `pin-cmux-tui.sh path`, which names where a fetch would put it. On 2026-12-02 every tip run
# whose log shows it lacked it ("Broad pass same-tree cmux-tui: not here yet"), and every CloudBringBack case
# skipped. So the step fetches the published tree once, while the tests are listed: the tree of this commit's
# cmux-tui inputs (a content key, so the commit's own or that of the nearest ancestor with the same sources),
# looking once and never waiting (CMUX_TUI_TREE_WAIT_SECONDS=0, as the fleet suite lanes do). It never takes a tree
# built from other sources. The processes read CMUX_NEXT_TUI_TREE_PATH and never look again. A cmux-tui the step
# fetched is removed when it ends, so the job's later steps see what they saw before: the main-thread-heavy suites
# resolve the tree themselves, and in this job the live-daemon suites skip by design (the broad pass, #29490).
#
# With the cmux-tui, each test runs in its own `swift test` process: a round trip launches two daemons and can
# starve the next test's 60-second action deadline (docs/ci/cmux-next-workflow-notes.md#note-232). Without it, the
# suite's trait skips every test and no daemon starts, so they all run in one process (a process that only prints
# "skipped" took about 28 s). The step summary says how many tests skipped for the missing cmux-tui.
#
# A run in which no test ran (each one skipped) gives no verdict, never a pass: "required tests did not run", which
# test_reds.py and base_red_excuse.py read as a run that is not whole. The red goes to the job's next step,
# "CloudBringBack cases gave no verdict" (CLOUD_BRING_BACK_NO_VERDICT in GITHUB_ENV): no verdict step for main's
# tip_swift_suite_plan.js (VERDICT_STEP), so the tip plan retries the tip instead of recording a red on the code, and
# no check step for push attribution, so a real red elsewhere in the job is still traced
# (2026-12-02-cloud-bring-back-no-verdict.md). Run with no GITHUB_ENV, the red is here.
# A case starts only when its hang limit (CMUX_NEXT_TEST_HANG_SECONDS) fits before the job's deadline (JOB_END_EPOCH,
# scripts/ci/job_deadline.sh), as the main-thread-heavy suites do; the cases that do not fit did not run, which is no
# verdict too, never a pass.
#
# A list that fails, or that names no CloudBringBackTests test, fails the step: no test ran. So does a process
# that reports fewer tests than it was given (a filter that matched nothing makes `swift test` pass with 0 tests).
set -euo pipefail
list="$(mktemp -t cloud-bring-back-list.XXXXXX)" list_errors="$(mktemp -t cloud-bring-back-list-errors.XXXXXX)"
log="$(mktemp -t cloud-bring-back-case.XXXXXX)" tree_file="$(mktemp -t cloud-bring-back-tree.XXXXXX)"
tree_job="" fetched_tui=""
trap 'rm -f "$list" "$list_errors" "$log" "$log.skips" "$tree_file"; [[ -z "$tree_job" ]] || kill "$tree_job" 2>/dev/null || true
  [[ -z "$fetched_tui" ]] || rm -f "$fetched_tui"' EXIT
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"

tree_path="${CMUX_NEXT_TUI_TREE_PATH:-}"
if [[ -z "$tree_path" ]]; then
  (
    cd ../../.. || exit 0
    export CMUX_TUI_TREE_WAIT_SECONDS=0
    path_errors="$(mktemp -t cloud-bring-back-path.XXXXXX)"
    found="$(bash scripts/cmux-next/pin-cmux-tui.sh path 2>"$path_errors")" || {
      echo "CloudBringBack: pin-cmux-tui.sh path failed; the cases skip: $(tail -n 3 "$path_errors" | tr '\n' ' ')" >&2
      rm -f "$path_errors"
      exit 0
    }
    rm -f "$path_errors"
    fetched=""
    if [[ -n "$found" && ! -x "$found" ]]; then
      fetch_status=0
      bash scripts/cmux-next/pin-cmux-tui.sh fetch >&2 || fetch_status=$?
      # fetch puts the binary in place before its companion binaries, so a fetch that fails late can leave it
      # without them. Whatever fetch exits with, a binary that was not here before is this step's to remove; it is
      # used only when the fetch succeeded.
      if [[ -x "$found" ]]; then
        fetched=fetched
        if (( fetch_status == 0 )); then
          echo "CloudBringBack: fetched the same-tree cmux-tui $found" >&2
        else
          echo "CloudBringBack: fetch exited $fetch_status after placing $found; not used (the cases skip), removed at the end" >&2
          fetched=partial
        fi
      else
        echo "CloudBringBack: this tree's cmux-tui is not published (fetch exit $fetch_status); the cases skip" >&2
      fi
    fi
    printf '%s\n%s\n' "$found" "$fetched" > "$tree_file"
  ) &
  tree_job=$!
fi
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

if [[ -n "$tree_job" ]]; then
  wait "$tree_job" || true
  tree_job=""
  fetched=""
  { IFS= read -r tree_path || true; IFS= read -r fetched || true; } < "$tree_file"
  [[ -z "$fetched" ]] || fetched_tui="$tree_path"
  # A binary whose fetch failed after placing it lacks its companions: the cases skip as with none.
  [[ "$fetched" != partial ]] || tree_path=/dev/null/no-same-tree-here
fi
if [[ -n "$tree_path" && -x "$tree_path" ]]; then
  groups=("${cases[@]}")
  echo "CloudBringBack cases: ${#cases[@]} from swift test list, each in its own process (same-tree cmux-tui $tree_path)"
else
  # SameTreeDaemonBinary reads a path that is no binary as "looked, none here" and does not look again.
  tree_path="${tree_path:-/dev/null/no-same-tree-here}"
  joined="$(printf '%s|' "${cases[@]}")"
  groups=("${joined%|}")
  echo "CloudBringBack cases: ${#cases[@]} from swift test list, in one process: no same-tree cmux-tui, so the suite skips them all"
fi
export CMUX_NEXT_TUI_TREE_PATH="$tree_path"

# shellcheck source=../job_deadline.sh
source ../../../scripts/ci/job_deadline.sh
status=0
failed=() not_run=()
ran_total=0 skipped_total=0 tree_skipped=0
for group in "${groups[@]}"; do
  IFS='|' read -ra members <<< "$group"
  end="$(job_deadline_epoch)"
  if [[ -n "$end" ]] && (( $(date +%s) + ${CMUX_NEXT_TEST_HANG_SECONDS:-900} + ${JOB_DEADLINE_LEAVE_SECONDS:-90} > end )); then
    not_run+=("${members[@]}")
    continue
  fi
  # Each whole ID, and nothing after it but Swift Testing's source-location part: those tests, never another
  # whose name starts with one of theirs.
  filter="${group//./\\.}"
  filter="${filter//(/\\(}"
  filter="^(${filter//)/\\)})(\$|/)"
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
      ran_total=$((ran_total + ran)) skipped_total=$((skipped_total + skipped))
      missing=$(grep -cE 'Test .+ skipped: "needs the same-tree cmux-tui' "$log" || true)
      tree_skipped=$((tree_skipped + missing))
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
total=${#cases[@]}
no_verdict=""
if (( ${#failed[@]} == 0 && ${#not_run[@]} > 0 )); then
  no_verdict="required tests did not run: ${#not_run[@]} of $total did not fit before the job's deadline at $(job_deadline_hhmm "$end") (JOB_END_EPOCH): ${not_run[*]}; no verdict, never a pass"
elif (( ${#failed[@]} == 0 && ran_total == 0 )); then
  if (( tree_skipped > 0 )); then
    no_verdict="required tests did not run: $tree_skipped of $total skipped: no same-tree cmux-tui (CMUX_NEXT_TUI_TREE_PATH=$tree_path); no verdict, never a pass"
  else
    no_verdict="required tests did not run: $skipped_total of $total skipped and none ran; no verdict, never a pass"
  fi
fi
{
  echo "### CloudBringBack cases"
  echo
  echo "$total from swift test list: $ran_total ran, $skipped_total skipped, ${#failed[@]} red."
  (( ${#not_run[@]} == 0 )) || echo "${#not_run[@]} of $total did not run: past the job's deadline."
  (( tree_skipped == 0 )) || echo "$tree_skipped of $total skipped: no same-tree cmux-tui (CMUX_NEXT_TUI_TREE_PATH=$tree_path)."
  [[ -z "$no_verdict" ]] || echo "No verdict: no case ran."
} >> "$summary"
if (( ${#failed[@]} > 0 )); then
  echo "::error title=CloudBringBack cases red::${#failed[@]} of $total: ${failed[*]}"
  # A red beside cases that never started: the red is the verdict, and the rest are named.
  (( ${#not_run[@]} == 0 )) || echo "::error title=CloudBringBack cases not run::${#not_run[@]} of $total did not fit before the job's deadline: ${not_run[*]}"
fi
if [[ -n "$no_verdict" ]]; then
  if [[ -n "${GITHUB_ENV:-}" ]]; then
    echo "CLOUD_BRING_BACK_NO_VERDICT=$no_verdict" >> "$GITHUB_ENV"
    echo "CloudBringBack: no verdict, which the next step reports: $no_verdict"
  else
    echo "::error title=CloudBringBack no verdict::$no_verdict"
    status=1
  fi
elif (( tree_skipped > 0 )); then
  echo "::warning title=CloudBringBack cases skipped::$tree_skipped of $total skipped: no same-tree cmux-tui"
fi
exit "$status"
