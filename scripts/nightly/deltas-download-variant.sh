#!/usr/bin/env bash
# nightly.yml build-nightly-deltas, "Download published variant (parallel)": the CDN feed first, then the run artifact.
# Moved verbatim out of the workflow to keep nightly.yml under its size budget (tests/test_ci_workflow_file_size.py). It sits
# in cmux-owned scripts/nightly, not the cmux-infra copy under scripts/ci, and the step runs it from .publish-tooling (this
# workflow commit) with bash -e, as GitHub ran the inline block. The step env: sets every input.
if DELTA_INPUT_DIR="$RUNNER_TEMP/nightly-delta/input" bash .publish-tooling/scripts/nightly/deltas-variant-from-feed.sh; then
  exit 0
fi
python3 .publish-tooling/scripts/ci/download-run-artifact.py --name "$VARIANT_ARTIFACT_NAME" --run-id "$SOURCE_RUN" --out "$RUNNER_TEMP/nightly-delta/input" --connections 16
