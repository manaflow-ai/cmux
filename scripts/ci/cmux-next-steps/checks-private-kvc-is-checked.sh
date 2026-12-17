#!/usr/bin/env bash
# cmux-next.yml checks: "Private KVC is checked".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
python3 -I scripts/cmux-next/test_check_raw_kvc.py
python3 -I scripts/cmux-next/check-raw-kvc.py "$GITHUB_WORKSPACE/Packages/macOS/CmuxNext"
