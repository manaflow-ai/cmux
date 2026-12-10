#!/usr/bin/env bash
set -euo pipefail
SPARKLE_PRIVATE_KEY="$(./scripts/ci/nightly-sparkle-key.sh)"
export SPARKLE_PRIVATE_KEY
# The new item carries the bundle's macOS floor (14.0 for cmux-next since 2026-10-13),
# so older macOS keeps the previous (legacy) items still in the feed.
SPARKLE_MINIMUM_SYSTEM_VERSION="$(python3 scripts/ci/appcast_minimum_system_version.py floor "$CHANNEL_APP_PATH")"
export SPARKLE_MINIMUM_SYSTEM_VERSION
# nightly-next ships the deltas from its nearest earlier builds with the build itself (hq#13299).
# A build tree from before it has no script: that build publishes full-only, as before.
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
