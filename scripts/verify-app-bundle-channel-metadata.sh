#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
usage: verify-app-bundle-channel-metadata.sh <app-path> <stable|nightly|next|next-stable|rc>

Verifies the built app bundle metadata that LaunchServices and Sparkle use for
system prompts. This intentionally checks the final bundle artifact, not the
checked-in plist template.
EOF
}

if [[ $# -ne 2 ]]; then
  usage >&2
  exit 2
fi

APP_PATH="$1"
CHANNEL="$2"
INFO_PLIST="$APP_PATH/Contents/Info.plist"

if [[ ! -d "$APP_PATH/Contents" ]]; then
  echo "error: app bundle not found at $APP_PATH" >&2
  exit 1
fi

if [[ ! -f "$INFO_PLIST" ]]; then
  echo "error: Info.plist not found at $INFO_PLIST" >&2
  exit 1
fi

case "$CHANNEL" in
  stable)
    EXPECTED_NAME="cmux"
    EXPECTED_BUNDLE_ID="com.cmuxterm.app"
    EXPECTED_ICON_NAME="AppIcon"
    ;;
  nightly)
    EXPECTED_NAME="cmux NIGHTLY"
    EXPECTED_BUNDLE_ID="com.cmuxterm.app.nightly"
    EXPECTED_ICON_NAME="AppIcon-Nightly"
    ;;
  next)
    EXPECTED_NAME="cmux NEXT"
    EXPECTED_BUNDLE_ID="com.cmuxterm.app.nightly.cmux-next"
    EXPECTED_ICON_NAME="AppIcon-Nightly"
    ;;
  next-stable)
    # cmux NEXT Stable (scripts/ci/stable-next-identity.sh): the nightly's bits, the regular icon.
    EXPECTED_NAME="cmux NEXT Stable"
    EXPECTED_BUNDLE_ID="com.cmuxterm.app.nightly.cmux-next-stable"
    EXPECTED_ICON_NAME="AppIcon"
    ;;
  rc)
    EXPECTED_NAME="cmux RC"
    EXPECTED_BUNDLE_ID="com.cmuxterm.app.rc"
    EXPECTED_ICON_NAME="AppIcon-RC"
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac

# Verify all 6 Info.plist channel metadata fields in one python3 -I (plistlib)
# pass instead of 6 sequential /usr/libexec/PlistBuddy forks.
python3 -I - "$INFO_PLIST" "$EXPECTED_NAME" "$EXPECTED_BUNDLE_ID" "$EXPECTED_ICON_NAME" <<'PY'
import plistlib
import sys

plist_path, expected_name, expected_bundle_id, expected_icon_name = sys.argv[1:5]
try:
    with open(plist_path, "rb") as f:
        data = plistlib.load(f)
except Exception:
    data = {}
if not isinstance(data, dict):
    data = {}

checks = (
    ("CFBundleName", expected_name),
    ("CFBundleDisplayName", expected_name),
    ("CFBundleIdentifier", expected_bundle_id),
    ("CrProductDirName", f"{expected_bundle_id}/Chromium"),
    ("CFBundleIconFile", expected_icon_name),
    ("CFBundleIconName", expected_icon_name),
)
for key, expected in checks:
    val = data.get(key)
    actual = "" if val is None else str(val)
    if actual != expected:
        shown = actual if actual else "<missing>"
        print(f"error: {key} expected '{expected}', found '{shown}'", file=sys.stderr)
        sys.exit(1)
PY

ICON_PATH="$APP_PATH/Contents/Resources/${EXPECTED_ICON_NAME}.icns"
if [[ ! -s "$ICON_PATH" ]]; then
  echo "error: expected icon file missing or empty at $ICON_PATH" >&2
  exit 1
fi

CUSTOM_ICON_PATH="$APP_PATH/Icon"$'\r'
if [[ -e "$CUSTOM_ICON_PATH" ]]; then
  echo "error: app bundle contains Finder custom icon file: $CUSTOM_ICON_PATH" >&2
  exit 1
fi

if xattr -p com.apple.FinderInfo "$APP_PATH" >/dev/null 2>&1; then
  echo "error: app bundle has com.apple.FinderInfo; packaged apps must use Info.plist icon metadata" >&2
  exit 1
fi

if [[ -d "$APP_PATH/Contents/_CodeSignature" ]]; then
  codesign --verify --deep --strict --verbose=2 "$APP_PATH"
fi

echo "verified $CHANNEL app bundle metadata: $APP_PATH"
