#!/usr/bin/env bash
# nightly-next-sign-app "Take the prebuilt app" (id nightly-product): the product-reuse seam's hit output. Only nightly-next-sign-app,
# and only with vars.NIGHTLY_NEXT_PREBUILD=on, waits for the guest job's app; the hedge and every other caller get hit=false.
set -euo pipefail
if [[ "${GITHUB_JOB:-}" != nightly-next-sign-app || "${NIGHTLY_NEXT_PREBUILD:-}" != on ]]; then
  echo hit=false >> "$GITHUB_OUTPUT"
  exit 0
fi
exec python3 scripts/ci/nightly_prebuild.py take
