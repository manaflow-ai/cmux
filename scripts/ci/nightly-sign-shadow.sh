#!/usr/bin/env bash
# RFD 0265 (GitHub Zero) step 2: a NIGHTLY signed and notarized through the signer, shadow only.
#
# A fleet ci-step (build-fleet's validateNightlySignClaim) on the one sign worker, ultra1-sign: its one
# input is a NIGHTLY's prepared app (nightly.yml's cmux-prepared-app.tar.gz, by sha256), restored
# digest-checked as $CMUX_CI_PREPARED_APP. It signs that app through the signer daemon on loopback
# (signer_client.py, installed by build-fleet/signer/install.py; no key here, the token is the sign
# worker's own), notarizes a zip of it, checks the result with codesign and spctl, and prints a receipt.
# It publishes nothing and uploads nothing: nightly.yml still signs and publishes every NIGHTLY until
# the RFD moves it ("it signs nothing that ships until the RFD says so").
set -euo pipefail

: "${CMUX_CI_PREPARED_APP:?no prepared app input (run as a nightly-sign-shadow ci-step)}"
: "${CMUX_JOB_ID:?no controller job id (the signer admits only a running nightly-sign job)}"

base="/Library/Application Support/cmux-signer"
client="$base/signer_client.py"
user="$(id -un)"
home="$(dscl . -read "/Users/$user" NFSHomeDirectory | awk '{print $2}')"
# Pinned, not read from the environment: loopback to this Mac's signer, and this user's own token.
export CMUX_SIGNER_URL="http://127.0.0.1:8790"
export CMUX_SIGNER_TOKEN_FILE="$home/.config/cmux-signer/token"
entitlements="$PWD/cmux.nightly.entitlements"

[ -f "$client" ] || { echo "nightly-sign-shadow: no $client (build-fleet/signer/install.py apply)" >&2; exit 2; }
[ -r "$CMUX_SIGNER_TOKEN_FILE" ] || { echo "nightly-sign-shadow: $user has no signer token; only the sign worker does" >&2; exit 2; }
[ -f "$entitlements" ] || { echo "nightly-sign-shadow: no $entitlements in this checkout" >&2; exit 2; }

work="$(mktemp -d "${TMPDIR:-/tmp}/nightly-sign-shadow.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/in" "$work/signed"

input_sha="$(shasum -a 256 "$CMUX_CI_PREPARED_APP" | awk '{print $1}')"
tar -C "$work/in" -xzf "$CMUX_CI_PREPARED_APP"
app="$work/in/cmux.app"
[ -d "$app" ] || { echo "nightly-sign-shadow: the prepared app tarball holds no cmux.app" >&2; exit 2; }

python3 -I "$client" health
sign_json="$(python3 -I "$client" sign --app "$app" --entitlements "$entitlements" --out "$work/signed.tar.gz" --unpack "$work/signed")"
echo "$sign_json"
signed="$work/signed/cmux.app"
codesign --verify --deep --strict --verbose=2 "$signed"

/usr/bin/ditto -c -k --keepParent "$signed" "$work/cmux.zip"
python3 -I "$client" notarize --file "$work/cmux.zip" --kind zip
xcrun stapler staple "$signed"
spctl --assess --type execute --verbose=4 "$signed"
# The line nightly.yml's parity step reads back from this step's log: signed-app-manifest.py compare LIVE_APP LOG.
python3 -I "$PWD/scripts/signed-app-manifest.py" manifest --encode "$signed"

python3 -I - "$input_sha" "$sign_json" "$CMUX_JOB_ID" <<'PY'
import json, sys
signed = json.loads(sys.argv[2])
print("nightly-sign-shadow receipt:", json.dumps({
    "job": sys.argv[3], "prepared_app_sha256": sys.argv[1],
    "signed_sha256": signed.get("sha256"), "identity": signed.get("identity"),
    "codesign": "verified", "notarized": True, "stapled": True, "spctl": "accepted",
    "published": False,
}, sort_keys=True))
PY
