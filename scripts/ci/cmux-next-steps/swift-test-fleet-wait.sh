#!/usr/bin/env bash
# cmux-next.yml swift-test-fleet: send the swift test job to a fleet Mac (scripts/ci/cmux-next-steps/
# swift-test-fleet-step.sh, `--class isolated`, admitted by the controller's capacity ledger) and wait on Linux.
# verdict=pass|fail when the step ran; anything else (no client, no route, queue timeout, an admission refusal)
# is verdict=unavailable and exits 0, so "cmux-next swift test" runs on its Mac runner as before.
set -uo pipefail
out="${GITHUB_OUTPUT:-/dev/null}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
unavailable() {
  echo "verdict=unavailable" >>"$out"
  if [[ "${SWIFT_SUITES_ONLY:-}" == 1 ]]; then
    echo "::warning title=cmux-next swift test (build fleet)::$1; no Swift suite ran for this pull request (the Mac job skips a feat-cmux-next base); they run in the tip suite after the merge"
    echo "### cmux-next swift test on the build fleet: unavailable ($1); no Swift suite ran" >>"$summary"
    exit 0
  fi
  echo "::warning title=cmux-next swift test (build fleet)::$1; cmux-next swift test runs on its Mac runner"
  echo "### cmux-next swift test on the build fleet: unavailable ($1)" >>"$summary"
  exit 0
}
client="${CMUX_CI_CLIENT:-}"
[[ -n "$client" && -x "$client" ]] || unavailable "no fleet client on runner ${RUNNER_NAME:-?}"
[[ "${REF:-}" =~ ^[0-9a-f]{40}$ ]] || unavailable "REF is not a commit"
log="${RUNNER_TEMP:-/tmp}/swift-test-fleet.log"
# The Mac job's CMUX_CI_REQUIRED_MACOS_SDK_MAJOR: 27 for an Xcode 27 app, else 26.
sdk=26
[[ "${XCODE_APP:-}" == *Xcode_27* ]] && sdk=27
# A pull request's changed suites: the fleet takes an env value of at most 1024 bytes (cmux-ci ciStepMaxEnvValue),
# so a longer filter keeps the suites that fit, as the tip suite's does (classify-pull-request-paths.sh), and names the
# rest; they run in the tip suite after the merge.
if [[ "${SWIFT_SUITES_ONLY:-}" == 1 && ${#SWIFT_PRIORITY_FILTER} -gt 1014 && "$SWIFT_PRIORITY_FILTER" =~ ^\.\*\((.*)\)\\\.$ ]]; then
  listed="${BASH_REMATCH[1]}"
  IFS='|' read -r -a suites < <(printf '%s\n' "$listed")
  kept="" cut=()
  for suite in "${suites[@]}"; do
    candidate="${kept:+$kept|}$suite"
    if (( ${#candidate} + 6 > 1014 )); then cut+=("$suite"); else kept="$candidate"; fi
  done
  SWIFT_PRIORITY_FILTER=".*($kept)\\."
  echo "::warning title=cmux-next swift test (build fleet)::${#cut[@]} changed suite(s) left out to keep the filter within 1024 bytes: ${cut[*]}"
fi
status=0
"$client" run --class isolated --script scripts/ci/cmux-next-steps/swift-test-fleet-step.sh --ref "$REF" \
  --timeout 8100 --queue-timeout 1800 \
  --env "SWIFT_TARGETS=${SWIFT_TARGETS:-}" --env "SWIFT_FILTER=${SWIFT_FILTER:-}" \
  --env "SWIFT_PRIORITY_FILTER=${SWIFT_PRIORITY_FILTER:-}" --env "SWIFT_SUITES_ONLY=${SWIFT_SUITES_ONLY:-}" \
  --env "CMUX_CI_XCODE_APP=${XCODE_APP:-}" \
  --env "CMUX_CI_REQUIRED_MACOS_SDK_MAJOR=$sdk" --env LAYOUT_REDUCER=1 \
  2>&1 | tee "$log" || status=${PIPESTATUS[0]}
# The step script prints this line last; without it the step never finished, so there is no verdict.
grep -q '^cmux-next swift test (fleet step):' "$log" || unavailable "the fleet step did not finish (client exit $status)"
{
  echo "### cmux-next swift test on the build fleet at ${REF:0:12}"
  echo
  sed -n '/^cmux-next swift test (fleet step):/,$p' "$log" | grep '^- ' || true
} >>"$summary"
if [[ "$status" -eq 0 ]]; then
  echo "verdict=pass" >>"$out"
  exit 0
fi
echo "verdict=fail" >>"$out"
echo "::error title=cmux-next swift test (build fleet)::a step failed at ${REF:0:12}; the step lines above name it"
exit 1
