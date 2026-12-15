#!/usr/bin/env bash
# cmux-next.yml fast-tier-cargo: "Reuse that pass".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
replay_started_at="$(date +%s.%N)"
echo "::notice title=cmux-next fast tier (cargo) reused::$RUN_URL passed on the same inputs (${SHA:0:12})"
echo "Reused $RUN_URL: it passed on \`${SHA:0:12}\` with the same inputs (\`$KEY\`)." >> "$GITHUB_STEP_SUMMARY"
REPLAY_STARTED_AT="$replay_started_at" bash -e scripts/ci/cmux-next-steps/fast-tier-cargo-record-replay.sh
