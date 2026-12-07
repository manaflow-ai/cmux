#!/usr/bin/env bash
# cmux-next.yml fast-tier-handback-placement: "Place the fast tier's hand-back".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
if ! grep -q '^def handback_main' scripts/ci/side_lane_placement.py; then
  echo "fast tier hand-back placement: the trusted placement predates it; the tier takes Blacksmith 6 vCPU"
  exit 0
fi
python3 scripts/ci/side_lane_placement.py
