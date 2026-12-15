#!/usr/bin/env bash
# nightly.yml, publish-nightly-next-github: download the immutable DMG from R2 (moved out of the workflow, 480,000-byte guard).
# Why: 2026-12-12-publish-nightly-next-github.md
set -euo pipefail
[[ "$NIGHTLY_BUILD" =~ ^[0-9]+$ && "$CHANNEL_DMG_PREFIX" =~ ^[A-Za-z0-9._-]+$ ]] \
  || { echo "invalid build or DMG prefix" >&2; exit 1; }
dmg="${CHANNEL_DMG_PREFIX}-arm64-${NIGHTLY_BUILD}.dmg"
mkdir -p nightly-out
python3 "$PUBLISH_TOOLING/ci/upload-r2-object.py" --endpoint-url "$R2_ENDPOINT" \
  --bucket "$NIGHTLY_NEXT_R2_BUCKET" --key "${NIGHTLY_NEXT_R2_PREFIX}${dmg}" --download-to "nightly-out/$dmg"
