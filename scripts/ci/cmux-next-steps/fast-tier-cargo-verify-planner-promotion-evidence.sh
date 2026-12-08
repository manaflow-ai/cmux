#!/usr/bin/env bash
# cmux-next.yml fast-tier-cargo: "Verify planner promotion evidence".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
python3 -I scripts/ci/rebuild_mirror.py verify-evidence \
  --root . --rev "$GITHUB_SHA" --job fast-tier-cargo \
  --evidence-json "$CI_REBUILD_MIRROR_EVIDENCE" >> "$GITHUB_OUTPUT"
