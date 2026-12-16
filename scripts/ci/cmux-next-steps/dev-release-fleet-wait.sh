#!/usr/bin/env bash
# cmux-next.yml dev-release-fleet: send the dev_daily "cmux NEXT DEV Release compile" to a fleet Mac
# (scripts/ci/cmux-next-steps/dev-release-fleet-step.sh, `--class isolated`, admitted by the controller's capacity
# ledger), wait on Linux, and fetch the Release app zip it built (`--artifact`) for the job's upload step.
# verdict=pass (zip at $RUNNER_TEMP/cmux-next-dev-daily-unsigned-<sha>.app.zip, archive=<that path>) | fail when
# the step ran; anything else (no client, no route, queue timeout, an admission refusal, a pass whose zip could not
# be fetched) is verdict=unavailable and exits 0, so "cmux NEXT DEV Release compile" runs on its Mac runner as before.
set -uo pipefail
out="${GITHUB_OUTPUT:-/dev/null}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
unavailable() {
  echo "verdict=unavailable" >>"$out"
  echo "::warning title=cmux NEXT DEV Release compile (build fleet)::$1; the Release compile runs on its Mac runner"
  echo "### cmux NEXT DEV Release compile on the build fleet: unavailable ($1)" >>"$summary"
  exit 0
}
client="${CMUX_CI_CLIENT:-}"
[[ -n "$client" && -x "$client" ]] || unavailable "no fleet client on runner ${RUNNER_NAME:-?}"
[[ "${REF:-}" =~ ^[0-9a-f]{40}$ ]] || unavailable "REF is not a commit"
[[ -z "${TREE_KEY:-}" || "$TREE_KEY" =~ ^[0-9a-f]{40}$ ]] || unavailable "the tree key is not a 40-hex key"
tmp="${RUNNER_TEMP:-/tmp}"
log="$tmp/dev-release-fleet.log"
archive="$tmp/cmux-next-dev-daily-unsigned-${REF}.app.zip"
# The Mac job's CMUX_CI_REQUIRED_MACOS_SDK_MAJOR: 27 for an Xcode 27 app, else 26.
sdk=26
[[ "${XCODE_APP:-}" == *Xcode_27* ]] && sdk=27
status=0
"$client" run --class isolated --script scripts/ci/cmux-next-steps/dev-release-fleet-step.sh --ref "$REF" \
  --artifact .build/artifacts/cmux-next-dev-release.app.zip --timeout 4200 --queue-timeout 1800 \
  --env "CMUX_DEV_RUN_ID=${GITHUB_RUN_ID:-}" --env "CMUX_DEV_RUN_ATTEMPT=${GITHUB_RUN_ATTEMPT:-1}" \
  --env "DEV_DAILY_SHA=$REF" --env "CMUX_TUI_TREE_KEY=${TREE_KEY:-}" \
  --env "CMUX_TUI_TREE_PUBLISHER_SHA=${PUBLISHER_SHA:-}" --env "CMUX_CI_XCODE_APP=${XCODE_APP:-}" \
  --env "CMUX_CI_REQUIRED_MACOS_SDK_MAJOR=$sdk" --env "CMUX_NEXT_SWIFT_COMPILATION_MODE=${SWIFT_MODE:-auto}" \
  2>&1 | tee "$log" || status=${PIPESTATUS[0]}
# The step script prints this line last; without it the step never finished, so there is no verdict.
grep -q '^cmux NEXT DEV Release compile (fleet step):' "$log" || unavailable "the fleet step did not finish (client exit $status)"
{
  echo "### cmux NEXT DEV Release compile on the build fleet at ${REF:0:12}"
  echo
  sed -n '/^cmux NEXT DEV Release compile (fleet step):/,$p' "$log" | grep '^- ' || true
} >>"$summary"
if [[ "$status" -ne 0 ]]; then
  echo "verdict=fail" >>"$out"
  echo "::error title=cmux NEXT DEV Release compile (build fleet)::a step failed at ${REF:0:12}; the step lines above name it"
  exit 1
fi
step="$(grep -o -E 'step [0-9a-f]{24}' "$log" | head -1 | cut -d' ' -f2 || true)"
[[ -n "$step" ]] || unavailable "the client named no step id, so the Release app cannot be fetched"
rm -f -- "$archive"
"$client" artifact "$step" "$archive" || true
# A compile that passed but whose app never reached this runner is no product: the Mac job compiles it.
[[ -s "$archive" ]] || unavailable "the Release app zip from step $step could not be fetched"
echo "archive=$archive" >>"$out"
echo "verdict=pass" >>"$out"
