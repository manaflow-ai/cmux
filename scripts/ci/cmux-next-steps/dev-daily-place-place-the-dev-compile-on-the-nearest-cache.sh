#!/usr/bin/env bash
# cmux-next.yml dev-daily-place: "Place the DEV compile on the nearest cache".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -uo pipefail
git init -q --bare "$GAP_REPO"
bash scripts/ci/timeout.sh 60 git -C "$GAP_REPO" fetch --no-recurse-submodules -q --no-tags --filter=tree:0 --depth=300 \
  "$GAP_REMOTE" "$SHA" || echo "::warning::no history for the cache distances"
python3 -I scripts/ci/dev_landing_place.py >> "$GITHUB_OUTPUT"
