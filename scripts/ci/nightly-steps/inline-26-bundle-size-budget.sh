#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job nightly-next-one).
set -e
# Ran beside the smoke and the delta wait ("Start the bundle size budget"); the deltas join read its
# status. A red budget fails this step, after the feed is out.
[ "${BUDGET_RESULT:-}" != failed ] || { echo "::error::the bundle size budget failed (its log is in the delta wait step)"; exit 1; }
