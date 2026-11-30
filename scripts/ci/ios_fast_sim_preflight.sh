#!/usr/bin/env bash
# The ios fast verdict's simulator preflight (pr-pipeline.yml's "Preflight the iOS simulator" step).
#
# A plan with kit tests needs an iOS 26 iPhone simulator (scripts/ci/ios_sim_udid.py). On a Mac without one:
#   HAND_OFF=true  (the ios-fast job): writes moved=true to $GITHUB_OUTPUT and exits 0, so ios-fast-elsewhere runs the
#                  verdict on the picker's retry Mac and this job's later steps skip;
#   otherwise      (ios-fast-elsewhere): exits 1 with the cause, since there is no further Mac to move to.
# A plan without kit tests needs no simulator and passes.
#
#   PLAN='{"tests":["CmuxMobileShellTests"]}' HAND_OFF=true bash scripts/ci/ios_fast_sim_preflight.sh
set -uo pipefail
plan="${PLAN:?PLAN is the plan JSON of scripts/ci/ios_fast_verdict.py}"
tests="$(python3 -I -c 'import json, sys; v = json.loads(sys.argv[1]).get("tests"); print(" ".join(v) if isinstance(v, list) else ("1" if v else ""))' "$plan")" || exit 1
out="${GITHUB_OUTPUT:-/dev/null}"
if [[ -z "$tests" ]]; then
  echo "No kit tests planned: no simulator needed"
  echo "moved=false" >> "$out"
  exit 0
fi
if python3 -I "${SIM_UDID:-scripts/ci/ios_sim_udid.py}" >/dev/null; then
  echo "moved=false" >> "$out"
  exit 0
fi
runner="${RUNNER_NAME:-this Mac}"
if [[ "${HAND_OFF:-}" == true ]]; then
  echo "::warning title=iOS fast verdict::no available iOS 26 iPhone simulator on $runner; the verdict runs on the retry Mac (ios fast verdict (another Mac)). The runner should not carry the sim-first label: fleet runner heal."
  echo "moved=true" >> "$out"
  exit 0
fi
echo "::error title=iOS fast verdict::no available iOS 26 iPhone simulator on $runner either; the kit tests ($tests) cannot run here"
exit 1
