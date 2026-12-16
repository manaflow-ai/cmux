#!/usr/bin/env bash
# nightly.yml publish-nightly: "Publish the nightly-next download to R2". Moved out of the workflow to keep
# nightly.yml under GitHub's workflow file size limit; the step's env: still sets every input.
set -euo pipefail
# The job's one thin variant: arm64, or x86_64 for the Intel NIGHTLY NEXT.
variant="${NIGHTLY_VARIANT:-arm64}"
dmg="${CHANNEL_DMG_PREFIX}-${variant}-${NIGHTLY_BUILD}.dmg"
r2="$PUBLISH_TOOLING/ci/publish-nightly-next-r2.py"
# The DMG's EdDSA signature beside it, so the app can check a build the feed no longer lists
# before it installs it (What's New and Settings' Install this version, `cmux nightly install`).
feeds=()
for feed in $NIGHTLY_FEEDS; do feeds+=(--feed "nightly-out/$feed"); done
python3 "$r2" signature "${feeds[@]}" --name "$dmg" \
  --archive "nightly-out/$dmg" \
  --out "nightly-out/$dmg.signature.json"
# This build's deltas are optional. The batch keeps a delta only after its upload verifies.
batch_args=("${feeds[@]}" --dmg "nightly-out/$dmg" --signature "nightly-out/$dmg.signature.json")
for delta in nightly-out/"${CHANNEL_DMG_PREFIX}"-"${variant}"-"${NIGHTLY_BUILD}"-*.delta; do
  if [ -f "$delta" ]; then batch_args+=(--delta "$delta"); fi
done
python3 "$r2" download-batch "${batch_args[@]}"
