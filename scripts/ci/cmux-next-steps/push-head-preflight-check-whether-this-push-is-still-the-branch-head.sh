#!/usr/bin/env bash
# cmux-next.yml push-head-preflight: "Check whether this push is still the branch head".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -euo pipefail
current=true
if [[ "$EVENT_NAME" == push && "$REF" == refs/heads/feat-cmux-next && "$POSTMERGE_BATCH_RUN" == false ]]; then
  current=false
  echo "CI_POSTMERGE_BATCH: $SHA is inside a taken batch window; its window's run covers it."
elif [[ "$EVENT_NAME" == push && "$REF" == refs/heads/feat-cmux-next ]]; then
  authorization="$(printf 'x-access-token:%s' "$GH_TOKEN" | base64 | tr -d '\n')"
  remote_sha="$(timeout 15 git -c "http.extraHeader=Authorization: Basic $authorization" \
    ls-remote "${SERVER_URL}/${REPOSITORY}.git" "$REF" 2>/dev/null | awk 'NR==1{print $1}')" || remote_sha=""
  if [[ -n "$remote_sha" && "$remote_sha" != "$SHA" ]]; then
    current=false
    echo "Superseded feat-cmux-next push $SHA; current branch head is $remote_sha."
  elif [[ -z "$remote_sha" ]]; then
    echo "::warning::could not resolve the current feat-cmux-next head; keeping macOS work enabled"
  else
    echo "Current feat-cmux-next head is $SHA."
  fi
fi
echo "current=$current" >> "$GITHUB_OUTPUT"
