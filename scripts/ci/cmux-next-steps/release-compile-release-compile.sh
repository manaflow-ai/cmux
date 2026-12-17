#!/usr/bin/env bash
# cmux-next.yml release-compile: "Release compile".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
derived_data="$(scripts/cmux-next/release-derived-data-path.sh release-compile Release)"
[[ "$CMUX_NEXT_RUNNER" == glaeda-* || "$CMUX_NEXT_RUNNER" == mac-* || "$CMUX_NEXT_RUNNER" == cmux-mac* ]] || export CMUX_NEXT_RELEASE_FLEET_CAS=off
scripts/cmux-next/release-compile-fleet-cas.sh "$derived_data"
