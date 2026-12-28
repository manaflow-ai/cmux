#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Warm-build input-key cache for bundle-ublock.sh and bundle-screen-sharing-helper.sh:
# verifies unchanged reruns skip rsync/python/codesign work, keep cache keys outside the
# app bundle, still clean up legacy helpers and write Xcode stamps, and invalidate cleanly
# on every input change, output tampering, or skip.
# Runs on Linux and macOS.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d)"
cleanup() {
  chmod -R u+w "$TMP" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

fail() { printf 'FAIL: %s\n%s\n' "$1" "${2:-}" >&2; exit 1; }
line_count() { [[ -f "$1" ]] && wc -l < "$1" | tr -d ' ' || echo 0; }

# ---------------------------------------------------------------------------
# 1. bundle-ublock.sh warm cache, read-only reuse proof, invalidation, skip
# ---------------------------------------------------------------------------
ub_dir="$TMP/ublock"
mkdir -p "$ub_dir/scripts" "$ub_dir/src" "$ub_dir/build/cmux.app/Contents/Resources" "$ub_dir/temp"
cp "$ROOT/scripts/cmux-next/bundle-ublock.sh" "$ROOT/scripts/cmux-next/cef-locale-allowlist.sh" "$ub_dir/scripts/"
printf '#!/usr/bin/env bash\necho %q\n' "$ub_dir/src" > "$ub_dir/scripts/fetch-ublock.sh"
chmod +x "$ub_dir/scripts/"*.sh

cat > "$ub_dir/src/manifest.json" <<'JSON'
{"name": "uBlock Origin", "version": "1.0.0", "default_locale": "en"}
JSON
printf '%s\n'   "uBlock Origin 1.0 (https://github.com/gorhill/uBlock), GPL-3.0."   "cmux changes: the manifest's \"key\" field only (keeps the Chrome Web Store extension id)."   "Bundled libraries keep their own licenses." > "$ub_dir/src/SOURCE.txt"
for locale in en de fi he; do
  mkdir -p "$ub_dir/src/_locales/$locale"
  echo '{}' > "$ub_dir/src/_locales/$locale/messages.json"
done
urlhaus_rel="assets/thirdparties/urlhaus-filter/urlhaus-filter-online.txt"
mkdir -p "$ub_dir/src/$(dirname "$urlhaus_rel")"
printf '%s\n' "! Title: Online Malicious URL Blocklist" "1.2.3.4" > "$ub_dir/src/$urlhaus_rel"
psl_rel="assets/thirdparties/publicsuffix.org/list/effective_tld_names.dat"
mkdir -p "$ub_dir/src/$(dirname "$psl_rel")"
printf '%s\n' "// MPL header" "// ===BEGIN ICANN DOMAINS===" "// prose comment" "com" "// ===END ICANN DOMAINS===" > "$ub_dir/src/$psl_rel"

ub_dest="$ub_dir/build/cmux.app/Contents/Resources/Extensions/ublock-origin"
ub_key="$ub_dir/temp/bundle-ublock.input-key"
run_ublock() {
  TARGET_BUILD_DIR="$ub_dir/build" TARGET_TEMP_DIR="$ub_dir/temp" WRAPPER_NAME=cmux.app     "$@" "$ub_dir/scripts/bundle-ublock.sh"
}

out="$(run_ublock)"
[[ "$out" == *"bundled uBlock Origin from"* ]] || fail "ublock cold run did not bundle" "$out"
[[ -f "$ub_key" ]] || fail "ublock input key not written to TARGET_TEMP_DIR"
[[ ! -e "$ub_dest/bundle-ublock.input-key" ]] || fail "ublock input key leaked inside app bundle"

# Warm unchanged rerun: make $ub_dest read-only so any rsync/rm/python write would fail.
chmod -R a-w "$ub_dest"
out="$(run_ublock)"
[[ "$out" == *"uBlock Origin: unchanged"* ]] || fail "ublock warm run did not hit cache" "$out"
chmod -R u+w "$ub_dest"

# Source change (new locale or manifest edit) invalidates the cache.
cat > "$ub_dir/src/manifest.json" <<'JSON'
{"name": "uBlock Origin", "version": "1.0.1", "default_locale": "en"}
JSON
out="$(run_ublock)"
[[ "$out" == *"bundled uBlock Origin from"* ]] || fail "ublock manifest edit did not invalidate cache" "$out"
grep -q '"1.0.1"' "$ub_dest/manifest.json" || fail "ublock manifest edit was not copied"

# External output tampering invalidates output_sig even when source is unchanged.
printf 'tampered\n' > "$ub_dest/SOURCE.txt"
out="$(run_ublock)"
[[ "$out" == *"bundled uBlock Origin from"* ]] || fail "ublock output tampering did not invalidate cache" "$out"
grep -q "^cmux changes (2026-11-12):" "$ub_dest/SOURCE.txt" || fail "ublock SOURCE.txt was not restored"

# Stray .wat or unreferenced flag dropped into dest invalidates output_sig and gets pruned again.
printf '(module)\n' > "$ub_dest/stray.wat"
out="$(run_ublock)"
[[ "$out" == *"bundled uBlock Origin from"* && ! -e "$ub_dest/stray.wat" ]] || fail "ublock stray .wat did not invalidate cache" "$out"

# Tampering with a kept locale messages.json invalidates output_sig and restores compacted output.
printf '{"tampered":{"message":"x","description":"drop"}}\n' > "$ub_dest/_locales/en/messages.json"
out="$(run_ublock)"
[[ "$out" == *"bundled uBlock Origin from"* ]] || fail "ublock locale tampering did not invalidate cache" "$out"
! grep -q '"tampered"' "$ub_dest/_locales/en/messages.json" || fail "ublock locale was not restored"

# Tampering with effective_tld_names.dat invalidates output_sig and restores stripped output.
printf '// tampered\ncom\n' > "$ub_dest/$psl_rel"
out="$(run_ublock)"
[[ "$out" == *"bundled uBlock Origin from"* ]] || fail "ublock PSL tampering did not invalidate cache" "$out"
! grep -q 'tampered' "$ub_dest/$psl_rel" || fail "ublock PSL was not restored"
! grep -q 'prose comment' "$ub_dest/$psl_rel" || fail "ublock PSL prose comment was not stripped"

# Skip removes both $ub_dest and $ub_key; next run re-bundles cleanly.
out="$(run_ublock env CMUX_NEXT_SKIP_UBLOCK=1)"
[[ "$out" == *"skipped"* && ! -e "$ub_dest" && ! -e "$ub_key" ]] || fail "ublock skip did not clear dest and key" "$out"
out="$(run_ublock)"
[[ "$out" == *"bundled uBlock Origin from"* && -f "$ub_dest/manifest.json" && -f "$ub_key" ]] || fail "ublock did not re-bundle after skip" "$out"

echo "ok bundle-ublock.sh warm cache"

# ---------------------------------------------------------------------------
# 2. bundle-screen-sharing-helper.sh warm cache, 0-codesign hit, invalidation
# ---------------------------------------------------------------------------
sh_dir="$TMP/screen"
mkdir -p "$sh_dir/build/cmux NEXT DEV.app/Contents/Resources" "$sh_dir/temp"
cat > "$sh_dir/PlistBuddy" <<'STUB'
#!/usr/bin/env bash
key="${2#Print :}"; file="$3"
[[ -f "$file" ]] || { echo "File Doesn't Exist, Will Create: $file"; exit 1; }
exec python3 -I -c 'import plistlib, sys
v = plistlib.load(open(sys.argv[1], "rb")).get(sys.argv[2])
if v is None: sys.exit(1)
print(v)' "$file" "$key"
STUB
cat > "$sh_dir/codesign" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "${0%/*}/codesign.log"
STUB
chmod 755 "$sh_dir/PlistBuddy" "$sh_dir/codesign"

printf '\xcf\xfa\xed\xfe\x0c\x00\x00\x01\x00\x00\x00\x00\x02\x00\x00\x00' > "$sh_dir/helper-bin"
head -c 4080 /dev/zero >> "$sh_dir/helper-bin"
printf 'icon-v1' > "$sh_dir/cu-icon.icns"
cp "$ROOT/Resources/ScreenSharingHelper/InfoPlist.xcstrings" "$sh_dir/InfoPlist.xcstrings"

NAME="cmux NEXT DEV"
ID="com.cmuxterm.app.next.dev"
sh_app="$sh_dir/build/$NAME.app"
sh_dest="$sh_app/Contents/Library/$NAME Helper.app"
sh_stamp="$sh_dir/temp/bundle-screen-sharing-helper.stamp"
sh_key="$sh_dir/temp/bundle-screen-sharing-helper.input-key"
sh_log="$sh_dir/codesign.log"
VER=7
SIGN_ID=""

run_screen() {
  env -i PATH=/usr/bin:/bin HOME="$sh_dir" TMPDIR="$sh_dir" CONFIGURATION="${CFG:-Debug}" SRCROOT="$ROOT"     TARGET_BUILD_DIR="$sh_dir/build" TARGET_TEMP_DIR="$sh_dir/temp"     UNLOCALIZED_RESOURCES_FOLDER_PATH="$NAME.app/Contents/Resources"     PRODUCT_NAME="$NAME" PRODUCT_BUNDLE_IDENTIFIER="$ID" CURRENT_PROJECT_VERSION="$VER"     CMUX_PLISTBUDDY="$sh_dir/PlistBuddy" CMUX_CODESIGN_TOOL="$sh_dir/codesign"     CMUX_NEXT_SCREEN_HELPER_BIN="${HELPER_BIN-$sh_dir/helper-bin}"     CMUX_NEXT_COMPUTER_USE_ICON="$sh_dir/cu-icon.icns"     CMUX_NEXT_SCREEN_HELPER_USAGE_CATALOG="$sh_dir/InfoPlist.xcstrings"     ${SIGN_ID:+EXPANDED_CODE_SIGN_IDENTITY="$SIGN_ID"} CMUX_TIMESTAMP=none     /bin/bash "$ROOT/scripts/cmux-next/bundle-screen-sharing-helper.sh" 2>&1
}

# Cold build stages & signs once.
out="$(run_screen)"
[[ "$out" == *"bundled the Screen Sharing helper"* ]] || fail "screen helper cold build did not bundle" "$out"
[[ "$(line_count "$sh_log")" == 1 ]] || fail "expected 1 codesign call on cold build, got $(line_count "$sh_log")" "$out"
[[ -f "$sh_stamp" && -f "$sh_key" ]] || fail "stamp or key missing after cold build"
[[ ! -e "$sh_dest/bundle-screen-sharing-helper.input-key" ]] || fail "key leaked into helper bundle"

# Warm unchanged rerun (even with stamp deleted and a stray legacy helper present):
# skips codesign, cleans up legacy helper, rewrites Xcode stamp.
rm -f "$sh_stamp"
mkdir -p "$sh_app/Contents/Library/$NAME Screen Sharing.app"
out="$(run_screen)"
[[ "$out" == *": unchanged"* ]] || fail "screen helper warm rerun did not hit cache" "$out"
[[ "$(line_count "$sh_log")" == 1 ]] || fail "warm rerun invoked codesign (count=$(line_count "$sh_log"))" "$out"
[[ -f "$sh_stamp" ]] || fail "warm rerun did not rewrite Xcode stamp"
[[ ! -e "$sh_app/Contents/Library/$NAME Screen Sharing.app" ]] || fail "warm rerun did not remove legacy helper"

# Binary change invalidates cache.
printf 'v2' >> "$sh_dir/helper-bin"
out="$(run_screen)"
[[ "$out" == *"bundled the Screen Sharing helper"* && "$(line_count "$sh_log")" == 2 ]] || fail "binary change did not invalidate cache" "$out"

# Signing identity change invalidates cache.
SIGN_ID="Apple Development: Test (TEAMID1234)"
out="$(run_screen)"
[[ "$out" == *"bundled the Screen Sharing helper"* && "$(line_count "$sh_log")" == 3 ]] || fail "identity change did not invalidate cache" "$out"

# Version change invalidates cache.
VER=8
out="$(run_screen)"
[[ "$out" == *"bundled the Screen Sharing helper"* && "$(line_count "$sh_log")" == 4 ]] || fail "version change did not invalidate cache" "$out"

# Icon content change invalidates cache.
printf 'icon-v2' > "$sh_dir/cu-icon.icns"
out="$(run_screen)"
[[ "$out" == *"bundled the Screen Sharing helper"* && "$(line_count "$sh_log")" == 5 ]] || fail "icon change did not invalidate cache" "$out"
[[ "$(cat "$sh_dest/Contents/Resources/AppIcon.icns")" == "icon-v2" ]] || fail "updated icon not copied"

# Usage catalog change invalidates cache.
python3 -I -c 'import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
d["strings"]["NSLocationUsageDescription"]["localizations"]["ja"]["stringUnit"]["value"] = "updated-ja"
json.dump(d, open(p, "w", encoding="utf-8"))' "$sh_dir/InfoPlist.xcstrings"
out="$(run_screen)"
[[ "$out" == *"bundled the Screen Sharing helper"* && "$(line_count "$sh_log")" == 6 ]] || fail "usage catalog change did not invalidate cache" "$out"

# External mutation of bundled Info.plist invalidates output_sig.
printf '<!-- mutated -->\n' >> "$sh_dest/Contents/Info.plist"
out="$(run_screen)"
[[ "$out" == *"bundled the Screen Sharing helper"* && "$(line_count "$sh_log")" == 7 ]] || fail "external Info.plist tampering did not invalidate cache" "$out"

# Unchanged rerun after rebuild hits cache again (still 7 codesign calls).
out="$(run_screen)"
[[ "$out" == *": unchanged"* && "$(line_count "$sh_log")" == 7 ]] || fail "second warm hit failed" "$out"

# Release build without helper binary clears helper and key file.
out="$(CFG=Release HELPER_BIN="" run_screen)"
[[ ! -e "$sh_dest" && ! -e "$sh_key" ]] || fail "Release skip did not remove helper and key" "$out"

echo "ok bundle-screen-sharing-helper.sh warm cache"
echo "PASS: bundle-ublock.sh and bundle-screen-sharing-helper.sh warm caches"
