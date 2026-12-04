#!/usr/bin/env bash
# cmux-next.yml fast-tier-cargo: "Apply the workspace delta".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -euo pipefail
scripts/ci/cargo-target-delta.sh apply cmux-tui/target "$RUNNER_TEMP/cargo-delta" \
  "$RUNNER_TEMP/cargo-delta.stamp" host | tee -a "$GITHUB_STEP_SUMMARY"
