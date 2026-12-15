#!/usr/bin/env bash
# nightly.yml, nightly-next-deltas-publish: check the published feed offers the deltas (moved out of the workflow, 480,000-byte guard).
set -euo pipefail
python3 "$PUBLISH_TOOLING/ci/nightly_next_delta_check.py" check --feed-url "$NIGHTLY_NEXT_FEED_BASE/appcast-arm64.xml" --build "$BUILD" | tee -a "$GITHUB_STEP_SUMMARY"
