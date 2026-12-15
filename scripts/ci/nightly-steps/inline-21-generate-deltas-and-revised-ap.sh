#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job generate-nightly-deltas).
set -e
set -euo pipefail
feed="appcast.xml"
if [ "$NIGHTLY_VARIANT" != "universal" ]; then
  feed="appcast-${NIGHTLY_VARIANT}.xml"
fi
./scripts/ci/generate-nightly-deltas.sh \
  "nightly-delta/input/${CHANNEL_DMG_PREFIX}-${NIGHTLY_VARIANT}-${NIGHTLY_BUILD}.dmg" \
  "nightly-delta/input/$feed" nightly-delta/output
ls -l nightly-delta/output

