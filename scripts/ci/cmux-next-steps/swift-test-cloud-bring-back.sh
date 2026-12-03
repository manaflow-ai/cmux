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
# built from other sources. The processes read CMUX_NEXT_TUI_TREE_PATH and never look again. The fetch is bounded
# (CLOUD_BRING_BACK_FETCH_SECONDS, 300 s; a fetch cut short is no cmux-tui). A cmux-tui the step's fetch placed is
# removed when the step ends, however it ends (the EXIT trap waits for a fetch still running first), so the job's
# later steps see what they saw before: the main-thread-heavy suites resolve the tree themselves, and in this job the
# live-daemon suites skip by design (the broad pass, #29490).
#
# With the cmux-tui, each test runs in its own `swift test` process: a round trip launches two daemons and can
# starve the next test's 60-second action deadline (docs/ci/cmux-next-workflow-notes.md#note-232). Without it, the
# suite's trait skips every test and no daemon starts, so they all run in one process (a process that only prints
# "skipped" took about 28 s). The step summary says how many tests skipped for the missing cmux-tui.
#
# A run in which no test ran (each one skipped) gives no verdict, never a pass: "required tests did not run", which
# test_reds.py's NO_RESULT (and base_red_excuse.py through it) reads as a run that is not whole. The red goes to the job's next step,
# "CloudBringBack cases gave no verdict" (CLOUD_BRING_BACK_NO_VERDICT in GITHUB_ENV): no verdict step for main's
# tip_swift_suite_plan.js (VERDICT_STEP), so the tip plan retries the tip instead of recording a red on the code, and
# no check step for push attribution, so a real red elsewhere in the job is still traced
# (2026-12-02-cloud-bring-back-no-verdict.md). Run with no GITHUB_ENV, the red is here.
# A case starts only when its hang limit (CMUX_NEXT_TEST_HANG_SECONDS) fits before the earlier of the job's deadline
# (JOB_END_EPOCH, scripts/ci/job_deadline.sh), as the main-thread-heavy suites do, and the step's own timeout
# (CLOUD_BRING_BACK_STEP_SECONDS: timeout-minutes 40 in cmux-next.yml and swift-test-fleet-step.sh), which would
# otherwise kill a case mid-run with no summary. The cases that do not fit did not run: no verdict too, never a pass.
# The hang limit is 300 s on both routes: one case per process, and the suite's own limit is 3 minutes a test
# (.timeLimit), so 900 s only kept the step from starting cases it had room for. Two kinds of case need more:
#   - A test that takes arguments (an ID with a label, name(_:)) runs every argument case in its one process, each
#     with the 3-minute limit, so it keeps 900 s (CLOUD_BRING_BACK_ARGUMENTS_HANG_SECONDS);
#     aCLIBringBackKeepsTheChatOnScreenOnlyWhereItWasDrawn(_:) has four.
#   - swift-test-with-hang-sampler.sh runs a startup hang once more with at least 300 s, after sampling the first
#     run (about 5 s for each test helper and daemon: 30 s), so a case can take its limit plus 330 s. A case starts
#     with that retry only when both fit; when only its limit fits, it starts with the retry off
#     (CMUX_NEXT_TEST_STARTUP_RETRY=0), so the step's timeout never cuts it short. A startup hang it then has is no
#     verdict for that case, as the retry would have been, never a red on the code.
#   - Cases that take arguments run first, while the step has the most room.
#
# `swift test list` that fails on SwiftPM's package state (the signature swift-test-with-hang-sampler.sh retries) is
# tried twice more, 5 and 20 s later; still failing, it is no verdict, not a red on the code. Any other failed list,
# or one that names no CloudBringBackTests test, fails the step: no test ran. So does a process that reports fewer
# tests than it was given (a filter that matched nothing makes `swift test` pass with 0 tests).
set -euo pipefail
step_end=$(( $(date +%s) + ${CLOUD_BRING_BACK_STEP_SECONDS:-2400} ))
list="$(mktemp -t cloud-bring-back-list.XXXXXX)" list_errors="$(mktemp -t cloud-bring-back-list-errors.XXXXXX)"
log="$(mktemp -t cloud-bring-back-case.XXXXXX)" tree_file="$(mktemp -t cloud-bring-back-tree.XXXXXX)"
# The cmux-tui path the step's fetch may place, written before the fetch starts: whatever ends the step, a binary
# there is removed (it was not there before the fetch).
placing="$(mktemp -t cloud-bring-back-placing.XXXXXX)"
tree_job=""
clean_up() {
  # A fetch still running is waited for (it is bounded), so it places nothing after the step has ended.
  [[ -z "$tree_job" ]] || wait "$tree_job" 2>/dev/null || true
  local placed=""
  [[ ! -s "$placing" ]] || IFS= read -r placed < "$placing" || true
  [[ -z "$placed" ]] || rm -f "$placed"
  rm -f "$list" "$list_errors" "$log" "$log.skips" "$tree_file" "$placing"
}
trap clean_up EXIT
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"

# No verdict: the job's next step ("CloudBringBack cases gave no verdict") reports it; run by hand, the red is here.
# A GITHUB_ENV it cannot write is no hand-off: the red is here then too (callers run it with set -e off).
hand_on_no_verdict() {
  if [[ -n "${GITHUB_ENV:-}" ]] && echo "CLOUD_BRING_BACK_NO_VERDICT=$1" >> "$GITHUB_ENV"; then
    echo "CloudBringBack: no verdict, which the next step reports: $1"
    return 0
  fi
  echo "::error title=CloudBringBack no verdict::$1"
  return 1
}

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
      printf '%s\n' "$found" > "$placing"
      fetch_seconds="${CLOUD_BRING_BACK_FETCH_SECONDS:-300}" fetch_status=0
      python3 scripts/ci/run_with_timeout.py --timeout-seconds "$fetch_seconds" -- \
        bash scripts/cmux-next/pin-cmux-tui.sh fetch >&2 || fetch_status=$?
      # fetch puts the binary in place before its companion binaries, so a fetch that fails late (or is cut short)
      # can leave it without them. It is used only when the fetch succeeded, and removed at the end either way.
      if [[ -x "$found" ]]; then
        fetched=fetched
        if (( fetch_status == 0 )); then
          echo "CloudBringBack: fetched the same-tree cmux-tui $found" >&2
        else
          echo "CloudBringBack: fetch exited $fetch_status after placing $found; not used (the cases skip), removed at the end" >&2
          fetched=partial
        fi
      elif (( fetch_status == 124 )); then
        echo "CloudBringBack: the fetch of this tree's cmux-tui took over ${fetch_seconds}s and was stopped; the cases skip" >&2
      else
        echo "CloudBringBack: this tree's cmux-tui is not published (fetch exit $fetch_status); the cases skip" >&2
      fi
    fi
    printf '%s\n%s\n' "$found" "$fetched" > "$tree_file"
  ) &
  tree_job=$!
fi
# SwiftPM's package state, not a test result (swift-test-with-hang-sampler.sh retries the same signature).
swiftpm_state='couldn.*be saved in the folder|binary target .* could not be mapped to an artifact with expected name|unable to attach DB: database is locked'
list_tries=0
# shellcheck disable=SC2086 # the delays are a word list
for delay in 0 ${CLOUD_BRING_BACK_LIST_RETRY_DELAYS:-5 20}; do
  if (( list_tries > 0 )); then
    echo "::warning title=CloudBringBack cases::swift test list hit SwiftPM's package state; trying again in ${delay}s"
    sleep "$delay"
  fi
  list_tries=$((list_tries + 1)) list_status=0
  SWIFT_BACKTRACE=enable=no python3 ../../../scripts/ci/run_with_timeout.py \
    --timeout-seconds "${CMUX_SWIFT_TEST_SUITE_TIMEOUT_SECONDS:-300}" \
    -- swift test list --skip-build < /dev/null > "$list" 2> "$list_errors" || list_status=$?
  (( list_status != 0 )) && grep -qE "$swiftpm_state" "$list_errors" "$list" || break
done
if [[ "$list_status" -ne 0 ]]; then
  cat "$list_errors" >&2
  if grep -qE "$swiftpm_state" "$list_errors" "$list"; then
    echo "### CloudBringBack cases" >> "$summary"
    echo "No verdict: swift test list failed on SwiftPM's package state $list_tries times." >> "$summary"
    hand_on_no_verdict "required tests did not run: swift test list --skip-build failed on SwiftPM's package state $list_tries times (exit $list_status); no CloudBringBack case ran; no verdict, never a pass" && exit 0
    exit 1
  fi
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
  # A binary whose fetch failed after placing it lacks its companions: the cases skip as with none.
  [[ "$fetched" != partial ]] || tree_path=/dev/null/no-same-tree-here
fi
if [[ -n "$tree_path" && -x "$tree_path" ]]; then
  # The longest cases (those that take arguments) first, while the step has the most room.
  groups=()
  for id in "${cases[@]}"; do [[ "$id" != *:\) ]] || groups+=("$id"); done
  for id in "${cases[@]}"; do [[ "$id" == *:\) ]] || groups+=("$id"); done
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
failed=() not_run=() hung=()
ran_total=0 skipped_total=0 tree_skipped=0 stop_at="" stop_why=""
for group in "${groups[@]}"; do
  IFS='|' read -ra members <<< "$group"
  end="$(job_deadline_epoch)" why="the job's deadline"
  if [[ -z "$end" ]] || (( step_end < end )); then
    end=$step_end why="the step's timeout"
  fi
  hang=${CMUX_NEXT_TEST_HANG_SECONDS:-900}
  if (( ${#members[@]} == 1 )) && [[ "$group" == *:\) ]]; then
    (( hang >= ${CLOUD_BRING_BACK_ARGUMENTS_HANG_SECONDS:-900} )) || hang=${CLOUD_BRING_BACK_ARGUMENTS_HANG_SECONDS:-900}
  fi
  now=$(date +%s) leave=${JOB_DEADLINE_LEAVE_SECONDS:-90} retry=""
  if (( now + hang + leave > end )); then
    [[ -n "$stop_why" ]] || stop_at=$end stop_why=$why
    not_run+=("${members[@]}")
    continue
  fi
  # The sampler's startup-hang retry: at least 300 s more, after about 30 s of sampling the first run.
  (( now + hang + 330 + leave <= end )) || retry=0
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
  [[ -z "$retry" ]] || echo "CloudBringBack: no startup-hang retry for this case: it and a retry do not both fit before $why"
  case_status=0
  CMUX_NEXT_TEST_HANG_SECONDS=$hang CMUX_NEXT_TEST_STARTUP_RETRY="${retry:-${CMUX_NEXT_TEST_STARTUP_RETRY:-1}}" \
    ../../../scripts/cmux-next/swift-test-with-hang-sampler.sh --skip-build --no-parallel --filter "$filter" \
    | tee "$log" || case_status=$?
  # With the retry off, a startup hang (no test ran) had no second run: no verdict for it, as the retry would have
  # been, never a red on the code.
  if [[ "$retry" == 0 ]] && grep -q 'title=cmux-next swift test startup hang::' "$log"; then
    hung+=("${members[@]}")
    echo "CloudBringBack: $group hung at startup with no room for the sampler's retry; no verdict for it"
    continue
  fi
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
no_verdict="" not_whole=""
(( ${#not_run[@]} == 0 )) \
  || not_whole="${#not_run[@]} of $total did not fit before $stop_why at $(job_deadline_hhmm "$stop_at"): ${not_run[*]}"
(( ${#hung[@]} == 0 )) \
  || not_whole="${not_whole:+$not_whole; }${#hung[@]} of $total hung at startup with no room for the sampler's retry: ${hung[*]}"
if (( ${#failed[@]} == 0 )) && [[ -n "$not_whole" ]]; then
  no_verdict="required tests did not run: $not_whole; no verdict, never a pass"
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
  (( ${#not_run[@]} == 0 )) || echo "${#not_run[@]} of $total did not run: past $stop_why."
  (( ${#hung[@]} == 0 )) || echo "${#hung[@]} of $total hung at startup with no room for the sampler's retry."
  (( tree_skipped == 0 )) || echo "$tree_skipped of $total skipped: no same-tree cmux-tui (CMUX_NEXT_TUI_TREE_PATH=$tree_path)."
  if [[ -n "$no_verdict" ]]; then
    if [[ -n "$not_whole" ]]; then echo "No verdict: not every case ran."; else echo "No verdict: no case ran."; fi
  fi
} >> "$summary"
if (( ${#failed[@]} > 0 )); then
  echo "::error title=CloudBringBack cases red::${#failed[@]} of $total: ${failed[*]}"
  # A red beside cases that never started: the red is the verdict, and the rest are named.
  [[ -z "$not_whole" ]] || echo "::error title=CloudBringBack cases not run::$not_whole"
fi
if [[ -n "$no_verdict" ]]; then
  hand_on_no_verdict "$no_verdict" || status=1
elif (( tree_skipped > 0 )); then
  echo "::warning title=CloudBringBack cases skipped::$tree_skipped of $total skipped: no same-tree cmux-tui"
fi
exit "$status"
