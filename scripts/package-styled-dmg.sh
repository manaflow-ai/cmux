#!/usr/bin/env bash
# Package a styled macOS drag-to-Applications DMG using the HiDPI cmux pane background
# in design/dmg/cmux-dmg-bg.tiff (660x420 @1x / 1320x840 @2x, concentric r14/r8 tabs,
# Drag Arc, cmux at (165, 214), Applications at (495, 214)).
#
# Usage:
#   scripts/package-styled-dmg.sh <path-to-.app> <output.dmg> [volume-name]
#
# The image mounts at its own folder with -nobrowse, so it never appears as a removable volume. The Finder icon
# layout (window bounds, icon positions, background picture) is an Apple event to Finder, which asks "wants access
# to control Finder" on a machine nobody watches: it runs only with CMUX_DMG_FINDER_LAYOUT=1, from a logged-in
# session that can answer it. Without it the image still carries the background, the app and the Applications link.
set -euo pipefail

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
  echo "Usage: $0 <path-to-.app> <output.dmg> [volume-name]" >&2
  exit 2
fi

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
APP_PATH="$1"
OUT_DMG="$2"
APP_BASENAME="$(basename "$APP_PATH")"
VOL_NAME="${3:-${APP_BASENAME%.app}}"
BG_TIFF="${CMUX_DMG_BG_TIFF:-$ROOT_DIR/design/dmg/cmux-dmg-bg.tiff}"

if [ ! -d "$APP_PATH" ]; then
  echo "App bundle not found: $APP_PATH" >&2
  exit 1
fi
if [ ! -f "$BG_TIFF" ]; then
  echo "DMG background TIFF not found: $BG_TIFF" >&2
  exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cmux-styled-dmg.XXXXXX")"
STAGE_DIR="$WORK_DIR/stage"
RW_DMG="$WORK_DIR/rw.dmg"
MNT="$WORK_DIR/mnt"
DEV=""

cleanup() {
  if [ -n "$DEV" ]; then
    hdiutil detach "$DEV" -force >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

mkdir -p "$STAGE_DIR/.background"
cp "$BG_TIFF" "$STAGE_DIR/.background/background.tiff"
ditto "$APP_PATH" "$STAGE_DIR/$APP_BASENAME"
ln -s /Applications "$STAGE_DIR/Applications"
chflags hidden "$STAGE_DIR/.background"
SetFile -a E "$STAGE_DIR/$APP_BASENAME" 2>/dev/null || true

APP_MB="$(du -sm "$STAGE_DIR" | awk '{print $1}')"
SIZE_MB="$((APP_MB + 48))"

hdiutil create \
  -srcfolder "$STAGE_DIR" \
  -volname "$VOL_NAME" \
  -fs HFS+ \
  -fsargs "-c c=64,a=16,e=16" \
  -format UDRW \
  -size "${SIZE_MB}m" \
  "$RW_DMG" >/dev/null

mkdir -p "$MNT"
DEV="$(hdiutil attach -readwrite -noverify -noautoopen -nobrowse -mountpoint "$MNT" "$RW_DMG" | awk 'NR == 1 {print $1}')"

if [[ "${CMUX_DMG_FINDER_LAYOUT:-0}" == 1 ]]; then
osascript <<APPLESCRIPT
tell application "Finder"
  tell folder (POSIX file "$MNT" as alias)
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {240, 150, 900, 620}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 128
    set text size of viewOptions to 13
    set label position of viewOptions to bottom
    set background picture of viewOptions to file ".background:background.tiff"
    set position of item "$APP_BASENAME" of container window to {165, 214}
    set position of item "Applications" of container window to {495, 214}
    update without registering applications
    delay 2
    close
    open
    delay 1
    close
  end tell
end tell
APPLESCRIPT
else
  echo "package-styled-dmg: no Finder icon layout (set CMUX_DMG_FINDER_LAYOUT=1 from a session that can answer Finder's prompt)" >&2
fi

sync
hdiutil detach "$DEV" >/dev/null
DEV=""

mkdir -p "$(dirname "$OUT_DMG")"
rm -f "$OUT_DMG"
hdiutil convert "$RW_DMG" -quiet -format ULMO -ov -o "$OUT_DMG"
