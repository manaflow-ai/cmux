#!/usr/bin/env bash
# Release signing gives the Screen Sharing helper ("<app> Helper.app" in Contents/Library, executable
# cmux-screen-sharing) its own entitlements, scripts/cmux-next/screen-sharing-helper.entitlements. Signed with
# none, the hardened runtime refuses Camera, so a plugged-in iPhone's live screen (an AVFoundation capture
# device the helper opens) never shows on NIGHTLY or Release, while an ad hoc dev build, which has no
# runtime to refuse it, works. Every signer of the helper passes the file: sign-cmux-bundle.sh step 2, the
# team-signed helper job (cmux-tui-team-signed.yml) and the release signer (test_release_signer_sign_app.py).
#
# Runs anywhere: codesign, the signing keychain and the server helper's stamp (PlistBuddy) are faked. The run
# stops at the real codesign's --verify of the fake bundle (or its absence on Linux); only the signing calls before it are read.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
ENTITLEMENTS="$ROOT/scripts/cmux-next/screen-sharing-helper.entitlements"

fail() {
  echo "FAIL: $1" >&2
  [[ -f "$TMP_DIR/err" ]] && sed -n '1,60p' "$TMP_DIR/err" >&2
  exit 1
}

TOOLS="$TMP_DIR/tools"
mkdir -p "$TOOLS"
cat > "$TOOLS/codesign" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CODESIGN_LOG"
EOF
cat > "$TOOLS/ok" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$TOOLS"/*

APP="$TMP_DIR/cmux NIGHTLY.app"
HELPER="$APP/Contents/Library/cmux NIGHTLY Helper.app"
mkdir -p "$APP/Contents/MacOS" "$HELPER/Contents/MacOS"
printf 'MACHO\n' > "$APP/Contents/MacOS/cmux"
printf 'MACHO\n' > "$HELPER/Contents/MacOS/cmux-screen-sharing"
chmod +x "$APP/Contents/MacOS/cmux" "$HELPER/Contents/MacOS/cmux-screen-sharing"
python3 -I - "$APP/Contents/Info.plist" <<'PY'
import plistlib, sys
plistlib.dump({"CFBundleExecutable": "cmux", "CFBundleIdentifier": "com.cmuxterm.app.nightly",
               "CFBundleName": "cmux NIGHTLY", "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1",
               "LSMinimumSystemVersion": "14.0"}, open(sys.argv[1], "wb"))
PY
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
  '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
  '<plist version="1.0"><dict/></plist>' > "$TMP_DIR/helper.entitlements"

CODESIGN_LOG="$TMP_DIR/codesign.log" CMUX_CODESIGN_TOOL="$TOOLS/codesign" \
  CMUX_SIGNING_KEYCHAIN_TOOL="$TOOLS/ok" CMUX_BUNDLE_SERVER_HELPER_TOOL="$TOOLS/ok" \
  CMUX_HELPER_ENTITLEMENTS="$TMP_DIR/helper.entitlements" \
  CMUX_TIMESTAMP=none CMUX_CODESIGN_TIMESTAMP_URL=none CMUX_CODESIGN_JOBS=1 \
  "$ROOT/scripts/sign-cmux-bundle.sh" "$APP" "$ROOT/cmux.nightly.entitlements" "Developer ID Application: Test" \
  >"$TMP_DIR/out" 2>"$TMP_DIR/err" || true

[[ -f "$TMP_DIR/codesign.log" ]] || fail "sign-cmux-bundle.sh signed nothing"
helper_sign="$(grep -F -- "$HELPER" "$TMP_DIR/codesign.log" | grep -F -- "--sign" || true)"
[[ -n "$helper_sign" ]] || fail "sign-cmux-bundle.sh did not sign the Screen Sharing helper: $(cat "$TMP_DIR/codesign.log")"
[[ "$(printf '%s\n' "$helper_sign" | wc -l | tr -d ' ')" == 1 ]] || fail "the helper was signed more than once: $helper_sign"
[[ "$helper_sign" == *"--options runtime"* ]] || fail "the helper was signed without the hardened runtime: $helper_sign"
[[ "$helper_sign" == *"--entitlements $ENTITLEMENTS $HELPER" ]] \
  || fail "the helper was not signed with screen-sharing-helper.entitlements: $helper_sign"

# The file grants the camera; the helper's other grants (Screen Recording, Accessibility, Bluetooth) need none.
python3 -I - "$ENTITLEMENTS" <<'PY' || fail "screen-sharing-helper.entitlements does not grant the camera"
import plistlib, sys
sys.exit(0 if plistlib.load(open(sys.argv[1], "rb")).get("com.apple.security.device.camera") is True else 1)
PY

# The team-signed helper (what `cmux app try` swaps into a NIGHTLY) is signed as step 2 signs it.
grep -Eq -- '--entitlements scripts/cmux-next/screen-sharing-helper\.entitlements "\$helper"' \
  "$ROOT/.github/workflows/cmux-tui-team-signed.yml" \
  || fail "cmux-tui-team-signed.yml signs the helper without screen-sharing-helper.entitlements"

echo "PASS: release signing gives the Screen Sharing helper its entitlements"
