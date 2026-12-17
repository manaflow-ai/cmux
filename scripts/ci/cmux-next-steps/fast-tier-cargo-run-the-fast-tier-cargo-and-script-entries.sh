#!/usr/bin/env bash
# cmux-next.yml fast-tier-cargo: "Run the fast tier (cargo and script entries)".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
python3 -I scripts/cmux-next/fast-tier.py --kind cargo --kind script \
  ${PATHS_FILE:+--changed-files "$PATHS_FILE"} --receipt "$RUNNER_TEMP/cmux-next-fast-tier-cargo.json"
