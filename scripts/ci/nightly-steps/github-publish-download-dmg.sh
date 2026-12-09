#!/usr/bin/env bash
# The signer has already published this immutable object. The following
# digest step still requires it to match the tested DMG before any writes.
set -euo pipefail
[[ "$NIGHTLY_BUILD" =~ ^[0-9]+$ && "$CHANNEL_DMG_PREFIX" =~ ^[A-Za-z0-9._-]+$ ]] \
  || { echo "invalid build or DMG prefix" >&2; exit 1; }
dmg="${CHANNEL_DMG_PREFIX}-arm64-${NIGHTLY_BUILD}.dmg"
mkdir -p nightly-out
python3 "$PUBLISH_TOOLING/ci/upload-r2-object.py" --endpoint-url "$R2_ENDPOINT" \
  --bucket "$NIGHTLY_NEXT_R2_BUCKET" --key "${NIGHTLY_NEXT_R2_PREFIX}${dmg}" --download-to "nightly-out/$dmg"
