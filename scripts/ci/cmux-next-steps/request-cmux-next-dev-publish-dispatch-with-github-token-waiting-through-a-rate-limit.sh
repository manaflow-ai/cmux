#!/usr/bin/env bash
# cmux-next.yml request-cmux-next-dev-publish: "Dispatch with GITHUB_TOKEN, waiting through a rate limit".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -uo pipefail
for pool in ${POOL_TOKENS:-}; do
  if GH_TOKEN="$pool" gh workflow run cmux-next-dev-daily.yml --repo "$GH_REPO" --ref main -f "source_run_id=$SOURCE_RUN_ID"; then
    echo "Requested cmux NEXT DEV publication for source run $SOURCE_RUN_ID (CI pool token)"
    exit 0
  fi
done
echo "::warning title=DEV handoff::the manaflow-glaeda-route token did not dispatch; using GITHUB_TOKEN"
waited=0
for try in 1 2 3; do
  if out="$(gh workflow run cmux-next-dev-daily.yml --repo "$GH_REPO" --ref main -f "source_run_id=$SOURCE_RUN_ID" 2>&1)"; then
    echo "Requested cmux NEXT DEV publication for source run $SOURCE_RUN_ID (GITHUB_TOKEN)"
    exit 0
  fi
  echo "$out" >&2
  grep -qiE 'rate limit exceeded|secondary rate limit|too many requests|HTTP 429' <<<"$out" || exit 1
  [[ "$try" -lt 3 ]] || exit 1
  now="$(date +%s)"
  reset="$(gh api rate_limit --jq '.resources.core.reset' 2>/dev/null || echo 0)"
  [[ "$reset" =~ ^[0-9]+$ ]] || reset=0
  wait=$(( reset > now ? reset - now + 5 : 60 ))
  (( wait > 3600 - waited )) && wait=$(( 3600 - waited ))
  (( wait > 0 )) || exit 1
  echo "::notice title=GitHub API budget::dispatch refused for the rate limit (try $try of 3); waiting ${wait}s for the reset"
  # The job's deadline (JOB_END_EPOCH, scripts/ci/job_deadline.sh): a wait the runner would cut off is a named red, not a cancel.
  if [ -n "${JOB_END_EPOCH:-}" ] && [ "${wait:-0}" -gt $((JOB_END_EPOCH - 90 - $(date +%s))) ]; then
    until_z="$(date -u -d "@$(($(date +%s) + wait))" +%H:%MZ 2>/dev/null || date -u -r "$(($(date +%s) + wait))" +%H:%MZ)"
    echo "::error title=GitHub rate limit::rate-limited until $until_z; not waiting ${wait}s: the job ends first (JOB_END_EPOCH). Rerun after $until_z."
    exit 1
  fi
  sleep "$wait"
  waited=$(( waited + wait ))
done
exit 1
