#!/usr/bin/env bash
# cmux-next.yml checks: "Fail on any red check".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
v="$(GIT_CONFIG_GLOBAL=/dev/null GIT_NO_REPLACE_OBJECTS=1 /usr/bin/git cat-file blob "$GITHUB_SHA:scripts/ci/cmux_next_checks_verdict.sh")"
/bin/bash -c "$v"
