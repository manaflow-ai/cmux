#!/usr/bin/env bash
# nightly.yml publish-nightly: "Assemble legacy nightly names". Moved out of the workflow to keep
# nightly.yml under GitHub's workflow file size limit; the step's env: still sets every input.
set -euo pipefail
cd nightly-out
ls -l
# RC builds universal + arm64 + x86_64 (decide.cjs); copy the universal DMG to
# the legacy un-suffixed name (`cmux-rc-macos.dmg`) and verify all feeds.
# Nightly and nightly-next stay arm64-only.
if [ "${NIGHTLY_TRACK:-}" = rc ]; then
  for variant in arm64 x86_64 universal; do
    [ -f "${CHANNEL_DMG_PREFIX}-${variant}.dmg" ] || { echo "missing ${CHANNEL_DMG_PREFIX}-${variant}.dmg" >&2; exit 1; }
  done
  cp -f "${CHANNEL_DMG_PREFIX}-universal.dmg" "${CHANNEL_DMG_PREFIX}.dmg"
  for feed in $NIGHTLY_FEEDS; do
    [ -f "$feed" ] || { echo "missing $feed" >&2; exit 1; }
  done
  exit 0
fi
[ -f "${CHANNEL_DMG_PREFIX}-arm64.dmg" ] || { echo "missing ${CHANNEL_DMG_PREFIX}-arm64.dmg" >&2; exit 1; }
[ -f appcast-arm64.xml ] || { echo "missing appcast-arm64.xml" >&2; exit 1; }
exit 0
