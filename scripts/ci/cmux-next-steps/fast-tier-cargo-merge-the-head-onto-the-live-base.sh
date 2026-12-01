#!/usr/bin/env bash
# cmux-next.yml fast-tier-cargo: "Merge the head onto the live base".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
# An inline step, not a local action: a stale merge commit may predate both.
if grep -qs merge-live-base scripts/ci/compile_preflight.py; then
  python3 -I scripts/ci/compile_preflight.py merge-live-base . "$BASE_REF" "$PR_NUMBER"
else
  echo "this checkout predates scripts/ci/compile_preflight.py merge-live-base; keeping GitHub's merge commit"
fi
