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
  /usr/bin/security cms -D -i "$APP_PATH/Contents/embedded.provisionprofile" > "$PROFILE_PLIST" 2>"$work/cms.err" || {
    echo "error: unable to decode embedded.provisionprofile: $(cat "$work/cms.err")" >&2
    exit 1
  }
  mkdir -p "$work/certs"
  /usr/bin/codesign -d --extract-certificates="$work/certs/cert" "$APP_PATH" 2>/dev/null || {
    echo "error: unable to extract signing certificates from $APP_PATH" >&2
    exit 1
  }
  if [[ ! -s "$work/certs/cert0" ]]; then
    echo "error: signed app has no embedded leaf certificate (ad-hoc signed?)" >&2
    exit 1
  fi
  python3 -I "$SCRIPT_DIR/check_profile_cert_match.py" \
    --profile-plist "$PROFILE_PLIST" --cert-der "$work/certs/cert0"
fi

# Helpers must NOT carry the main app's application-identifier or
# disable-library-validation, and only bin/cmux-cloud-v2-bridge may (and must)
# carry JIT entitlements (CMUX-2533).
for helper_dir in bin libexec; do
  for helper in "$APP_PATH/Contents/Resources/$helper_dir"/*; do
    [[ ! -L "$helper" ]] || continue
    [[ -f "$helper" && -x "$helper" ]] || continue
    /usr/bin/file -b "$helper" | grep -q 'Mach-O' || continue
    helper_rel="$helper_dir/$(basename "$helper")"
    helper_ent_xml="$(/usr/bin/codesign -d --entitlements :- "$helper" 2>/dev/null || true)"
    python3 -I - "$helper_rel" "$helper_ent_xml" <<'PY'
import plistlib, sys
rel, raw = sys.argv[1], sys.argv[2].strip()
ent = {}
if raw:
    start = raw.find("<?xml")
    if start < 0:
        start = raw.find("<plist")
    if start >= 0:
        ent = plistlib.loads(raw[start:].encode("utf-8"))
if any("application-identifier" in k for k in ent):
    sys.exit(f"error: helper {rel} unexpectedly carries application-identifier")
if ent.get("com.apple.security.cs.disable-library-validation"):
    sys.exit(f"error: helper {rel} unexpectedly carries disable-library-validation (CMUX-2533)")
jit_keys = ("com.apple.security.cs.allow-jit", "com.apple.security.cs.allow-unsigned-executable-memory")
if rel == "bin/cmux-cloud-v2-bridge":
    if not all(ent.get(k) is True for k in jit_keys):
        sys.exit(f"error: compiled bun bridge {rel} missing required JIT entitlements: {sorted(ent)}")
else:
    if any(ent.get(k) for k in jit_keys):
        sys.exit(f"error: native helper {rel} unexpectedly carries JIT/unsigned-memory entitlements (CMUX-2533)")
PY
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

