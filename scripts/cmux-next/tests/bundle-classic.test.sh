#!/usr/bin/env bash
# bundle-classic.sh: cmux Classic as an app of its own inside cmux NEXT.
#
# Anywhere: it embeds the release Settings' Switch to cmux Classic installs (ClassicRelease.swift), never another
# image, and gives each channel's Classic an id that Classic treats as its own (an id it does not know shares
# stable's control socket and updates itself).
# On a Mac: a stand-in Classic is stamped and signed; what is left claims no link, file type, Service or feed that
# the app beside it also claims, and its seal holds.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
SCRIPT="$ROOT/scripts/cmux-next/bundle-classic.sh"
RELEASE="$ROOT/Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/ClassicRelease.swift"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { printf 'FAIL: %s\n%s\n' "$1" "${2:-}" >&2; exit 1; }

# 1. The same release as the switch.
for key in TAG BUILD SHA256_ARM64 SHA256_X86_64; do
  value="$(sed -n "s/^$key=//p" "$SCRIPT")"
  [[ -n "$value" ]] || fail "$key is not in $SCRIPT"
  grep -qF "\"$value\"" "$RELEASE" || fail "$key=$value is not ClassicRelease.swift's"
done

# 2. The id beside each app.
expect_id() {
  local got
  got="$("$SCRIPT" --id-for "$1")"
  [[ "$got" == "$2" ]] || fail "the Classic beside $1" "$got, not $2"
}
expect_id com.cmuxterm.app com.cmuxterm.app.staging.classic
expect_id com.cmuxterm.app.nightly com.cmuxterm.app.staging.classic-nightly
expect_id com.cmuxterm.app.debug.my.tag com.cmuxterm.app.debug.my.tag.classic
if "$SCRIPT" --id-for com.example.other >/dev/null 2>&1; then fail "an app that is not cmux got a Classic id"; fi

if [[ "$(uname -s)" != Darwin ]]; then
  echo "bundle-classic.test: PASS (the signing half needs a Mac)"
  exit 0
fi

# 3. A stand-in app and Classic, stamped and signed.
host="$TMP/cmux.app" classic="$TMP/cmux.app/Contents/Library/cmux Classic.app"
mkdir -p "$host/Contents/MacOS" "$classic/Contents/MacOS" "$classic/Contents/Resources/bin" \
  "$classic/Contents/Library/SystemExtensions/tunnel.systemextension"
/usr/bin/lipo /usr/bin/true -thin x86_64 -output "$host/Contents/MacOS/cmux"
cp /usr/bin/true "$classic/Contents/MacOS/cmux"
cp /usr/bin/true "$classic/Contents/Resources/bin/cmux"
python3 -I - "$host/Contents/Info.plist" "$classic/Contents/Info.plist" <<'PY'
import plistlib, sys
base = {"CFBundleIdentifier": "com.cmuxterm.app", "CFBundleExecutable": "cmux", "CFBundleName": "cmux", "CFBundlePackageType": "APPL"}
plistlib.dump(base, open(sys.argv[1], "wb"))
plistlib.dump(base | {
    "SUFeedURL": "https://example.com/appcast.xml", "SUEnableAutomaticChecks": True, "NSServices": [{}],
    "CFBundleURLTypes": [{"CFBundleURLSchemes": ["cmux"]}], "CFBundleDocumentTypes": [{}],
}, open(sys.argv[2], "wb"))
PY
log="$("$SCRIPT" --sign "$host" --identity - 2>&1)" || fail "signing the stand-in" "$log"
python3 -I - "$classic/Contents/Info.plist" <<'PY' || fail "the stamped Info.plist"
import plistlib, sys
info = plistlib.load(open(sys.argv[1], "rb"))
assert info["CFBundleIdentifier"] == "com.cmuxterm.app.staging.classic", info
assert info["CMUXClassicHostBundleIdentifier"] == "com.cmuxterm.app", info
assert info["CFBundleName"] == "cmux Classic" and info["SUEnableAutomaticChecks"] is False, info
shared = {"SUFeedURL", "CFBundleURLTypes", "CFBundleDocumentTypes", "NSServices"} & set(info)
assert not shared, shared
PY
[[ ! -e "$classic/Contents/Library/SystemExtensions" ]] || fail "the tunnel extension is still there"
/usr/bin/codesign --verify --deep --strict "$classic" || fail "the stand-in's seal is broken"

# 4. An image that is not the pinned release is never opened.
echo "not Classic" > "$TMP/other.dmg"
if log="$(CMUX_NEXT_CLASSIC_DMG="$TMP/other.dmg" "$SCRIPT" --app "$host" 2>&1)"; then fail "another image was embedded" "$log"; fi
[[ "$log" == *"SHA-256 differs"* ]] || fail "the refusal does not name the digest" "$log"
echo "bundle-classic.test: PASS"
