#!/usr/bin/env bash
# cmux-next.yml swift-canary: "Report the superseded push".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
echo "A newer feat-cmux-next push superseded this one; its tip check covers these commits, so this canary did not take a Mac."
{
  echo "### Swift canary"
  echo
  echo "Superseded push: the build fleet checks the newest feat-cmux-next tip instead (swift-canary-fleet), and a red there names the commits it covers."
} >> "$GITHUB_STEP_SUMMARY"
