#!/usr/bin/env bash
# Moved out of .github/workflows/nightly.yml to keep the workflow under the size line.
# Step: Generate Sparkle appcasts (nightly), in build-sign-notarize-nightly and nightly-next-one. Runs from the build checkout.
# Why: docs/ci/nightly-workflow-notes/2026-11-26-build-sign-notarize-nightly-5.md
set -euo pipefail
SPARKLE_PRIVATE_KEY="$(./scripts/ci/nightly-sparkle-key.sh)"
export SPARKLE_PRIVATE_KEY
# Why: docs/ci/nightly-workflow-notes/2026-12-10-the-new-item-carries-the-bundle-s-macos-l3838.md
SPARKLE_MINIMUM_SYSTEM_VERSION="$(python3 scripts/ci/appcast_minimum_system_version.py floor "$CHANNEL_APP_PATH")"
export SPARKLE_MINIMUM_SYSTEM_VERSION
# Why: docs/ci/nightly-workflow-notes/2026-12-10-nightly-next-ships-the-deltas-from-its-n-l3855.md
if [ "$TRACK" = nightly-next ] && [ -f scripts/ci/nightly-steps/appcast-with-nearest-deltas.sh ]; then
  bash scripts/ci/nightly-steps/appcast-with-nearest-deltas.sh
  exit 0
fi
SPARKLE_DELTA_NAME_PREFIX="${CHANNEL_DMG_PREFIX}-${NIGHTLY_VARIANT}-" \
  ./scripts/sparkle_generate_appcast.sh "$NIGHTLY_DMG_IMMUTABLE" "$CHANNEL_RELEASE_TAG" "$NIGHTLY_APPCAST"
ls -l "$NIGHTLY_DMG_IMMUTABLE" "$NIGHTLY_DMG_RELEASE" "$NIGHTLY_APPCAST"
if grep -q 'sparkle:deltas' "$NIGHTLY_APPCAST"; then
  echo "ERROR: first publication appcasts must contain full archives only" >&2
  exit 1
fi
