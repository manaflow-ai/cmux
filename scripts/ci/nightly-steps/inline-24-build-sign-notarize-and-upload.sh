#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job nightly-next-pkg).
set -e
s=scripts/ci/nightly-steps/next-pkg.sh
[ -f "$s" ] || { echo "next-pkg: the build ref predates $s; no package"; exit 0; }
bash "$s" "nightly-pkg/input/${CHANNEL_DMG_PREFIX}-${NIGHTLY_VARIANT}-${NIGHTLY_BUILD}.dmg" nightly-pkg/output

