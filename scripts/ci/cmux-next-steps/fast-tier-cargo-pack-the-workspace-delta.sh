#!/usr/bin/env bash
# cmux-next.yml fast-tier-cargo: "Pack the workspace delta".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -euo pipefail
start=$SECONDS
scripts/ci/cargo-target-delta.sh pack cmux-tui/target "$RUNNER_TEMP/cargo-delta.stamp" \
  "$RUNNER_TEMP/cargo-delta-out" host | tee -a "$GITHUB_STEP_SUMMARY"
echo "cargo delta: pack took $((SECONDS - start)) s" | tee -a "$GITHUB_STEP_SUMMARY"
