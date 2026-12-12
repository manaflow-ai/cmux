#!/usr/bin/env bash
# nightly.yml verify-final-dmg-nightly: "Verify final DMG artifact". Moved out of the workflow to keep
# nightly.yml under GitHub's workflow file size limit; the step's env: still sets every input.
set -euo pipefail
mkdir -p tested
: > "tested/tested-${NIGHTLY_VARIANT}.sha256"
release="final-dmg/${CHANNEL_DMG_PREFIX}-${NIGHTLY_VARIANT}.dmg"
[ -f "$release" ] || { echo "no final DMG for $NIGHTLY_VARIANT" >&2; exit 1; }
# CMUX_FINAL_DMG_KEEP_MOUNT=1 (verify-final-dmg-nightly): attach the DMG once here and leave it attached for the
# launch smoke, the acpmux soak and the size budget after this step (final-dmg-mount.sh; nightly-next-one attaches
# it in one-job.sh final-dmg-verify-start before this script runs).
here="$(cd "$(dirname "$0")" && pwd)"
if [ -z "${CMUX_FINAL_DMG_MOUNT:-}" ] && [ "${CMUX_FINAL_DMG_KEEP_MOUNT:-}" = 1 ]; then
  lines="$(bash "$here/final-dmg-mount.sh" attach "$release")"
  while IFS= read -r line; do
    export "${line?}"
    printf '%s\n' "$line" >> "${GITHUB_ENV:-/dev/null}"
  done < <(printf '%s\n' "$lines")
fi
# The shared mount is read by the workflow commit's verify-dmg-artifact.sh (a build checked out at an older commit
# has one that attaches the DMG again); the metadata and license checks stay the build's own.
verify="./scripts/ci/verify-dmg-artifact.sh"
if [ -n "${CMUX_FINAL_DMG_MOUNT:-}" ] && [ -f "$here/../verify-dmg-artifact.sh" ]; then
  verify="$here/../verify-dmg-artifact.sh"
  export CMUX_VERIFY_METADATA_TOOL="${CMUX_VERIFY_METADATA_TOOL:-$PWD/scripts/verify-app-bundle-channel-metadata.sh}"
  export CMUX_VERIFY_LICENSES_TOOL="${CMUX_VERIFY_LICENSES_TOOL:-$PWD/scripts/verify-app-bundle-licenses.sh}"
fi
# The DMG was signed and checked for the signing channel (cmux NEXT signs as next).
stapled_flag=(--require-stapled-app)
if [ -n "${STAPLED_APP_FALLBACK_ID:-}" ]; then
  stapled_flag=(--stapled-app-fallback "$STAPLED_APP_FALLBACK_ID")
elif [ "${CMUX_STAPLE_APP_IN_DMG:-true}" = false ]; then
  # One notary round: only the DMG carries a stapled ticket; Gatekeeper must still call the app notarized.
  stapled_flag=(--app-ticket-online)
fi
"$verify" "$release" "$SIGN_CHANNEL" "${stapled_flag[@]}" 3>"$RUNNER_TEMP/verified.line"
tested="$(awk '$1 == "verified" {print $2}' "$RUNNER_TEMP/verified.line")"
[ -n "$tested" ] || { echo "verify-dmg-artifact.sh reported no verified digest" >&2; exit 1; }
# The immutable DMG is a copy of the release DMG: require the same bytes.
for dmg in final-dmg/"${CHANNEL_DMG_PREFIX}"-*.dmg; do
  [ -f "$dmg" ] || continue
  actual="$(shasum -a 256 "$dmg" | awk '{print $1}')"
  [ "$actual" = "$tested" ] || { echo "$(basename "$dmg") differs from the DMG that was verified" >&2; exit 1; }
  printf '%s  %s\n' "$actual" "$(basename "$dmg")" >> "tested/tested-${NIGHTLY_VARIANT}.sha256"
done
cat "tested/tested-${NIGHTLY_VARIANT}.sha256"
