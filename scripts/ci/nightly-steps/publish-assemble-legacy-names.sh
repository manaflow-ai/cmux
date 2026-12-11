#!/usr/bin/env bash
# nightly.yml publish-nightly: "Assemble legacy nightly names". Moved out of the workflow to keep
# nightly.yml under GitHub's workflow file size limit; the step's env: still sets every input.
set -euo pipefail
cd nightly-out
ls -l
read -ra variants < <(printf '%s\n' "${NIGHTLY_PUBLISH_VARIANTS:-arm64}")
for variant in "${variants[@]}"; do
  [ -f "${CHANNEL_DMG_PREFIX}-${variant}.dmg" ] || { echo "missing ${CHANNEL_DMG_PREFIX}-${variant}.dmg" >&2; exit 1; }
done
if [[ " ${variants[*]} " == *" universal "* ]]; then
  cp -f "${CHANNEL_DMG_PREFIX}-universal.dmg" "${CHANNEL_DMG_PREFIX}.dmg"
fi
for feed in $NIGHTLY_FEEDS; do
  [ -f "$feed" ] || { echo "missing $feed" >&2; exit 1; }
done
exit 0
