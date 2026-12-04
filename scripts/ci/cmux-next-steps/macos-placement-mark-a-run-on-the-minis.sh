#!/usr/bin/env bash
# cmux-next.yml macos-placement: "Mark a run on the minis".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -euo pipefail
marker="$RUNNER_TEMP/macos-pool-persistent.json"
echo '{}' > "$marker"
echo "path=$marker" >> "$GITHUB_OUTPUT"
