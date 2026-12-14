#!/usr/bin/env bash
# nightly.yml, nightly-next-deltas-publish: upload the signed deltas (moved out of the workflow, 480,000-byte guard).
set -euo pipefail
if ! compgen -G "nightly-deltas/*.delta" >/dev/null; then
  echo "No delta was built; the feed keeps the full-only item"
  exit 0
fi
bash "$PUBLISH_TOOLING/ci/nightly-steps/republish-deltas-upload-next-appcasts.sh"
