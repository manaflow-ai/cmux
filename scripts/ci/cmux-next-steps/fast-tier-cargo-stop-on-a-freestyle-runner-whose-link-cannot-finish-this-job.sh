#!/usr/bin/env bash
# cmux-next.yml fast-tier-cargo: "Stop on a Freestyle runner whose link cannot finish this job".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
took=$(( $(date +%s) - ${FSR_CHECKOUT_T0:-$(date +%s)} ))
if (( took > 180 )); then
  echo "::error title=fast tier (cargo) link too slow::checkout took ${took} s on Freestyle runner ${RUNNER_NAME} (pool runners: 18-74 s). The apt, zig, rustup and R2 steps after it are network-bound too and ran past the 30-minute job timeout on every such runner (0 of 90 passed, 2026-11-26): stopping now instead. Rerun the job; it is not the PR."
  exit 1
fi
echo "checkout took ${took} s on ${RUNNER_NAME}: link fast enough, continuing"
