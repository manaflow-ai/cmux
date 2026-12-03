#!/usr/bin/env bash
# cmux-next.yml cmux-scheme-compile: "Require the requested DEV daily commit".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
if [[ -n "$SAME_TREE_SHA" ]]; then
  [[ "$DEV_DAILY_SHA" == "$SAME_TREE_SHA" ]] || {
    echo "error: deferred dev_daily asked for $DEV_DAILY_SHA but same-tree mode is $SAME_TREE_SHA" >&2
    exit 1
  }
else
  [[ "$DEV_DAILY_SHA" == "$GITHUB_SHA" ]] || {
    echo "error: dev_daily asked for $DEV_DAILY_SHA but this run checked out $GITHUB_SHA; the next dispatcher tick takes the new tip" >&2
    exit 1
  }
fi
