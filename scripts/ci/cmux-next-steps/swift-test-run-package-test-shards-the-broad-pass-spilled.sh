#!/usr/bin/env bash
# cmux-next.yml swift-test: "Run package test shards the broad pass spilled".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
# It runs in the step's working-directory, Packages/macOS/CmuxNext.
set -euo pipefail
deadline=$(( $(date +%s) + 1680 ))
python3 ../../../scripts/cmux-next/swift-test-shards.py spilled --from "$RUNNER_TEMP/cmux-next-spilled-shards.json" \
  --wrapper ../../../scripts/cmux-next/swift-test-with-hang-sampler.sh --deadline "$deadline"
