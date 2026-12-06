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

# The browser host, when the bundle carries one: Developer ID, hardened runtime.
"$ROOT/scripts/cmux-next/check-bundled-browser-host.sh" "$APP_PATH" --hardened
# The Chromium helpers that start pages, extensions and the GPU process can JIT.
"$ROOT/scripts/cmux-next/check-cef-helper-jit.sh" "$APP_PATH"

SIGNED_ENTITLEMENTS="$work/signed.entitlements"
/usr/bin/codesign -d --entitlements :- "$APP_PATH" 2>/dev/null > "$SIGNED_ENTITLEMENTS" || {
  echo "error: unable to read signed app entitlements" >&2
  exit 1
}
# PlistBuddy reads the file itself (XML or binary): from a pipe it reads only the first 64 KB.
APP_ID="$(/usr/libexec/PlistBuddy -c "Print :com.apple.application-identifier" "$APP_ENTITLEMENTS" 2>/dev/null || true)"
if [[ -n "$APP_ID" ]] && ! grep -q "$APP_ID" "$SIGNED_ENTITLEMENTS"; then
  echo "error: signed app missing application-identifier $APP_ID" >&2
  exit 1
fi
# The WebAuthn browser entitlement, only when the channel requests it.
if plutil -convert xml1 -o - "$APP_ENTITLEMENTS" 2>/dev/null \
  | grep -q "com.apple.developer.web-browser.public-key-credential"; then
  grep -q "com.apple.developer.web-browser.public-key-credential" "$SIGNED_ENTITLEMENTS" || {
    echo "error: signed app missing web-browser entitlement" >&2
    exit 1
  }
fi
for entitlement in \
  com.apple.security.personal-information.addressbook \
  com.apple.security.personal-information.calendars \
  com.apple.security.personal-information.location \
  com.apple.security.personal-information.photos-library; do
  # plist-exists: codesign -d wrote $SIGNED_ENTITLEMENTS above or the script exited
  value="$(/usr/libexec/PlistBuddy -c "Print :$entitlement" "$SIGNED_ENTITLEMENTS" 2>/dev/null || true)"
  if [[ "$value" != "true" ]]; then
    echo "error: signed app missing enabled $entitlement" >&2
    exit 1
  fi
done
if grep -q "com.apple.developer.networking.networkextension" "$SIGNED_ENTITLEMENTS"; then
  echo "error: signed app carries a NetworkExtension entitlement; cmux-next ships no Cloud tunnel system extension" >&2
  exit 1
fi

# Passkeys K5 (CMUX-2535): if the app embeds a provisioning profile, verify the
# app's leaf signing certificate matches one of its DeveloperCertificates.
if [[ -f "$APP_PATH/Contents/embedded.provisionprofile" ]]; then
  PROFILE_PLIST="$work/embedded-profile.plist"
  /usr/bin/security cms -D -i "$APP_PATH/Contents/embedded.provisionprofile" > "$PROFILE_PLIST"
  mkdir -p "$work/certs"
  /usr/bin/codesign -d --extract-certificates="$work/certs/cert" "$APP_PATH" 2>/dev/null || {
    echo "error: unable to extract signing certificates from $APP_PATH" >&2
    exit 1
  }
  python3 -I "$SCRIPT_DIR/check_profile_cert_match.py" \
    --profile-plist "$PROFILE_PLIST" --cert-der "$work/certs/cert0"
fi

# Helpers must NOT carry the main app's application-identifier or
# disable-library-validation, and only the compiled bun bridge may carry JIT
# entitlements (CMUX-2533).
for helper_dir in bin libexec; do
  for helper in "$APP_PATH/Contents/Resources/$helper_dir"/*; do
    [[ ! -L "$helper" ]] || continue
    [[ -f "$helper" && -x "$helper" ]] || continue
    /usr/bin/file -b "$helper" | grep -q 'Mach-O' || continue
    # Read whole, then match: `codesign | grep -q` under pipefail misses a match when grep's exit SIGPIPEs codesign.
    helper_ent="$(/usr/bin/codesign -d --entitlements :- "$helper" 2>&1 || true)"
    helper_name="$(basename "$helper")"
    if [[ "$helper_ent" == *application-identifier* ]]; then
      echo "error: helper $helper_name unexpectedly carries application-identifier" >&2
      exit 1
    fi
    if [[ "$helper_ent" == *com.apple.security.cs.disable-library-validation* ]]; then
      echo "error: helper $helper_name unexpectedly carries disable-library-validation (CMUX-2533)" >&2
      exit 1
    fi
    if [[ "$helper_name" != "cmux-cloud-v2-bridge" ]]; then
      if [[ "$helper_ent" == *com.apple.security.cs.allow-jit* || "$helper_ent" == *com.apple.security.cs.allow-unsigned-executable-memory* ]]; then
        echo "error: native helper $helper_name unexpectedly carries JIT/unsigned-memory entitlements (CMUX-2533)" >&2
        exit 1
      fi
    fi
  done
done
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

