#!/usr/bin/env bash
# cmux-next.yml checks: "UI font (the system font)".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
if [[ "$EVENT_NAME" == pull_request ]]; then
  # Only a shallow checkout fetches shallow: a full clone must not turn shallow (tests/test_ci_no_shallow_dev_fetch.py).
  depth=()
  [[ "$(git rev-parse --is-shallow-repository)" == true ]] && depth=(--depth=200)
  git fetch --no-recurse-submodules --no-tags --quiet ${depth[@]+"${depth[@]}"} origin "$GITHUB_SHA" || true
  python3 -I scripts/cmux-next/check-ui-font.py --rev HEAD --base HEAD^1
else
  python3 -I scripts/cmux-next/check-ui-font.py --rev HEAD
fi
