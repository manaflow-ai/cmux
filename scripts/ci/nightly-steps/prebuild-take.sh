#!/usr/bin/env bash
# The signer job's "Take the prebuilt app" (id nightly-product): the product-reuse seam's hit output. Only nightly-next-one or nightly-next-sign-app,
# and only with vars.NIGHTLY_NEXT_PREBUILD=on, waits for the guest job's app; the hedge and every other caller get hit=false.
set -euo pipefail
if [[ ( "${GITHUB_JOB:-}" != nightly-next-one && "${GITHUB_JOB:-}" != nightly-next-sign-app ) || "${NIGHTLY_NEXT_PREBUILD:-}" != on ]]; then
  echo hit=false >> "$GITHUB_OUTPUT"
  exit 0
fi
exec python3 scripts/ci/nightly_prebuild.py take
