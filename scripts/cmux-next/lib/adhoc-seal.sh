# shellcheck shell=bash
# Re-seal a copy of a signed cmux app ad hoc, so it runs after its Info.plist or its code changed. One procedure
# for every copy that must launch the same way: side-instance.sh make (its new identity, and its swapped binary with
# --swap) and swap-binary.sh seal (both arms of a launch A/B, the unchanged nightly included, so the arms differ only
# by the change).
#
#   cmux_adhoc_seal APP SIGNED ENTITLEMENTS_OUT
#
# APP is the copy; SIGNED is the signed app it came from (its entitlements are read there: a swapped executable
# carries none). The outer bundle is re-signed ad hoc, and so is every bare team-signed executable it ships outside
# Contents/MacOS and the frameworks (cmux_adhoc_seal_tools: the daemon in Contents/Resources/bin among them). Nested
# bundles (frameworks, helper apps) keep their own signatures. An ad hoc signature may carry only unrestricted
# entitlements: one that needs the team's provisioning profile (the Keychain group, application-identifier, any
# com.apple.developer key) gets the copy killed at launch, so those go, with the profile, and are written to
# ENTITLEMENTS_OUT. The copy then has no Keychain items of the original's group.
# Returns non-zero when the sealed copy does not verify.
cmux_adhoc_seal() {
  local app="$1" signed="$2" entitlements="$3"
  xattr -cr "$app" 2>/dev/null || true
  rm -f "$app/Contents/embedded.provisionprofile"
  cmux_adhoc_unrestricted_entitlements "$signed" >"$entitlements"
  # A framework a swap added (swap-binary.sh place) comes unsigned; the outer seal needs its nested code signed.
  local fw
  for fw in "$app/Contents/Frameworks"/*.framework; do
    [[ -d "$fw" ]] || continue
    codesign --verify "$fw" >/dev/null 2>&1 || codesign --force --sign - --timestamp=none "$fw" >&2
  done
  cmux_adhoc_seal_tools "$app" || return 1
  codesign --force --sign - --timestamp=none --entitlements "$entitlements" "$app" 2>&1 | grep -v 'replacing existing signature' >&2 || true
  codesign --verify --strict "$app"
}

# CODE's own entitlements, the unrestricted (com.apple.security.*) ones only, as a plist on stdout.
cmux_adhoc_unrestricted_entitlements() {
  codesign -d --entitlements :- "$1" 2>/dev/null | python3 -c '
import plistlib, sys
data = sys.stdin.buffer.read()
kept = {k: v for k, v in (plistlib.loads(data) if data.strip() else {}).items() if k.startswith("com.apple.security.")}
sys.stdout.buffer.write(plistlib.dumps(kept))'
}

# Re-signs ad hoc each bare executable of APP that still carries a Team ID (the bundled daemon `bin/cmux` and its
# tools). The app and the daemon it starts must agree on how the app proves itself (cmux-tui server/app_trust.rs):
# a team-signed daemon accepts only a caller with the team's signature, and an ad hoc app has none, so it offers
# the install key (FrontendInstallKeyStores.forApp) that only an unsigned daemon takes. With the daemon left
# team-signed no app connection was ever verified, the `credential` family never registered, and every Cloud list
# in the copy failed "needs the cmux Mac app connected" (Cloud MVP readback runs 46219856555 and 46221666526,
# cmux#66148). Code inside a nested bundle (.app, .framework, .appex, .xpc, .bundle) is left to its bundle's seal.
cmux_adhoc_seal_tools() {
  local app="$1" tool ent inner status=0
  while IFS= read -r -d '' tool; do
    inner="${tool#"$app/Contents/"}"
    case "$inner" in
      MacOS/*|Frameworks/*|*.app/*|*.framework/*|*.appex/*|*.xpc/*|*.bundle/*) continue ;;
    esac
    codesign -dv "$tool" 2>&1 | grep -q '^TeamIdentifier=[A-Z0-9]' || continue
    ent="$(mktemp "${TMPDIR:-/tmp}/cmux-adhoc-ent.XXXXXX")"
    cmux_adhoc_unrestricted_entitlements "$tool" >"$ent"
    codesign --force --sign - --timestamp=none --entitlements "$ent" "$tool" 2>&1 | grep -v 'replacing existing signature' >&2 || true
    rm -f "$ent"
    codesign --verify "$tool" >/dev/null 2>&1 || { echo "adhoc-seal: $tool does not verify after its ad hoc seal" >&2; status=1; }
  done < <(find "$app/Contents" -type f -perm -u+x -print0)
  return "$status"
}
