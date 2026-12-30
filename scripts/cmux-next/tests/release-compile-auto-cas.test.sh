#!/usr/bin/env bash
# Unit tests for check-release-compile.sh: skipping dsymutil (DEBUG_INFORMATION_FORMAT=dwarf)
# and auto-enabling local/fleet Xcode compilation cache with CAS-failure fallback.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d)"
SOCKDIR=""
trap 'rm -rf "$TMP" ${SOCKDIR:+"$SOCKDIR"}' EXIT

fail() { echo "FAIL release-compile-auto-cas: $*" >&2; exit 1; }

# Fake Xcode 27 and Xcode 26 Developer dirs with version.plist and stub xcodebuild.
DEV27="$TMP/Xcode_27.2.app/Contents/Developer"
mkdir -p "$DEV27" "$TMP/bin"
cat > "$TMP/Xcode_27.2.app/Contents/version.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
	<key>CFBundleShortVersionString</key>
	<string>27.2</string>
</dict>
</plist>
PLIST

DEV26="$TMP/Xcode_26.6.app/Contents/Developer"
mkdir -p "$DEV26"
cat > "$TMP/Xcode_26.6.app/Contents/version.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
	<key>CFBundleShortVersionString</key>
	<string>26.6</string>
</dict>
</plist>
PLIST

cat > "$TMP/bin/xcodebuild" <<XCODEBUILD
#!/usr/bin/env bash
if [[ "\${1:-}" == "-version" ]]; then
  echo "Xcode 27.2"
  echo "Build version 27B52"
  exit 0
fi
n=\$(( \$(cat "$TMP/builds" 2>/dev/null || echo 0) + 1 ))
echo "\$n" > "$TMP/builds"
printf '%s\n' "\$@" > "$TMP/argv.\$n"
if [[ "\${FAIL_FIRST_CAS:-0}" == 1 && "\$n" == 1 ]]; then
  echo "error: CAS error encountered during compilation" >&2
  exit 65
fi
exit 0
XCODEBUILD
chmod +x "$TMP/bin/xcodebuild"

run_crc() {
  rm -f "$TMP/builds" "$TMP"/argv.*
  env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" \
    GITHUB_ACTIONS=true CMUX_SWIFTPM_SKIP_SEED=1 \
    "$@" /bin/bash "$ROOT/scripts/cmux-next/check-release-compile.sh" >"$TMP/out" 2>&1
}

# 1. Local persistent CAS auto-enables on Xcode >= 27 with CI_SHARED_CACHE_DIR, and skips dsymutil.
mkdir -p "$TMP/shared"
run_crc DEVELOPER_DIR="$DEV27" CI_SHARED_CACHE_DIR="$TMP/shared" FLEET_CAS_ROOT="$TMP/no-fleet" \
  || fail "case 1 exited $?: $(cat "$TMP/out")"
grep -qx DEBUG_INFORMATION_FORMAT=dwarf "$TMP/argv.1" || fail "missing DEBUG_INFORMATION_FORMAT=dwarf"
grep -qx DWARF_DSYM_FILE_SHOULD_ACCOMPANY_PRODUCT=NO "$TMP/argv.1" || fail "missing DWARF_DSYM_FILE_SHOULD_ACCOMPANY_PRODUCT=NO"
grep -qx COMPILATION_CACHE_ENABLE_CACHING=YES "$TMP/argv.1" || fail "local auto-CAS did not enable caching"
grep -qx "COMPILATION_CACHE_CAS_PATH=$TMP/shared/xcode-release-cas" "$TMP/argv.1" || fail "wrong local CAS path"
grep -q "^SWIFT_OTHER_PREFIX_MAPPINGS=.*=/\^repo .*/\^dd$" "$TMP/argv.1" || fail "missing Xcode 27 prefix mappings"

# 2. Scratch DerivedData on Xcode 26 without fleet-cas does not enable local CAS (no path-portable mappings).
run_crc DEVELOPER_DIR="$DEV26" CI_SHARED_CACHE_DIR="$TMP/shared" FLEET_CAS_ROOT="$TMP/no-fleet" \
  || fail "case 2 exited $?: $(cat "$TMP/out")"
! grep -q COMPILATION_CACHE_ENABLE_CACHING "$TMP/argv.1" || fail "Xcode 26 scratch build unexpectedly enabled local CAS"

# 3. Auto-CAS retries cleanly without CAS when xcodebuild reports a CAS failure.
run_crc DEVELOPER_DIR="$DEV27" CI_SHARED_CACHE_DIR="$TMP/shared" FLEET_CAS_ROOT="$TMP/no-fleet" FAIL_FIRST_CAS=1 \
  || fail "case 3 CAS retry exited $?: $(cat "$TMP/out")"
[[ "$(cat "$TMP/builds")" == 2 ]] || fail "expected 2 attempts on CAS failure"
! grep -q COMPILATION_CACHE "$TMP/argv.2" || fail "retry attempt kept COMPILATION_CACHE settings"

# 4. CMUX_NEXT_RELEASE_AUTO_CAS=0 and CMUX_CI_DISABLE_COMPILATION_CACHE=1 both disable auto-CAS.
run_crc DEVELOPER_DIR="$DEV27" CI_SHARED_CACHE_DIR="$TMP/shared" FLEET_CAS_ROOT="$TMP/no-fleet" CMUX_NEXT_RELEASE_AUTO_CAS=0 \
  || fail "case 4a exited $?"
! grep -q COMPILATION_CACHE "$TMP/argv.1" || fail "AUTO_CAS=0 still enabled CAS"
run_crc DEVELOPER_DIR="$DEV27" CI_SHARED_CACHE_DIR="$TMP/shared" FLEET_CAS_ROOT="$TMP/no-fleet" CMUX_CI_DISABLE_COMPILATION_CACHE=1 \
  || fail "case 4b exited $?"
! grep -q COMPILATION_CACHE "$TMP/argv.1" || fail "DISABLE_COMPILATION_CACHE=1 still enabled CAS"

# 5. Live fleet-cas socket attaches fleet plugin settings automatically.
FLEET="$TMP/fleet"
mkdir -p "$FLEET/bin"
SOCKDIR="$(mktemp -d /tmp/rcac.XXXXXX)"
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$SOCKDIR/s"
ln -s "$SOCKDIR/s" "$FLEET/fleet-cas.sock"
cat > "$FLEET/bin/fleet-cas-settings.sh" <<'HELPER'
#!/usr/bin/env bash
printf '%s\n' COMPILATION_CACHE_ENABLE_PLUGIN=YES "COMPILATION_CACHE_REMOTE_SERVICE_PATH=$1"
HELPER
chmod +x "$FLEET/bin/fleet-cas-settings.sh"
run_crc DEVELOPER_DIR="$DEV27" FLEET_CAS_ROOT="$FLEET" \
  || fail "case 5 fleet-cas exited $?: $(cat "$TMP/out")"
grep -qx COMPILATION_CACHE_ENABLE_PLUGIN=YES "$TMP/argv.1" || fail "fleet-cas plugin not enabled"
grep -qx "COMPILATION_CACHE_CAS_PATH=$FLEET/cas" "$TMP/argv.1" || fail "wrong fleet CAS path"
grep -qx "COMPILATION_CACHE_REMOTE_SERVICE_PATH=$FLEET/fleet-cas.sock" "$TMP/argv.1" || fail "missing remote service path"

echo "release-compile-auto-cas: ok"
