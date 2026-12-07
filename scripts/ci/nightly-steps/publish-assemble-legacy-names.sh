#!/usr/bin/env bash
# nightly.yml publish-nightly: "Assemble legacy nightly names". Moved out of the workflow to keep
# nightly.yml under GitHub's workflow file size limit; the step's env: still sets every input.
set -euo pipefail
cd nightly-out
ls -l
# All nightly.yml tracks (nightly, nightly-next, rc) are arm64 only (decide.cjs):
# no Intel or universal names to assemble.
[ -f "${CHANNEL_DMG_PREFIX}-arm64.dmg" ] || { echo "missing ${CHANNEL_DMG_PREFIX}-arm64.dmg" >&2; exit 1; }
[ -f appcast-arm64.xml ] || { echo "missing appcast-arm64.xml" >&2; exit 1; }
exit 0
