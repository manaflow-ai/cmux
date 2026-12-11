#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job nightly-next-one).
set -e
set -euo pipefail
floor="$(python3 scripts/ci/appcast_minimum_system_version.py floor "$CHANNEL_APP_PATH")"
tested="$(awk -v n="$NIGHTLY_DMG_IMMUTABLE" '$2 == n {print $1; exit}' "tested/tested-${NIGHTLY_VARIANT:-arm64}.sha256" 2>/dev/null || true)"
{
  echo "dmg_sha256=$tested"
  echo "build=$NIGHTLY_BUILD"
  echo "dmg=$NIGHTLY_DMG_IMMUTABLE"
  echo "dmg_release=$NIGHTLY_DMG_RELEASE"
  echo "appcast=$NIGHTLY_APPCAST"
  echo "min_system=$floor"
} | tee -a "$GITHUB_OUTPUT"
