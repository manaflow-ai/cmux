#!/usr/bin/env bash
# Moved out of the workflow to keep the workflow under its size budget (tests/test_ci_workflow_file_size.py).
set -euo pipefail
# Why: docs/ci/nightly-workflow-notes/count-gh-api-repos-github-repository-actions-run-2.md
if ! count="$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/artifacts?name=$ARTIFACT&per_page=20" --jq '[.artifacts[] | select(.expired == false)] | length')"; then
  echo "::warning::could not list this run's prepared artifacts; preparing the variant here"
  count=0
fi
if [ "$count" -gt 0 ]; then { echo "exists=true" >> "$GITHUB_OUTPUT"; echo PREPARE_REUSED=true >> "$GITHUB_ENV"; }; else echo "exists=false" >> "$GITHUB_OUTPUT"; fi
