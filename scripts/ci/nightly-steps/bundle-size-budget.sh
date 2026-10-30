#!/usr/bin/env bash
# nightly.yml verify-final-dmg-nightly: "Bundle size budget". Moved out of the workflow to keep
# nightly.yml under GitHub's workflow file size limit; the step's env: still sets every input.
# The working directory is the build checkout: the test, bundle-size.py and its budget are the
# build tree's. Env: CHANNEL_DMG_PREFIX, NIGHTLY_VARIANT, BUDGET_VARIANT.
set -euo pipefail
# The Linux checks job skips this macOS-only test of the release strip.
/bin/bash tests/test_strip_release_bundle_atom_info.sh
release="final-dmg/${CHANNEL_DMG_PREFIX}-${NIGHTLY_VARIANT}.dmg"
mnt="$RUNNER_TEMP/bundle-size-mnt"
mkdir -p "$mnt"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$release" >/dev/null
trap 'hdiutil detach "$mnt" -force >/dev/null 2>&1 || true' EXIT
app="$(find "$mnt" -maxdepth 1 -name '*.app' -print -quit)"
{
  echo '### Bundle size'
  echo '```'
  python3 -I scripts/cmux-next/bundle-size.py report "$app" --dmg "$release"
  echo '```'
} >> "$GITHUB_STEP_SUMMARY"
python3 -I scripts/cmux-next/bundle-size.py check "$app" --dmg "$release" \
  --budget scripts/cmux-next/bundle-size-budget.json --variant "$BUDGET_VARIANT"
