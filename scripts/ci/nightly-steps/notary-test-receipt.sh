#!/usr/bin/env bash
# nightly.yml build-sign-notarize-nightly: "Write notary test receipt". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
#
# The step's notes, moved from nightly.yml:
# cx-f58x notary tests leave text receipts only: the repository is
# public, so no app, DMG or recovery artifact of a diagnostic build or
# of the production-identity probe is ever uploaded.
set -uo pipefail
out="notary-receipt"
mkdir -p "$out"
pids=()
dmg_sha_file=""
if [ -f "$NIGHTLY_DMG_RELEASE" ]; then
  dmg_sha_file="$(mktemp "${TMPDIR:-/tmp}/notary-dmg-sha.XXXXXX")"
  (shasum -a 256 "$NIGHTLY_DMG_RELEASE" | cut -d' ' -f1 > "$dmg_sha_file") &
  pids+=("$!")
fi
[ -f "$NIGHTLY_DMG_RELEASE.notarization.log" ] && cp "$NIGHTLY_DMG_RELEASE.notarization.log" "$out/notarization.log"
(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$CHANNEL_APP_PATH/Contents/Info.plist" > "$out/bundle-id.txt" 2>&1) &
pids+=("$!")
# What the app is signed with (the cmux NIGHTLY-identity probe proves the NIGHTLY profile and entitlements).
(codesign -d --entitlements :- "$CHANNEL_APP_PATH" > "$out/entitlements.plist" 2>/dev/null || echo "codesign could not read entitlements" > "$out/entitlements.plist") &
pids+=("$!")
(
  if [ -f "$CHANNEL_APP_PATH/Contents/embedded.provisionprofile" ]; then
    # No default keychain (a service user): openssl decodes the profile too.
    { security cms -D -i "$CHANNEL_APP_PATH/Contents/embedded.provisionprofile" 2>/dev/null \
        || openssl smime -verify -noverify -inform der -in "$CHANNEL_APP_PATH/Contents/embedded.provisionprofile" 2>/dev/null; } \
      | plutil -extract Name raw -o - - > "$out/profile.txt" 2>&1 || echo "profile present, unreadable" > "$out/profile.txt"
  else
    echo "no embedded profile" > "$out/profile.txt"
  fi
) &
pids+=("$!")
(
  if /usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$CHANNEL_APP_PATH/Contents/Info.plist" >/dev/null 2>&1; then
    echo "SUPublicEDKey present" > "$out/sparkle.txt"
  else
    echo "SUPublicEDKey absent (Sparkle disabled)" > "$out/sparkle.txt"
  fi
) &
pids+=("$!")
(codesign -dvv "$CHANNEL_APP_PATH" > "$out/codesign.txt" 2>&1) &
pids+=("$!")
(xcrun stapler validate "$CHANNEL_APP_PATH" > "$out/stapler-app.txt" 2>&1) &
pids+=("$!")
if [ -f "$NIGHTLY_DMG_RELEASE" ]; then
  (xcrun stapler validate "$NIGHTLY_DMG_RELEASE" > "$out/stapler-dmg.txt" 2>&1) &
  pids+=("$!")
  (spctl -a -vv -t open --context context:primary-signature "$NIGHTLY_DMG_RELEASE" > "$out/spctl-dmg.txt" 2>&1) &
  pids+=("$!")
fi
(spctl -a -vv -t exec "$CHANNEL_APP_PATH" > "$out/spctl-app.txt" 2>&1) &
pids+=("$!")
(syspolicy_check distribution "$CHANNEL_APP_PATH" > "$out/syspolicy-check.txt" 2>&1) &
pids+=("$!")
for p in ${pids[@]+"${pids[@]}"}; do
  wait "$p" || true
done
{
  echo "run: $GITHUB_RUN_ID attempt ${GITHUB_RUN_ATTEMPT:-1}"
  echo "commit: $BUILD_SHA"
  echo "bundle id: $CHANNEL_BUNDLE_ID"
  echo "production probe: $NOTARY_PROBE"
  echo "import variant: $IMPORT_VARIANT"
  echo "swift flags: ${SWIFT_IMPORT_FLAGS:-none}"
  echo "empty browser-sources.json: $EMPTY_BROWSER_SOURCES"
  echo "notarize step: $NOTARIZE_OUTCOME"
  if [ -n "$dmg_sha_file" ]; then
    echo "dmg sha256: $(cat "$dmg_sha_file" 2>/dev/null || true)"
    rm -f -- "$dmg_sha_file"
  fi
  if [ -f "$NIGHTLY_DMG_RELEASE.notarization.state" ]; then grep -E '^(submission_id|status)=' "$NIGHTLY_DMG_RELEASE.notarization.state" || true; fi
} > "$out/receipt.txt"
cat "$out/receipt.txt" "$out/sparkle.txt" "$out/stapler-app.txt"
{ echo "### cx-f58x notary test receipt"; echo '```'; cat "$out/receipt.txt"; echo '```'; } >> "$GITHUB_STEP_SUMMARY"
# Receipts are text only (the repository is public): a file that holds a NUL byte is binary, so it is
# removed before the upload and never uploaded. The check reads what a file holds, not its name: the
# step's own entitlements.plist (codesign's XML) is text and stays (run 42176643049 failed on it).
while IFS= read -r -d '' f; do
  if ! tr -d '\000' < "$f" | cmp -s - "$f"; then
    echo "::warning::removed binary receipt file before the upload: ${f#"$out"/}"
    rm -f -- "$f"
  fi
done < <(find "$out" -type f -print0)
exit 0
