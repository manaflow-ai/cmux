#!/usr/bin/env bash
# nightly.yml nightly-next-one "Notarize the signed DMG", on the trusted build pool with the notary key only:
# submit the DMG nightly-next-sign-dmg signed (around the app nightly-next-notary-app stapled) and wait for Apple,
# then hand it to notarize-nightly-dmg.sh as a continuation (CMUX_NOTARY_CONTINUE_STATE, stapled_app=true): it
# reads Apple's Accepted answer, staples and validates the DMG, checks the mounted app and copies the immutable
# name, as it does for a handed-off stapled-app DMG. Nothing is signed here.
#   notary-dmg.sh <app> <release-dmg> <immutable-dmg>
set -euo pipefail
app="$1" dmg="$2" immutable="$3"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/notary-auth.sh
source "$here/../lib/notary-auth.sh"
# shellcheck source=../lib/notary-wait-recover.sh
source "$here/../lib/notary-wait-recover.sh"
work="$(mktemp -d "$RUNNER_TEMP/notary-dmg.XXXXXX")"
trap 'notary_auth_forget "$work/notary" 2>/dev/null || true; rm -rf "$work"' EXIT
mkdir -m 700 "$work/notary"
notary_auth_init "$work/notary"
output="$work/submit-output"
timeout="${CMUX_NOTARY_WAIT_TIMEOUT:-40m}"
set +e
xcrun notarytool submit "$dmg" "${NOTARY_AUTH_ARGS[@]}" --output-format json --wait --timeout "$timeout" >"$output" 2>&1
rc=$?
set -e
if [ "$rc" -ne 0 ] && notary_submit_retry "$output" xcrun notarytool submit "$dmg" "${NOTARY_AUTH_ARGS[@]}" \
  --output-format json --wait --timeout "$timeout"; then rc=0; fi
if [ "$rc" -ne 0 ] && notary_wait_recover "$output" "$timeout"; then rc=0; fi
cat "$output"
id="$(python3 -I -c 'import json, re, sys
raw = open(sys.argv[1]).read(); d = json.JSONDecoder(); s = ""
for m in re.finditer(r"\{", raw):
    try: v, _ = d.raw_decode(raw[m.start():])
    except ValueError: continue
    if isinstance(v, dict) and v.get("id"): s = v["id"]
print(s)' "$output")"
[ "$rc" -eq 0 ] && [[ "$id" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "Apple did not finish the DMG submission (exit $rc, id ${id:-none}); nothing is published" >&2; exit 1; }
notary_auth_forget "$work/notary"
state="$work/continue.state"
printf 'submission_id=%s\ndmg_sha256=%s\nstapled_app=true\n' "$id" "$(shasum -a 256 "$dmg" | cut -d' ' -f1)" > "$state"
CMUX_NOTARY_CONTINUE_STATE="$state" CMUX_STAPLE_APP_IN_DMG=true "$here/../notarize-nightly-dmg.sh" "$app" "$dmg" "$immutable"
