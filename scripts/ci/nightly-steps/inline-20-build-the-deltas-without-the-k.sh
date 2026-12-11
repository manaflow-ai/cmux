#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job build-nightly-deltas).
set -e
set -euo pipefail
feed="appcast.xml"
if [ "$NIGHTLY_VARIANT" != "universal" ]; then
  feed="appcast-${NIGHTLY_VARIANT}.xml"
fi
./.publish-tooling/scripts/ci/generate-nightly-deltas.sh \
  "$RUNNER_TEMP/nightly-delta/input/${CHANNEL_DMG_PREFIX}-${NIGHTLY_VARIANT}-${NIGHTLY_BUILD}.dmg" \
  "$RUNNER_TEMP/nightly-delta/input/$feed" nightly-delta/prebuilt
rm -f nightly-delta/prebuilt/*.xml
ls -l nightly-delta/prebuilt
