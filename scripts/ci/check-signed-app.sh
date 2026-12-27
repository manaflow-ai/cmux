#!/usr/bin/env bash
# The checks scripts/sign-cmux-bundle.sh makes on the app it signed, made again
# on a signed app whichever signer produced it. verify-signed-nightly runs it,
# on a Mac, in a job without secrets: the browser host check runs the bundled
# host's `version`, as sign-cmux-bundle.sh does.
#
#   scripts/ci/check-signed-app.sh <app> <app-entitlements>
#
# The diff sidecar check (verify-diff-sidecar-artifact.sh) and codesign
# --verify --deep --strict of the app are steps of their own in that job.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

[[ $# -eq 2 ]] || { echo "usage: $0 <app> <app-entitlements>" >&2; exit 2; }
APP_PATH="$1" APP_ENTITLEMENTS="$2"
[[ -d "$APP_PATH/Contents" ]] || { echo "error: app bundle not found at $APP_PATH" >&2; exit 1; }
[[ -f "$APP_ENTITLEMENTS" ]] || { echo "error: app entitlements not found at $APP_ENTITLEMENTS" >&2; exit 1; }
work="$(mktemp -d "${TMPDIR:-/tmp}/cmux-signed-app-check.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# The cmux CLI is one Mach-O: bin/cmux-tui and bin/acpmux must stay links to it.
for alias in cmux-tui acpmux; do
  alias_path="$APP_PATH/Contents/Resources/bin/$alias"
  if [[ -e "$alias_path" || -L "$alias_path" ]] && [[ "$(readlink "$alias_path" || true)" != cmux ]]; then
    echo "error: bin/$alias is not a symlink to cmux" >&2
    exit 1
  fi
done

check_entitlements() {
  local signed_ent="$work/signed.entitlements"
  /usr/bin/codesign -d --entitlements :- "$APP_PATH" 2>/dev/null > "$signed_ent" || {
    echo "error: unable to read signed app entitlements" >&2
    return 1
  }
  # PlistBuddy reads the file itself (XML or binary): from a pipe it reads only the first 64 KB.
  local app_id
  app_id="$(/usr/libexec/PlistBuddy -c "Print :com.apple.application-identifier" "$APP_ENTITLEMENTS" 2>/dev/null || true)"
  if [[ -n "$app_id" ]] && ! grep -q "$app_id" "$signed_ent"; then
    echo "error: signed app missing application-identifier $app_id" >&2
    return 1
  fi
  # The WebAuthn browser entitlement, only when the channel requests it.
  if plutil -convert xml1 -o - "$APP_ENTITLEMENTS" 2>/dev/null \
    | grep -q "com.apple.developer.web-browser.public-key-credential"; then
    grep -q "com.apple.developer.web-browser.public-key-credential" "$signed_ent" || {
      echo "error: signed app missing web-browser entitlement" >&2
      return 1
    }
  fi
  local entitlement value
  for entitlement in \
    com.apple.security.personal-information.addressbook \
    com.apple.security.personal-information.calendars \
    com.apple.security.personal-information.location \
    com.apple.security.personal-information.photos-library; do
    # plist-exists: codesign -d wrote $signed_ent above or the script exited
    value="$(/usr/libexec/PlistBuddy -c "Print :$entitlement" "$signed_ent" 2>/dev/null || true)"
    if [[ "$value" != "true" ]]; then
      echo "error: signed app missing enabled $entitlement" >&2
      return 1
    fi
  done
  if grep -q "com.apple.developer.networking.networkextension" "$signed_ent"; then
    echo "error: signed app carries a NetworkExtension entitlement; cmux-next ships no Cloud tunnel system extension" >&2
    return 1
  fi
}

check_helpers() {
  # Helpers must NOT carry the main app's application-identifier.
  local hpids=() hlogs=() hidx=0 helper_dir helper
  for helper_dir in bin libexec; do
    for helper in "$APP_PATH/Contents/Resources/$helper_dir"/*; do
      [[ ! -L "$helper" ]] || continue
      [[ -f "$helper" && -x "$helper" ]] || continue
      hlogs+=("$work/helper-$hidx.log")
      (
        if /usr/bin/file -b "$helper" | grep -q 'Mach-O'; then
          # Read whole, then match: `codesign | grep -q` under pipefail misses a match when grep's exit SIGPIPEs codesign.
          if [[ "$(/usr/bin/codesign -d --entitlements :- "$helper" 2>&1 || true)" == *application-identifier* ]]; then
            echo "error: helper $(basename "$helper") unexpectedly carries application-identifier" >&2
            exit 1
          fi
        fi
      ) > "$work/helper-$hidx.log" 2>&1 &
      hpids+=("$!")
      hidx=$((hidx + 1))
    done
  done
  local i hrc=0
  for ((i = 0; i < hidx; i++)); do
    if ! wait "${hpids[$i]}"; then
      hrc=1
    fi
    [ -s "${hlogs[$i]}" ] && cat "${hlogs[$i]}" >&2
  done
  return "$hrc"
}

# Run the four independent read-only check groups concurrently with deterministic replay.
gpids=()
run_group() {
  local idx="$1"
  shift
  (
    local rc=0
    if ! "$@"; then
      rc=$?
    fi
    echo "$rc" > "$work/g-$idx.rc"
  ) > "$work/g-$idx.out" 2> "$work/g-$idx.err" &
  gpids+=("$!")
}
run_group 0 "$ROOT/scripts/cmux-next/check-bundled-browser-host.sh" "$APP_PATH" --hardened
run_group 1 "$ROOT/scripts/cmux-next/check-cef-helper-jit.sh" "$APP_PATH"
run_group 2 check_entitlements
run_group 3 check_helpers
for gp in ${gpids[@]+"${gpids[@]}"}; do
  wait "$gp" || true
done
gfailed=0
for idx in 0 1 2 3; do
  [ -s "$work/g-$idx.out" ] && cat "$work/g-$idx.out"
  [ -s "$work/g-$idx.err" ] && cat "$work/g-$idx.err" >&2
  if [[ "$(cat "$work/g-$idx.rc" 2>/dev/null || echo 1)" != 0 ]]; then
    gfailed=1
  fi
done
[[ "$gfailed" == 0 ]]
echo "==> entitlements, helpers, Chromium helpers and browser host: OK"

# The Screen Sharing helper ("<app> Helper.app", executable cmux-screen-sharing,
# plans/cmux-next/screen-sharing-helper.md): cmux copies it out of the app before it
# runs it, so a copy taken out of the app must keep its own stapled ticket.
check_screen_share_helper() {
  local share share_copy
  for share in "$APP_PATH/Contents/Library/"*" Helper.app"; do
    [[ -e "$share/Contents/MacOS/cmux-screen-sharing" ]] || continue
    /usr/bin/codesign --verify --strict --verbose=2 "$share"
    if [[ "$(/usr/bin/codesign -d --entitlements :- "$share" 2>&1 || true)" == *application-identifier* ]]; then
      echo "error: nested Screen Sharing helper unexpectedly carries application-identifier" >&2
      exit 1
    fi
    if [[ ! -f "$share/Contents/CodeResources" ]]; then
      echo "::notice title=Screen Sharing helper::no stapled ticket of its own in this copy of the app; the DMG ticket covers it"
      continue
    fi
    share_copy="$work/standalone/$(basename "$share")"
    mkdir -p "$work/standalone"
    /usr/bin/ditto "$share" "$share_copy"
    xcrun stapler validate "$share_copy"
    verify_stapled_ticket_covers_slices "$share_copy"
    /usr/bin/codesign --verify --strict --verbose=2 "$share_copy"
    assess_with_gatekeeper "$share_copy"
    echo "==> Screen Sharing helper: a copy out of the app keeps its own stapled ticket"
  done
}
# shellcheck source=lib/notarization-ticket.sh
source "$SCRIPT_DIR/lib/notarization-ticket.sh"
# shellcheck source=lib/gatekeeper-assessment.sh
source "$SCRIPT_DIR/lib/gatekeeper-assessment.sh"
check_screen_share_helper
# One Screen Recording holder whose bundle id and requirement stay the same between builds.
"$SCRIPT_DIR/check-screen-share-identity.sh" "$APP_PATH"

