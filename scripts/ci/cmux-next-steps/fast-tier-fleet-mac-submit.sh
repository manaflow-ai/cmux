#!/usr/bin/env bash
# cmux-next.yml fast-tier-fleet-mac: "Run the fast tier's Swift suites on the build fleet".
# Runs on a Linux waiter with the fleet-client action's CMUX_CI_CLIENT (CI_FAST_TIER_FLEET_MAC_ON_LINUX=0: the gateway Mac).
# Leo, 2026-11-29 (paraphrased): single-label runners must stop taking over entire Macs; follow CI v2 / RFD 0030.
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -uo pipefail
echo "::warning title=mac fallback::the build fleet's results service gave no fast tier verdict for $REF; this waiter submits and judges the steps"
verdict=pass
reasons=()
# Why: note-538
finish() {
  echo "verdict=$1" >> "$GITHUB_OUTPUT"
  {
    echo "### cmux-next fast tier on the build fleet: $1"
    echo
    printf -- '- %s\n' ${reasons[@]+"${reasons[@]}"}
  } >> "$GITHUB_STEP_SUMMARY"
  case "$1" in
    pass) exit 0 ;;
    queued) echo "::warning title=Fast tier on the build fleet: still queued::no verdict yet for $REF, so cmux-next fast tier runs the Swift suites itself: ${reasons[*]}"; exit 0 ;;
    fail) echo "::error title=Fast tier on the build fleet::a suite failed at $REF: ${reasons[*]}"; exit 1 ;;
    *) echo "::error title=Fast tier on the build fleet: no verdict::no verdict for $REF, which is never a pass: ${reasons[*]}"; exit 1 ;;
  esac
}
if ! [[ "$REF" =~ ^[0-9a-f]{40}$ ]]; then
  reasons+=("the commit to test is not a full sha ('$REF')")
  finish unavailable
fi
client="${CMUX_CI_CLIENT:-$HOME/.local/bin/cmux-ci}"
if ! [[ -x "$client" ]]; then
  reasons+=("$client is not installed on runner ${RUNNER_NAME:-?}")
  finish unavailable
  # Why: 2026-11-24-fast-tier-fleet-mac-1.md
  # shellcheck disable=SC2317
  exit 1
fi
# Why: note-400
submit() {
  local status=0
  "$client" run --class light --script scripts/ci/package-test-lane.sh --ref "$REF" \
    --arg=suite --arg="$2" --arg="$3" --no-supersede \
    --env=CMUX_SWIFT_PACKAGE_TEST_TIMEOUT_SECONDS=60 \
    --timeout 1500 --queue-timeout "${QUEUE_WAIT:-1200}" > "$RUNNER_TEMP/fast-tier-fleet-$1.log" 2>&1 || status=$?
  echo "$status" > "$RUNNER_TEMP/fast-tier-fleet-$1.exit"
}
if [[ "$FFI_REPIN" == true ]]; then
  submit 2 Packages/macOS/CmuxNext HandlerCoverageTests
else
  submit 1 Packages/Shared/CmuxHomeRender "$HOME_RENDER_SUITES" &
  first=$!
  submit 2 Packages/macOS/CmuxNext "$CMUX_NEXT_SUITES" &
  second=$!
  wait "$first"
  wait "$second"
fi
# Why: note-479
ref_re='"ref": *"([^"]*)"(.*)'
digest_re='"source_digest": *"([^"]*)"'
state_re='"state": *"([a-z_]*)"'
code_re='"exit_code": *(-?[0-9]+)'
# Why: 2026-11-24-fast-tier-fleet-mac-2.md
step_re='^cmux-ci: step ([0-9a-f]{6,64}) '
judge() {
  local line id="" status="" json="" rest refs=0 state="" code="" step=unavailable why=""
  echo "::group::$2 on the build fleet"
  while IFS= read -r line || [[ -n "$line" ]]; do
    printf '%s\n' "$line"
    # Why: 2026-11-24-fast-tier-fleet-mac-3.md
    if [[ -z "$id" && "$line" =~ $step_re ]]; then id="${BASH_REMATCH[1]}"; fi
  done < "$RUNNER_TEMP/fast-tier-fleet-$1.log"
  echo "::endgroup::"
  read -r status < "$RUNNER_TEMP/fast-tier-fleet-$1.exit" || status=""
  if [[ -z "$id" ]]; then
    why="the client submitted no step (exit ${status:-unknown})"
  elif ! json="$("$client" status "$id" 2>&1)"; then
    why="the controller's record of step $id could not be read"
  else
    rest="$json"
    while [[ "$rest" =~ $ref_re ]]; do
      refs=$((refs + 1))
      if [[ "${BASH_REMATCH[1]}" != "$REF" ]]; then why="step $id tested ${BASH_REMATCH[1]:-no commit}, not $REF"; break; fi
      rest="${BASH_REMATCH[2]}"
    done
    if [[ -z "$why" && "$refs" -eq 0 ]]; then why="step $id's record names no tested commit"; fi
    if [[ -z "$why" && "$json" =~ $digest_re && -n "${BASH_REMATCH[1]}" && "${BASH_REMATCH[1]}" != "$REF" ]]; then
      why="step $id checked out ${BASH_REMATCH[1]}, not $REF"
    fi
    if [[ "$json" =~ $state_re ]]; then state="${BASH_REMATCH[1]}"; fi
    if [[ "$json" =~ $code_re ]]; then code="${BASH_REMATCH[1]}"; fi
  fi
  if [[ -z "$why" ]]; then
    # Why: note-453
    if [[ "$status" == 0 && "$state" == "done" && "$code" == 0 ]]; then
      step=pass; why="$2: every suite passed at $REF (step $id)"
    elif [[ ( "$state" == "failed" || "$state" == "done" ) && "$code" =~ ^-?[0-9]+$ && "$code" -ne 0 ]]; then
      step=fail; why="$2: a suite failed or did not build at $REF (step $id, exit $code); the errors are in its log above"
    elif [[ "$status" == 75 ]]; then
      # Why: note-539
      step=queued; why="$2: step $id still queued after the client's queue wait (client exit 75, step ${state:-unknown})"
    else
      why="$2: no verdict from step $id (client exit ${status:-unknown}, step ${state:-unknown})"
    fi
  fi
  reasons+=("$why")
  echo "$why"
  case "$step" in
    fail) verdict=fail ;;
    unavailable) [[ "$verdict" == fail ]] || verdict=unavailable ;;
    queued) [[ "$verdict" != pass ]] || verdict=queued ;;
  esac
}
if [[ "$FFI_REPIN" != true ]]; then judge 1 Packages/Shared/CmuxHomeRender; fi
judge 2 Packages/macOS/CmuxNext
finish "$verdict"
