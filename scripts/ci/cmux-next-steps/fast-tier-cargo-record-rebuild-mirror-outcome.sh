#!/usr/bin/env bash
# cmux-next.yml fast-tier-cargo: "Record rebuild mirror outcome".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
python3 -I scripts/ci/rebuild_mirror.py finish \
  --plan "$RUNNER_TEMP/ci-rebuild-plan.json" --outcome "$JOB_OUTCOME" \
  --execution-receipt "$RUNNER_TEMP/cmux-next-fast-tier-cargo.json" \
  --output "$RUNNER_TEMP/ci-rebuild-result.json" >> "$GITHUB_OUTPUT"
