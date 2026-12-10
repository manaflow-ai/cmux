#!/usr/bin/env bash
# cmux-next.yml checks: "String tables (21 languages)".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -o pipefail
mkdir -p "$RUNNER_TEMP/ratchet-debt"
scripts/cmux-next/check-l10n.sh "$GITHUB_WORKSPACE" | tee "$RUNNER_TEMP/ratchet-debt/l10n.log"
