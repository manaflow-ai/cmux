#!/usr/bin/env bash
# cmux-next.yml checks: "Crash safety".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
if [[ "$FULL_CI" != true ]]; then
  echo "Crash ratchet is a batch cadence check; ordinary PRs receive the fast tier only."
  exit 0
fi
scripts/cmux-next/check-crash-safety.sh "$GITHUB_WORKSPACE/Packages/macOS/CmuxNext"
