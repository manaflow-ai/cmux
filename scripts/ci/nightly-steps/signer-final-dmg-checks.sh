#!/usr/bin/env bash
# nightly.yml verify-final-dmg-nightly: "Apple's checks of a pool-signed DMG
# and the app in it". The DMG signer-dmg signed and notarized: its signature,
# Gatekeeper's notarized source, Apple's checks of the app inside
# (signer-apple-checks.sh: stapler, spctl and syspolicy_check), and the appcast's Sparkle signature against the pinned
# key. "Verify final DMG artifact" has already checked the staples and the bytes.
set -euo pipefail
: "${CHANNEL_DMG_PREFIX:?}" "${NIGHTLY_VARIANT:?}" "${CHANNEL_APP_NAME:?}" "${NIGHTLY_BUILD:?}" "${NIGHTLY_NEXT_SPARKLE_PUBLIC_KEY:?}"
dmg="final-dmg/${CHANNEL_DMG_PREFIX}-${NIGHTLY_VARIANT}.dmg"
immutable="final-dmg/${CHANNEL_DMG_PREFIX}-${NIGHTLY_VARIANT}-${NIGHTLY_BUILD}.dmg"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/final-dmg-checks.XXXXXX")"
mnt=""
cleanup() {
  if [[ -n "$mnt" ]]; then
    hdiutil detach "$mnt" >/dev/null 2>&1 || hdiutil detach -force "$mnt" >/dev/null 2>&1 || true
    rmdir "$mnt" >/dev/null 2>&1 || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

run_stage() {
  local idx="$1"
  shift
  (
    local rc=0
    if ! "$@"; then
      rc=$?
    fi
    echo "$rc" > "$work/$idx.rc"
  ) > "$work/$idx.log" 2>&1 &
  pids+=("$!")
}

check_dmg_spctl() {
  spctl -a -vv -t open --context context:primary-signature "$dmg" 2>&1 | tee "$RUNNER_TEMP/spctl-dmg.txt"
  grep -qx 'source=Notarized Developer ID' "$RUNNER_TEMP/spctl-dmg.txt"
}

check_appcast() {
  python3 -I scripts/ci/release-signer/verify_appcast_item.py "final-dmg/appcast-${NIGHTLY_VARIANT}.xml" \
    "$immutable" "$NIGHTLY_NEXT_SPARKLE_PUBLIC_KEY" "$NIGHTLY_BUILD" > "$work/appcast.summary"
  cat "$work/appcast.summary"
}

# Reuse the job's shared DMG mount (final-dmg-mount.sh) when already attached by verify-final-dmg.sh.
app_path=""
if [[ -n "${CMUX_FINAL_DMG_MOUNT:-}" && -f "$here/final-dmg-mount.sh" ]]; then
  app_path="$(bash "$here/final-dmg-mount.sh" app "$dmg" 2>/dev/null || true)"
fi
if [[ -z "$app_path" ]]; then
  mnt="$(mktemp -d)"
  hdiutil attach "$dmg" -nobrowse -readonly -mountpoint "$mnt" >/dev/null
  app_path="$mnt/$CHANNEL_APP_NAME.app"
fi

pids=()
run_stage 0 /usr/bin/codesign --verify --verbose=2 "$dmg"
run_stage 1 check_dmg_spctl
run_stage 2 check_appcast
run_stage 3 bash "$here/signer-apple-checks.sh" "$app_path"

for p in ${pids[@]+"${pids[@]}"}; do
  wait "$p" || true
done

failed=0
for idx in 0 1 2 3; do
  [ -f "$work/$idx.log" ] && cat "$work/$idx.log"
  rc="$(cat "$work/$idx.rc" 2>/dev/null || echo 1)"
  if [[ "$rc" != 0 ]]; then
    failed=1
  fi
done
if [[ -f "$work/appcast.summary" ]]; then
  cat "$work/appcast.summary" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
fi
[[ "$failed" == 0 ]]
