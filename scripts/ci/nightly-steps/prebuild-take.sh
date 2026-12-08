#!/usr/bin/env bash
# nightly-next-one "Take the prebuilt app" (id nightly-product): the product-reuse seam's hit output. Only nightly-next-one
# waits for an app compiled elsewhere: nightly-next-build's (the nightly pool, on by default; vars.NIGHTLY_NEXT_BUILD_OFF_SIGNER=off
# turns it off) or the compile guest's (vars.NIGHTLY_NEXT_PREBUILD=on). The hedge and every other caller get hit=false.
set -euo pipefail
if [[ "${GITHUB_JOB:-}" != nightly-next-one || ( "${NIGHTLY_NEXT_PREBUILD:-}" != on && "${NIGHTLY_NEXT_BUILD_OFF_SIGNER:-}" == off ) ]]; then
  echo hit=false >> "$GITHUB_OUTPUT"
  exit 0
fi
exec python3 scripts/ci/nightly_prebuild.py take
