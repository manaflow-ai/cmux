#!/usr/bin/env bash
# cmux-next.yml app-compile-placement: "Place the app compile on an idle gateway runner".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
if ! grep -q '^def app_compile_gateway_main' scripts/ci/side_lane_placement.py; then
  echo "app compile placement: the trusted placement predates it; app-compile-fleet skips"
  exit 0
fi
python3 scripts/ci/side_lane_placement.py
