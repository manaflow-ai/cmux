#!/usr/bin/env bash
# cmux-next.yml fast-tier-rerun-placement: "Place the fast tier's re-run".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
if ! grep -q '^def rerun_fleet_main' scripts/ci/side_lane_placement.py; then
  echo "fast tier re-run placement: the trusted placement predates it; the tier keeps its route"
  exit 0
fi
# Why: note-537
FAST_TIER_STATUS="$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/attempts/$GITHUB_RUN_ATTEMPT/jobs?per_page=100" \
  --jq '[.jobs[] | select(.name == "cmux-next fast tier") | .status] | first // empty')" || FAST_TIER_STATUS=""
export FAST_TIER_STATUS
python3 scripts/ci/side_lane_placement.py
