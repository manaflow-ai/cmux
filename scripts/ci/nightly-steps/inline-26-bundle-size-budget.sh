#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job nightly-next-one).
set -e
# Ran beside the smoke, the delta wait and the feed ("Start the bundle size budget"); joined here, after the feed is
# out (one-job.sh size-budget-join). A red budget fails this step.
here="$(cd "$(dirname "$0")" && pwd)"
PUBLISH_TOOLING="${PUBLISH_TOOLING:-$(cd "$here/../.." && pwd)}" exec bash "$here/one-job.sh" size-budget-join
