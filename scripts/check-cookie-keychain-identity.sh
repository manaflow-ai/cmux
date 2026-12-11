#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Browser cookies and saved passwords in a signed cmux NEXT app survive Sparkle updates only when
# every build of a channel keeps:
#   1. CrProductDirName == "<CFBundleIdentifier>/Chromium" so Chromium 159+'s
#      GetDefaultUserDataDirectory() matches CEFProfileStorage (<Application Support>/<id>/Chromium)
#      and keeps the "v10" Safe Storage key instead of flipping to "v11" and purging cookies.
#   2. A stable Developer ID designated requirement naming CFBundleIdentifier and the channel's
#      TeamIdentifier, with NO cdhash (a cdhash requirement breaks the macOS login Keychain ACL for
#      "cmux Safe Storage" on every update).
#   3. "<TeamIdentifier>.<CFBundleIdentifier>" in keychain-access-groups whenever the signed app
#      carries that entitlement (DBSC unexportable keys / Keychain group continuity across updates).
#
# Usage:
#   scripts/check-cookie-keychain-identity.sh <signed app>
#
# CMUX_PLISTBUDDY and CMUX_CODESIGN_TOOL stand in for the macOS tools in
# scripts/cmux-next/tests/check-cookie-keychain-identity.test.sh, which runs on Linux and macOS.
set -euo pipefail

[[ $# -eq 1 ]] || { echo "usage: $0 <signed app>" >&2; exit 2; }
APP_PATH="$1"
PLISTBUDDY="${CMUX_PLISTBUDDY:-/usr/libexec/PlistBuddy}"
CODESIGN="${CMUX_CODESIGN_TOOL:-/usr/bin/codesign}"
SHIPPED_TEAM=7WLXT3NR37

is_shipped_channel() {
  case "$1" in
    com.cmuxterm.app|com.cmuxterm.app.rc|com.cmuxterm.app.nightly|com.cmuxterm.app.nightly.cmux-next|com.cmuxterm.app.nightly.cmux-next-stable)
      return 0 ;;
    *)
      return 1 ;;
  esac
}

fail() { echo "error: $*" >&2; exit 1; }

INFO_PLIST="$APP_PATH/Contents/Info.plist"
[[ -f "$INFO_PLIST" ]] || fail "no Info.plist in $APP_PATH"

app_id="$("$PLISTBUDDY" -c "Print :CFBundleIdentifier" "$INFO_PLIST" 2>/dev/null || true)"
[[ -n "$app_id" ]] || fail "$APP_PATH has no CFBundleIdentifier"

product_dir="$("$PLISTBUDDY" -c "Print :CrProductDirName" "$INFO_PLIST" 2>/dev/null || true)"
expected_dir="${app_id}/Chromium"
[[ "$product_dir" == "$expected_dir" ]] \
  || fail "$APP_PATH CrProductDirName is '${product_dir:-<missing>}', expected '$expected_dir' (Chromium 159+ would flip Safe Storage key tags and purge cookies across updates)"

TEAM="$("$CODESIGN" -dv "$APP_PATH" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
[[ -n "$TEAM" && "$TEAM" != "not set" ]] || fail "$APP_PATH has no TeamIdentifier: not Developer ID signed"
if is_shipped_channel "$app_id" && [[ "$TEAM" != "$SHIPPED_TEAM" ]]; then
  fail "$app_id is signed by team $TEAM, not $SHIPPED_TEAM"
fi

requirement="$("$CODESIGN" -d -r- "$APP_PATH" 2>&1 | sed -n 's/^designated => //p')"
[[ -n "$requirement" ]] || fail "$APP_PATH has no designated requirement"
case "$requirement" in
  *cdhash*) fail "$APP_PATH designated requirement is cdhash-bound (breaks 'cmux Safe Storage' Keychain ACL across updates): $requirement" ;;
esac
[[ "$requirement" == *"identifier \"$app_id\""* ]] \
  || fail "$APP_PATH designated requirement does not name identifier \"$app_id\": $requirement"
[[ "$requirement" == *"anchor apple generic"* && "$requirement" == *"certificate leaf[subject.OU] = \"$TEAM\""* ]] \
  || fail "$APP_PATH designated requirement is not Developer ID team $TEAM: $requirement"

entitlements="$("$CODESIGN" -d --entitlements - "$APP_PATH" 2>/dev/null || true)"
if [[ "$entitlements" == *keychain-access-groups* ]]; then
  expected_group="${TEAM}.${app_id}"
  [[ "$entitlements" == *"$expected_group"* ]] \
    || fail "$APP_PATH keychain-access-groups is missing '$expected_group'"
fi

echo "==> Cookie/Keychain update identity: $app_id, CrProductDirName=$expected_dir, Developer ID $TEAM, no cdhash"
