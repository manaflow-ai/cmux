#!/usr/bin/env bash
# scripts/sign-cmux-bundle-helpers.sh (steps 0-1 of sign-cmux-bundle.sh) signs
# every Mach-O helper under Contents/Resources/bin and libexec, the root
# cmux-server-helper with no entitlements, and stamps the server's launchd
# plists from the FINAL bundle id. codesign and file are stubs: no keychain.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
# codesign-retry.sh points --timestamp at a loopback relay when the Mac it runs on has one. Ask Apple directly here,
# so the arguments do not depend on the host; case 1b names a relay itself.
export CMUX_CODESIGN_TIMESTAMP_URL=none

mkdir -p "$TMP/tools"
cat > "$TMP/tools/codesign" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CODESIGN_LOG"
STUB
cat > "$TMP/tools/file" <<'STUB'
#!/usr/bin/env bash
# file -b <path>
if [[ "$(head -c 5 "$2")" == MACHO ]]; then echo "Mach-O 64-bit executable arm64"; else echo "ASCII text"; fi
STUB
chmod +x "$TMP/tools/codesign" "$TMP/tools/file"

make_app() { # <app> <bundle id>
  local app="$1"
  mkdir -p "$app/Contents/Resources/bin" "$app/Contents/Resources/libexec" "$app/Contents/MacOS"
  /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $2" "$app/Contents/Info.plist" >/dev/null
  for f in bin/cmux bin/cmux-diff-sidecar bin/cmux-app-host libexec/cmux-server-helper libexec/cmux-extra-helper; do
    printf 'MACHO\n' > "$app/Contents/Resources/$f"
    chmod +x "$app/Contents/Resources/$f"
  done
  printf '#!/bin/sh\n' > "$app/Contents/Resources/bin/cmux-shell-hook"
  chmod +x "$app/Contents/Resources/bin/cmux-shell-hook"
  ln -s cmux "$app/Contents/Resources/bin/cmux-tui"
  mkdir -p "$app/Contents/Library/RemoteLayerSample"
  printf 'MACHO\n' > "$app/Contents/Library/RemoteLayerSample/cmux-remote-layer-sample"
  chmod +x "$app/Contents/Library/RemoteLayerSample/cmux-remote-layer-sample"
}
sign() { # <app> <log>
  CODESIGN_LOG="$2" CMUX_CODESIGN_TOOL="$TMP/tools/codesign" CMUX_FILE_TOOL="$TMP/tools/file" \
    "$ROOT/scripts/sign-cmux-bundle-helpers.sh" "$1" "$ROOT/cmux-helper.entitlements" "Developer ID Application: Test (TEAMID1234)"
}

# 1. A nightly bundle: every Mach-O helper is listed and signed with the team identity.
APP="$TMP/nightly/cmux NIGHTLY.app"
make_app "$APP" com.cmuxterm.app.nightly
out=$(sign "$APP" "$TMP/nightly.log") || fail "signing failed: $out"
for f in "$APP"/Contents/Resources/libexec/* "$APP"/Contents/Resources/bin/cmux "$APP"/Contents/Resources/bin/cmux-diff-sidecar "$APP"/Contents/Resources/bin/cmux-app-host; do
  rel="${f#"$APP"/Contents/Resources/}"
  grep -q "^==> signing .*$rel" < <(printf '%s\n' "$out") || fail "output does not list $rel: $out"
  grep -q -- "--sign Developer ID Application: Test (TEAMID1234) .*$f\$" "$TMP/nightly.log" \
    || fail "$rel was not signed with the team identity"
done
[[ "$(grep -c -- '--sign' "$TMP/nightly.log")" == 6 ]] || fail "expected 6 signatures: $(cat "$TMP/nightly.log")"
helper_line=$(grep -- '/libexec/cmux-server-helper$' "$TMP/nightly.log")
[[ "$helper_line" == *"--options runtime --timestamp --sign Developer ID Application: Test (TEAMID1234) --identifier cmux-server-helper"* ]] \
  || fail "root helper not signed with the hardened runtime, a timestamp and its identifier: $helper_line"
[[ "$helper_line" != *--entitlements* ]] || fail "root helper got entitlements: $helper_line"
grep -q -- "--entitlements .*cmux-helper.entitlements .*/libexec/cmux-extra-helper\$" "$TMP/nightly.log" \
  || fail "other libexec helpers must get the helper entitlements"
grep -q 'cmux-shell-hook\|bin/cmux-tui$' "$TMP/nightly.log" && fail "a script or symlink was codesigned"
# The sample helper app a Nightly carries: the team identity, the hardened runtime, its identifier, no entitlements.
sample_line=$(grep -- '/Library/RemoteLayerSample/cmux-remote-layer-sample$' "$TMP/nightly.log") || fail "sample helper not signed"
[[ "$sample_line" == *"--options runtime --timestamp --sign Developer ID Application: Test (TEAMID1234) --identifier cmux-remote-layer-sample"* ]] \
  || fail "sample helper not signed with the hardened runtime, the team identity and its identifier: $sample_line"
[[ "$sample_line" != *--entitlements* ]] || fail "sample helper got entitlements: $sample_line"

# The launchd plists follow the final bundle id (they are sealed by the app signature).
label() { /usr/libexec/PlistBuddy -c 'Print :Label' "$1"; }
[[ "$(label "$APP/Contents/Library/LaunchDaemons/com.cmux.server.helper.plist")" == com.cmuxterm.app.nightly.server-helper ]] \
  || fail "helper plist label"
[[ "$(label "$APP/Contents/Library/LaunchAgents/com.cmux.server.plist")" == com.cmuxterm.app.nightly.server ]] \
  || fail "server agent plist label"

# 1b. Through a timestamp relay only the timestamp's URL changes: the hardened runtime, the team identity and the
# identifier stay, and there are still no entitlements.
APP="$TMP/nightly-relay/cmux NIGHTLY.app"
RELAY=http://127.0.0.1:9/ts01
make_app "$APP" com.cmuxterm.app.nightly
CMUX_CODESIGN_TIMESTAMP_URL="$RELAY" sign "$APP" "$TMP/relay.log" >/dev/null || fail "signing through a relay failed"
for id in cmux-server-helper cmux-remote-layer-sample; do
  line=$(grep -- "/$id\$" "$TMP/relay.log") || fail "$id not signed through a relay"
  [[ "$line" == "--force --options runtime --timestamp=$RELAY --sign Developer ID Application: Test (TEAMID1234) --identifier $id $APP/"* ]] \
    || fail "$id signed through a relay without the hardened runtime, the team identity or its identifier: $line"
done

# 2. A stable bundle carries no server helper and no server agent.
APP="$TMP/stable/cmux.app"
make_app "$APP" com.cmuxterm.app
sign "$APP" "$TMP/stable.log" >/dev/null || fail "stable signing failed"
[[ ! -e "$APP/Contents/Resources/libexec/cmux-server-helper" ]] || fail "stable keeps the server helper"
[[ ! -e "$APP/Contents/Library/LaunchDaemons" && ! -e "$APP/Contents/Library/LaunchAgents" ]] || fail "stable keeps server plists"
grep -q 'cmux-server-helper' "$TMP/stable.log" && fail "stable signed a removed helper"
grep -q -- '/libexec/cmux-extra-helper$' "$TMP/stable.log" || fail "stable did not sign the other libexec helper"
grep -q -- '/RemoteLayerSample/cmux-remote-layer-sample$' "$TMP/stable.log" || fail "stable did not sign the sample helper"

# 3. Sample helper toolchain LC_RPATH stripping runs before Developer ID codesign.
cat > "$TMP/tools/strip-rpaths" <<'EOF'
#!/usr/bin/env bash
printf 'strip %s
' "$*" >> "$CODESIGN_LOG"
EOF
chmod +x "$TMP/tools/strip-rpaths"
APP="$TMP/nightly-strip/cmux NIGHTLY.app"
make_app "$APP" com.cmuxterm.app.nightly
CODESIGN_LOG="$TMP/strip.log" CMUX_CODESIGN_TOOL="$TMP/tools/codesign" CMUX_FILE_TOOL="$TMP/tools/file" \
  CMUX_STRIP_TOOLCHAIN_RPATHS_TOOL="$TMP/tools/strip-rpaths" \
  "$ROOT/scripts/sign-cmux-bundle-helpers.sh" "$APP" "$ROOT/cmux-helper.entitlements" "Developer ID Application: Test (TEAMID1234)" >/dev/null \
  || fail "signing with strip-rpaths failed"
strip_ln=$(grep -n "^strip .*/Library/RemoteLayerSample/cmux-remote-layer-sample$" "$TMP/strip.log" | head -1 | cut -d: -f1)
sign_ln=$(grep -n -- "--identifier cmux-remote-layer-sample .*/Library/RemoteLayerSample/cmux-remote-layer-sample$" "$TMP/strip.log" | head -1 | cut -d: -f1)
[[ -n "$strip_ln" && -n "$sign_ln" && "$strip_ln" -lt "$sign_ln" ]] \
  || fail "expected strip-rpaths before sample codesign: $(cat "$TMP/strip.log")"

echo "sign-cmux-bundle-helpers tests: ok"
