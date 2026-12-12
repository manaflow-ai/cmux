#!/usr/bin/env bash
# cmux-next.yml checks: "Reduce Motion audit".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
python3 -I scripts/cmux-next/test_reduce_motion_audit.py
python3 -I scripts/cmux-next/reduce-motion-audit.py --root "$GITHUB_WORKSPACE" --check
