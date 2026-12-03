#!/usr/bin/env bash
# cmux-next.yml swift-canary: "Report the build fleet compile verdict".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
echo "The build fleet compiled and linked the cmux-next app at this commit; the Mac canary was not needed."
{
  echo "### Swift canary"
  echo
  echo "The build fleet compiled and linked the cmux-next app at this commit (swift-canary-fleet), so this canary did not take a Mac."
} >> "$GITHUB_STEP_SUMMARY"
