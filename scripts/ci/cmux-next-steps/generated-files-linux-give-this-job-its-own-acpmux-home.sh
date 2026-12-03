#!/usr/bin/env bash
# cmux-next.yml generated-files-linux: "Give this job its own acpmux home".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
home="$RUNNER_TEMP/acpmux-home"
rm -rf "$home" && mkdir -m 700 "$home"
echo "ACPMUX_HOME=$RUNNER_TEMP/acpmux-home" >> "$GITHUB_ENV"
echo "ACPMUX_SOCKET=" >> "$GITHUB_ENV"
