#!/usr/bin/env bash
# cmux-next.yml checks: "UI text says only what you can act on".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
base=()
[[ "$EVENT_NAME" == pull_request ]] && base=(--base HEAD^1)
python3 -I scripts/cmux-next/check-ui-text-budget.py ${base[@]+"${base[@]}"} "$GITHUB_WORKSPACE"
