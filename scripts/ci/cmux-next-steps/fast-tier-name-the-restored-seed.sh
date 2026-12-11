#!/usr/bin/env bash
# cmux-next.yml fast-tier: "Name the restored seed".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
echo "commit=${MATCHED##*-}" >> "$GITHUB_OUTPUT"
echo "home-key=${MATCHED/-swift-/-home-}" >> "$GITHUB_OUTPUT"
if [[ "$SEED_ROOT" == 1 ]]; then python3 scripts/ci/owned_spm_scratch.py seeded "$ROOT" "$MATCHED"; fi
