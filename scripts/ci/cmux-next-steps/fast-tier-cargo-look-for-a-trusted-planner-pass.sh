#!/usr/bin/env bash
# cmux-next.yml fast-tier-cargo: "Look for a trusted planner pass".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
python3 -I scripts/ci/job_reuse.py lookup --key "$KEY" \
  --trusted-branch feat-cmux-next --trusted-event push \
  --trusted-workflow .github/workflows/cmux-next.yml >> "$GITHUB_OUTPUT"
