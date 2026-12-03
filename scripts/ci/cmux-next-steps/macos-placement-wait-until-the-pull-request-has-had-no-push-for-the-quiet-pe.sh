#!/usr/bin/env bash
# cmux-next.yml macos-placement: "Wait until the pull request has had no push for the quiet period".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -euo pipefail
# Why: 2026-11-24-macos-placement-3.md
[[ "$QUIET_SECONDS" =~ ^[0-9]+$ ]] || QUIET_SECONDS=300
(( QUIET_SECONDS <= 600 )) || QUIET_SECONDS=600
now="$(date -u +%s)"
pushed="$(date -u -d "$PUSHED_AT" +%s 2>/dev/null)" || pushed="$now"
wait=$(( pushed + QUIET_SECONDS - now ))
(( wait <= QUIET_SECONDS )) || wait=$QUIET_SECONDS
if (( wait <= 0 )); then
  echo "The last push ($PUSHED_AT) is ${QUIET_SECONDS}s or more ago; no wait."
  exit 0
fi
echo "Waiting ${wait}s so a push within ${QUIET_SECONDS}s of $PUSHED_AT replaces this run before its Mac jobs start."
sleep "$wait"
