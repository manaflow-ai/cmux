#!/usr/bin/env bash
# nightly.yml published-in: "Comment the build on its PRs". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
# Each PR gets "NIGHTLY <build> at <time>" once the live feed serves the build (Leo 2026-11-26: "do we
# display which prs go into which nightly"); the time is the feed item's pubDate.
set -euo pipefail
# Bounded, so the tail run finishes once the build is out (docs/ci/nightly-workflow-notes/2026-11-30-published-in-bounded.md):
# a refusal never sleeps to an hourly reset, and past the budget no new PR is started.
export GH_BUDGET_WAIT_MAX_SECONDS="${GH_BUDGET_WAIT_MAX_SECONDS:-60}" COMMENT_BUDGET_SECONDS="${COMMENT_BUDGET_SECONDS:-480}"
if [ "$PUBLISHED_SHA" = "$HEAD_SHA" ]; then echo "Empty span."; exit 0; fi
python3 scripts/ci/published_in_comments.py --repo "$GITHUB_REPOSITORY" \
  --since "$PUBLISHED_SHA" --head "$HEAD_SHA" \
  --name "NIGHTLY $NIGHTLY_BUILD" \
  --build "$NIGHTLY_BUILD" --feed "$FEED_BASE/appcast-arm64.xml" \
  --url "https://github.com/$GITHUB_REPOSITORY/releases/tag/nightly-next"
