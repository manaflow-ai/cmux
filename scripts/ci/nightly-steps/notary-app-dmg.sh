#!/usr/bin/env bash
# nightly.yml nightly-next-notary-app, on the trusted build pool with the notary key only (no signing identity):
# notarize the app nightly-next-sign-app signed, staple its own ticket (signer-staple-app.sh), and build the DMG
# around the stapled app with no signature (signer-dmg-image.sh). nightly-next-sign-dmg signs that DMG on the
# signer; nightly-next-one notarizes and staples it. Apple keys a ticket by CDHash, so the app's ticket is the one
# the stapled-app DMG round of notarize-nightly-dmg.sh got from its first DMG; one DMG submission remains.
#   notary-app-dmg.sh <app>
set -euo pipefail
app="${1:?usage: notary-app-dmg.sh <app>}"; app="${app%/}"
[[ -d "$app/Contents" ]] || { echo "no app at $app" >&2; exit 1; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
lib="$here/../lib"
# shellcheck source=../lib/notary-auth.sh
source "$lib/notary-auth.sh"
# shellcheck source=../lib/notary-wait-recover.sh
source "$lib/notary-wait-recover.sh"
work="$(mktemp -d "$RUNNER_TEMP/notary-app.XXXXXX")"
trap 'notary_auth_forget "$work/notary" 2>/dev/null || true; rm -rf "$work"' EXIT
mkdir -m 700 "$work/notary"
notary_auth_init "$work/notary"
zip="$work/$(basename "$app" .app).zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
output="$work/submit-output"
timeout="${CMUX_NOTARY_WAIT_TIMEOUT:-40m}"
set +e
xcrun notarytool submit "$zip" "${NOTARY_AUTH_ARGS[@]}" --output-format json --wait --timeout "$timeout" >"$output" 2>&1
rc=$?
set -e
if [ "$rc" -ne 0 ] && notary_submit_retry "$output" xcrun notarytool submit "$zip" "${NOTARY_AUTH_ARGS[@]}" \
  --output-format json --wait --timeout "$timeout"; then rc=0; fi
if [ "$rc" -ne 0 ] && notary_wait_recover "$output" "$timeout"; then rc=0; fi
cat "$output"
status="$(python3 -I -c 'import json, re, sys
raw = open(sys.argv[1]).read(); d = json.JSONDecoder(); s = ""
for m in re.finditer(r"\{", raw):
    try: v, _ = d.raw_decode(raw[m.start():])
    except ValueError: continue
    if isinstance(v, dict) and v.get("status"): s = v["status"]
print(s)' "$output")"
[ "$rc" -eq 0 ] && [ "$status" = Accepted ] || { echo "Apple did not accept the app (exit $rc, status ${status:-unknown}); nothing is published" >&2; exit 1; }
STAPLE_MAX_WAIT_SECONDS="${STAPLE_MAX_WAIT_SECONDS:-600}" bash "$here/signer-staple-app.sh" "$app"
if [ -f "$app/Contents/CodeResources" ]; then chmod 0644 "$app/Contents/CodeResources"; fi
spctl -a -vv --type execute "$app"
SIGNER_WORK="$(dirname "$app")" CHANNEL_APP_NAME="$(basename "$app" .app)" bash "$here/signer-dmg-image.sh"
