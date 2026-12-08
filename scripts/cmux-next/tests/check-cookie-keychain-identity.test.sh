#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Regression tests for scripts/check-cookie-keychain-identity.sh over fake signed apps.
# Runs on Linux and macOS (python3).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
SCRIPT="$ROOT/scripts/check-cookie-keychain-identity.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { printf 'FAIL: %s\n%s\n' "$1" "${2:-}" >&2; exit 1; }

cat > "$TMP/PlistBuddy" <<'STUB'
#!/usr/bin/env bash
exec python3 -I -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[1], "rb"))[sys.argv[2]])' "$3" "${2#Print :}"
STUB
cat > "$TMP/codesign" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == -dv ]]; then
  echo "TeamIdentifier=$(cat "${!#}/fake-team" 2>/dev/null || echo 7WLXT3NR37)" >&2
  exit 0
fi
if [[ "$2" == --entitlements ]]; then
  cat "${!#}/fake-entitlements" 2>/dev/null || true
  exit 0
fi
echo "Executable=${!#}/Contents/MacOS/cmux" >&2
printf 'designated => %s\n' "$(cat "${!#}/fake-requirement")"
STUB
chmod 755 "$TMP/PlistBuddy" "$TMP/codesign"

developer_id() {
  printf 'identifier "%s" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = "%s"' \
    "$1" "${2:-7WLXT3NR37}"
}

make_app() {
  local name="$1" id="$2" dir="${3:-$2/Chromium}" team="${4:-7WLXT3NR37}"
  APP="$TMP/$name/cmux.app"
  mkdir -p "$APP/Contents"
  python3 -I -c '
import plistlib, sys
d = {"CFBundleIdentifier": sys.argv[2]}
if sys.argv[3] != "__OMIT__":
    d["CrProductDirName"] = sys.argv[3]
plistlib.dump(d, open(sys.argv[1], "wb"))
' "$APP/Contents/Info.plist" "$id" "$dir"
  printf '%s\n' "$team" > "$APP/fake-team"
  developer_id "$id" "$team" > "$APP/fake-requirement"
  cat > "$APP/fake-entitlements" <<ENT
<dict>
  <key>keychain-access-groups</key>
  <array>
    <string>${team}.${id}</string>
    <string>${team}.com.cmuxterm.app.shared</string>
  </array>
</dict>
ENT
}

run() {
  set +e
  out=$(CMUX_PLISTBUDDY="$TMP/PlistBuddy" CMUX_CODESIGN_TOOL="$TMP/codesign" /bin/bash "$SCRIPT" "$APP" 2>&1)
  rc=$?
  set -e
}
expect_pass() { run; [[ $rc == 0 ]] || fail "$1: exit $rc" "$out"; }
expect_fail() {
  run
  [[ $rc != 0 ]] || fail "$1: passed unexpectedly" "$out"
  [[ "$out" == *"$2"* ]] || fail "$1: error missing '$2'" "$out"
}

for channel in com.cmuxterm.app.nightly com.cmuxterm.app.nightly.cmux-next com.cmuxterm.app.nightly.cmux-next-stable com.cmuxterm.app.rc com.cmuxterm.app; do
  make_app "pass-$channel" "$channel"
  expect_pass "shipped channel $channel"
done

make_app missing-dir com.cmuxterm.app.nightly __OMIT__
expect_fail "missing CrProductDirName" "CrProductDirName"

make_app wrong-dir com.cmuxterm.app.nightly com.cmuxterm.app/Chromium
expect_fail "mismatched CrProductDirName" "expected 'com.cmuxterm.app.nightly/Chromium'"

make_app cdhash com.cmuxterm.app.nightly
echo 'cdhash H"0123456789abcdef0123456789abcdef01234567"' > "$APP/fake-requirement"
expect_fail "cdhash designated requirement" "cdhash"

make_app wrong-id-dr com.cmuxterm.app.nightly
developer_id com.cmuxterm.app 7WLXT3NR37 > "$APP/fake-requirement"
expect_fail "wrong identifier in designated requirement" 'does not name identifier "com.cmuxterm.app.nightly"'

make_app wrong-team com.cmuxterm.app.nightly com.cmuxterm.app.nightly/Chromium AAAAAAAAAA
expect_fail "shipped channel signed by wrong team" "not 7WLXT3NR37"

make_app missing-team com.cmuxterm.app.nightly com.cmuxterm.app.nightly/Chromium "not set"
expect_fail "missing TeamIdentifier" "has no TeamIdentifier"

make_app wrong-keychain-group com.cmuxterm.app.nightly
cat > "$APP/fake-entitlements" <<'ENT'
<dict>
  <key>keychain-access-groups</key>
  <array>
    <string>7WLXT3NR37.com.cmuxterm.app</string>
  </array>
</dict>
ENT
expect_fail "missing channel keychain access group" "7WLXT3NR37.com.cmuxterm.app.nightly"

make_app custom-signer dev.example.cmux dev.example.cmux/Chromium AAAAAAAAAA
expect_pass "custom third-party signer with consistent team, DR, and CrProductDirName"

echo "PASS: check-cookie-keychain-identity.sh"
