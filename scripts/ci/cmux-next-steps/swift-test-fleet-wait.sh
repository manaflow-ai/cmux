#!/usr/bin/env bash
# cmux-next.yml swift-test-fleet: send the swift test job to a fleet Mac (scripts/ci/cmux-next-steps/
# swift-test-fleet-step.sh, `--class isolated`, admitted by the controller's capacity ledger) and wait on Linux.
# verdict=pass|fail when the step ran; anything else (no client, no route, queue timeout, an admission refusal)
# is verdict=unavailable and exits 0, so "cmux-next swift test" runs on its Mac runner as before.
# A pull request's own suites (SWIFT_SUITES_ONLY=1) go to the suite lane instead (package-test-lane.sh suite): it starts
# from a warm build (median 24 min with its tests; the fleet step's cold build alone took 58), builds this tree's
# cmux-tui, and runs each suite in its own process. No Mac job backs that check up, so only a step no Mac took is unavailable:
# a refused one or one that ended with no suite result is red (2026-12-25: the controller refused every one, and the
# check stayed green).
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
# Swift Testing uses Target.Suite/test identifiers, while XCTest may use dots.
# Normalize old router filters and the tip suite's boundary form before dispatch.
# Suite names are identifiers; the fleet's 1024-byte limit includes both boundaries.
if [[ "${SWIFT_SUITES_ONLY:-}" == 1 ]]; then
  SWIFT_PRIORITY_FILTER=${SWIFT_PRIORITY_FILTER:-}
  legacy='^\.\*\(([A-Za-z_][A-Za-z_0-9]*(\|[A-Za-z_][A-Za-z_0-9]*)*)\)\\\.$'
  boundary='^\[\./\]\(([A-Za-z_][A-Za-z_0-9]*(\|[A-Za-z_][A-Za-z_0-9]*)*)\)\[\./\]$'
  if ! [[ "$SWIFT_PRIORITY_FILTER" =~ $legacy || "$SWIFT_PRIORITY_FILTER" =~ $boundary ]]; then
    echo "verdict=fail" >>"$out"
    echo "::error title=cmux-next swift test (build fleet)::invalid or empty changed-suite filter"
    exit 1
  fi
  listed="${BASH_REMATCH[1]}"
  IFS='|' read -r -a suites < <(printf '%s\n' "$listed")
  kept="" cut=()
  for suite in "${suites[@]}"; do
    candidate="${kept:+$kept|}$suite"
    if (( ${#candidate} + 10 > 1024 )); then cut+=("$suite"); else kept="$candidate"; fi
  done
  if [[ -z "$kept" ]]; then
    echo "verdict=fail" >>"$out"
    echo "::error title=cmux-next swift test (build fleet)::no selected suite fits the fleet env limit"
    exit 1
  fi
  echo "### Requested Swift suites: ${kept//|/, }" >>"$summary"
  if (( ${#cut[@]} )); then
    echo "::warning title=cmux-next swift test (build fleet)::${#cut[@]} changed suite(s) left out to keep the filter within 1024 bytes: ${cut[*]}"
    echo "- Deferred to tip suite: ${cut[*]}" >>"$summary"
  fi
  xcode=()
  [[ -z "${XCODE_APP:-}" ]] || xcode=(--env "CMUX_CI_XCODE_APP=$XCODE_APP")
  # The head's test bundles, packed on the Linux pool after its one compile. Wait for them here, not on a Mac, and only
  # while they are expected sooner than a Mac builds. The Mac is asked in any case; when it starts it takes bundles that
  # are ready by then, without waiting, and else builds, as before. "unproven": this Xcode cannot take them.
  products=()
  if [[ "${CMUX_SWIFT_TEST_PRODUCTS:-}" == fleet && "${PR_NUMBER:-}" =~ ^[0-9]+$ ]]; then
    state="$(python3 scripts/ci/fleet-test-products.py --await CmuxNext --sha "$REF" --pr "$PR_NUMBER" \
      --xcode "$(basename "${XCODE_APP:-}" .app)" --wait "${CMUX_TEST_PRODUCTS_WAIT_SECONDS:-720}" 2>>"$log.products")" || state=""
    echo "- Test bundles of this head: ${state:-no answer}" >>"$summary"
    case "$state" in
      pass|queued|running) products=(--env CMUX_SWIFT_TEST_PRODUCTS=fleet --env "CMUX_PR_NUMBER=$PR_NUMBER" --env CMUX_TEST_PRODUCTS_WAIT_SECONDS=0) ;;
    esac
  fi
  status=0
  "$client" run --class light --script scripts/ci/package-test-lane.sh --ref "$REF" --timeout 8100 --queue-timeout 1800 \
    --arg=suite --arg=Packages/macOS/CmuxNext "--arg=${kept//|/,}" --env SWIFT_SUITES_ONLY=1 ${xcode[@]+"${xcode[@]}"} ${products[@]+"${products[@]}"} \
    2>&1 | tee "$log" || status=${PIPESTATUS[0]}
  # The lane's closing table: a line per suite, `NAME  RESULT  Ns`.
  table="$(awk '/^Swift suite results \(/ { text = ""; on = 1 } on { text = text $0 "\n" } END { printf "%s", text }' "$log")"
  if [[ -z "$table" ]]; then
    refusal="$(grep -oE 'controller HTTP 4[0-9][0-9]: .*' "$log" | grep -vE '^controller HTTP 4(08|09|25|29):' | tail -n 1 || true)"
    if [[ -z "$refusal" ]]; then
      case "$status" in
        69|75|76) unavailable "no fleet Mac took the suites (client exit $status)" ;;
      esac
      if grep -qE '\[cmux-ci machine: |controller HTTP (4(08|09|25|29)|5[0-9][0-9])' "$log"; then
        unavailable "the fleet could not run the suites (client exit $status)"
      fi
    fi
    why="${refusal:-the step ended with exit $status before any suite had a result; its lines are above}"
    echo "verdict=fail" >>"$out"
    echo "### cmux-next swift test on the build fleet at ${REF:0:12}: no suite ran ($why)" >>"$summary"
    echo "::error title=cmux-next swift test (build fleet)::no Swift suite ran: $why"
    exit 1
  fi
  # Two kinds of suite do not run here and are no red, because the change picked them and not a person: one that needs a
  # display, which a pull request cannot give its step, and one only the base has (the route reads the pull request
  # merged with its base, the step runs its own commit). They are no pass either, so the title and the summary say "not
  # run". The lane itself ends with 77 when no suite ran. Any other reason to run nothing is red.
  not_run=""
  while IFS='|' read -r kind one many why; do
    names="$(sed -nE "s/^([^ ]+) +skipped \\($kind\\) +[0-9]+s\$/\\1/p" < <(printf '%s\n' "$table"))"
    [[ -n "$names" ]] || continue
    count="$(wc -l < <(printf '%s\n' "$names") | tr -d ' ')"
    line="not run: $count $many"
    [[ "$count" -ne 1 ]] || line="not run: 1 $one"
    not_run+="${not_run:+, }$line"
    echo "::warning title=$line::cmux-next swift test (build fleet): nothing here says these pass: $(paste -sd, - < <(printf '%s\n' "$names") | sed 's/,/, /g'); $why"
  done <<'KINDS'
needs a display|display suite|display suites|each needs a display, which the full suite has
not in this commit|suite not in this commit|suites not in this commit|the base has it, and the tip suite runs it after the merge
KINDS
  printf '### cmux-next swift test on the build fleet at %s\n\n```\n%s\n```\n' "${REF:0:12}${not_run:+; $not_run}" "$table" >>"$summary"
  if [[ "$status" -eq 0 || "$status" -eq 77 ]] && ! grep -qE '^[^ ]+ +passed.* +[0-9]+s$' < <(printf '%s\n' "$table"); then
    if [[ -n "$not_run" ]] && ! grep -E ' +[0-9]+s$' < <(printf '%s\n' "$table") | grep -qvE '^[^ ]+ +skipped \((needs a display|not in this commit)\) '; then
      echo "verdict=unavailable" >>"$out"
      exit 0
    fi
    echo "verdict=fail" >>"$out"
    echo "::error title=cmux-next swift test (build fleet)::no Swift suite ran at ${REF:0:12} (required tests did not run); the table above says why"
    exit 1
  fi
  if [[ "$status" -eq 0 ]]; then
    echo "verdict=pass" >>"$out"
    exit 0
  fi
  # The fleet step's closing lines, which base_red_excuse.py reads: exit 1 only when every red suite is one of failed tests.
  # A suite that stalled, crashed or ran nothing has no result, which is never a base red.
  code=1
  if grep -E ' +[0-9]+s$' < <(printf '%s\n' "$table") | grep -vE '^[^ ]+ +(passed|skipped|failed \(exit 1\) )' | grep -q .; then code=124; fi
  printf 'cmux-next swift test (fleet step):\n- Run the changed Swift suites: exit %s (%ss)\n' "$code" "$SECONDS"
  echo "verdict=fail" >>"$out"
  echo "::error title=cmux-next swift test (build fleet)::a Swift suite is red at ${REF:0:12}; the table above names it"
  exit 1
fi
status=0
"$client" run --class isolated --script scripts/ci/cmux-next-steps/swift-test-fleet-step.sh --ref "$REF" \
  --timeout 8100 --queue-timeout 1800 \
  --env "SWIFT_TARGETS=${SWIFT_TARGETS:-}" --env "SWIFT_FILTER=${SWIFT_FILTER:-}" \
  --env "SWIFT_PRIORITY_FILTER=${SWIFT_PRIORITY_FILTER:-}" \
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
