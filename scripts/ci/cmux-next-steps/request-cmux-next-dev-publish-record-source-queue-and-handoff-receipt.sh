#!/usr/bin/env bash
# cmux-next.yml request-cmux-next-dev-publish: "Record source queue and handoff receipt".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -euo pipefail
mkdir -p "$RUNNER_TEMP/cmux-next-dev-handoff"
gh api "repos/$GH_REPO/actions/runs/$RUN_ID/jobs?filter=latest&per_page=100" > "$RUNNER_TEMP/cmux-next-dev-handoff/jobs.json"
gh api "repos/$GH_REPO/actions/runs/$RUN_ID" > "$RUNNER_TEMP/cmux-next-dev-handoff/run.json"
# The job has no checkout: read the receipt script at this run's commit.
gh api -H 'Accept: application/vnd.github.raw' "repos/$GH_REPO/contents/scripts/ci/cmux-next-dev-handoff-receipt.py?ref=$GITHUB_SHA" > "$RUNNER_TEMP/cmux-next-dev-handoff/receipt.py"
python3 -I "$RUNNER_TEMP/cmux-next-dev-handoff/receipt.py" "$RUNNER_TEMP/cmux-next-dev-handoff/jobs.json" "$RUNNER_TEMP/cmux-next-dev-handoff/run.json" "$RUN_ID" "$SOURCE_SHA" "$GITHUB_STEP_SUMMARY" "$RUNNER_TEMP/cmux-next-dev-handoff/receipt.json"
