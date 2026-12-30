#!/usr/bin/env bash
# RFD 0265 (GitHub Zero) step 2 and the signer design's step 3 (parity in shadow): a NIGHTLY signed and notarized
# through the signer, shadow only.
#
# A fleet ci-step (build-fleet's validateNightlySignClaim) on a sign worker. Its one input is a NIGHTLY's prepared app
# (nightly.yml's cmux-prepared-app.tar.gz, by sha256), restored digest-checked as $CMUX_CI_PREPARED_APP. It signs
# that app with the live scripts/sign-cmux-bundle.sh, with CMUX_CODESIGN_TOOL pointed at the signer's
# codesign-via-signer: every codesign --sign call (one per helper, framework and app, with the same per-helper
# entitlements) is made by the signer daemon on loopback (no key here; the token is the sign worker's own). It then
# notarizes a zip, staples, checks the result with codesign and spctl, and prints a receipt and a per-Mach-O manifest
# line (scripts/signed-app-manifest.py). nightly.yml's compare step reads that line and compares it with the app
# its live step signed. It publishes nothing and uploads nothing: nightly.yml still signs and publishes every
# NIGHTLY until the RFD moves it ("it signs nothing that ships until the RFD says so").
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
export CMUX_JOB_ID
entitlements="cmux.nightly.entitlements"
identity="Developer ID Application: Manaflow, Inc. (7WLXT3NR37)"

[ -f "$client" ] || { echo "nightly-sign-shadow: no $client (build-fleet/signer/install.py apply)" >&2; exit 2; }
[ -r "$CMUX_SIGNER_TOKEN_FILE" ] || { echo "nightly-sign-shadow: $user has no signer token; only the sign worker does" >&2; exit 2; }
[ -f "$entitlements" ] || { echo "nightly-sign-shadow: no $entitlements in this checkout" >&2; exit 2; }
[ -x scripts/sign-cmux-bundle.sh ] || { echo "nightly-sign-shadow: no scripts/sign-cmux-bundle.sh in this checkout" >&2; exit 2; }
[ -f scripts/signed-app-manifest.py ] || { echo "nightly-sign-shadow: no scripts/signed-app-manifest.py in this checkout" >&2; exit 2; }

sha256_hex() {
  # On macOS arm64, /usr/bin/openssl uses hardware SHA-256 (~1.4x faster than Perl /usr/bin/shasum).
  if [ -x /usr/bin/openssl ]; then
    /usr/bin/openssl dgst -sha256 -r "$@" | awk '{print $1}'
  else
    shasum -a 256 "$@" | awk '{print $1}'
  fi
}

work="$(mktemp -d "${TMPDIR:-/tmp}/nightly-sign-shadow.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/in"

# The installed codesign-via-signer, or the same one line (build-fleet/signer/codesign-via-signer) beside the
# installed client when this Mac's install predates it.
shim="$base/codesign-via-signer"
if [ ! -x "$shim" ]; then
  shim="$work/codesign-via-signer"
  printf '#!/bin/sh\nexec /usr/bin/python3 -I %q codesign "$@"\n' "$client" > "$shim"
  chmod +x "$shim"
fi
# The client passes a non-signing call (--help, -v, -d) through to /usr/bin/codesign, whose --help exits 2, so look
# for the /v1/codesign call in its source instead of running it.
grep -q '/v1/codesign' "$client" \
  || { echo "nightly-sign-shadow: $client has no codesign command (/v1/codesign); build-fleet/signer/install.py apply" >&2; exit 2; }

# Stage 1: overlap input digest and loopback health check with prepared-app tarball extraction.
t0=$(date +%s)
sha256_hex "$CMUX_CI_PREPARED_APP" > "$work/input.sha" &
sha_pid=$!
python3 -I "$client" health > "$work/health.out" 2>&1 &
health_pid=$!

if command -v pigz >/dev/null 2>&1; then
  pigz -dc "$CMUX_CI_PREPARED_APP" | tar -C "$work/in" -xf -
else
  tar -C "$work/in" -xzf "$CMUX_CI_PREPARED_APP"
fi

wait "$sha_pid"
input_sha="$(cat "$work/input.sha")"
health_rc=0
wait "$health_pid" || health_rc=$?
[ ! -s "$work/health.out" ] || cat "$work/health.out"
[ "$health_rc" -eq 0 ] || exit "$health_rc"
t_extract=$(( $(date +%s) - t0 ))

# nightly.yml packages the app after its channel identity step, so the one .app is named for its channel
# (cmux NIGHTLY.app); an older run's tarball holds cmux.app.
apps=("$work/in"/*.app)
[ "${#apps[@]}" = 1 ] && [ -d "${apps[0]}" ] || { echo "nightly-sign-shadow: the prepared app tarball holds no single .app" >&2; exit 2; }
app="${apps[0]}"
app_name="$(basename "$app")"

# No keychain here: the signer holds it, so the keychain step is a no-op. The bundle's own code still runs only
# after signing, as on the live path.
started=$(date +%s)
# The live sign step's NIGHTLY pack env (nightly.yml "Codesign apps" with its vars unset), so the shadow seals the same
# set of files: language packs, and the cmux-cloud-v2-bridge tool pack. The packs stay in $work.
CMUX_NEXT_LANGUAGE_PACKS=1 CMUX_NEXT_LANGUAGE_PACKS_OUT="$work/language-packs" \
CMUX_NEXT_TOOL_PACKS=1 CMUX_NEXT_TOOL_PACKS_TOOLS=cmux-cloud-v2-bridge \
CMUX_CODESIGN_TOOL="$shim" CMUX_SIGNING_KEYCHAIN_TOOL=/usr/bin/true CMUX_SIGN_MODE=all \
  ./scripts/sign-cmux-bundle.sh "$app" "$entitlements" "$identity"
t_sign=$(( $(date +%s) - started ))
echo "nightly-sign-shadow: signed by /v1/codesign in ${t_sign} s"

# Stage 2: overlap read-only deep codesign verification with notarization zip creation; join verify
# before notarizing so an invalid signature is never submitted to Apple. Level-1 zlib cuts single-threaded
# ditto zip time ~2.4x (~27s -> ~11s on an 868 MiB app) with only ~8.5% more upload bytes.
t0=$(date +%s)
codesign --verify --deep --strict --verbose=2 "$app" > "$work/verify.log" 2>&1 &
verify_pid=$!
ditto_rc=0
/usr/bin/ditto -c -k --zlibCompressionLevel 1 --keepParent "$app" "$work/cmux.zip" || ditto_rc=$?
verify_rc=0
wait "$verify_pid" || verify_rc=$?
[ ! -s "$work/verify.log" ] || cat "$work/verify.log"
[ "$verify_rc" -eq 0 ] || exit "$verify_rc"
[ "$ditto_rc" -eq 0 ] || exit "$ditto_rc"
t_zip_verify=$(( $(date +%s) - t0 ))

t0=$(date +%s)
python3 -I "$client" notarize --file "$work/cmux.zip" --kind zip
t_notarize=$(( $(date +%s) - t0 ))

t0=$(date +%s)
xcrun stapler staple "$app"
t_staple=$(( $(date +%s) - t0 ))

# Stage 3: overlap read-only spctl assessment, signed tarball digest, and per-Mach-O manifest generation
# after stapling, then emit results in the exact original order.
t0=$(date +%s)
spctl --assess --type execute --verbose=4 "$app" > "$work/spctl.log" 2>&1 &
spctl_pid=$!
(cd "$work/in" && tar -cf - "$app_name" | sha256_hex) > "$work/signed.sha" &
signed_sha_pid=$!
python3 -I scripts/signed-app-manifest.py manifest "$app" --encode > "$work/manifest.out" 2>"$work/manifest.err" &
manifest_pid=$!

spctl_rc=0
wait "$spctl_pid" || spctl_rc=$?
[ ! -s "$work/spctl.log" ] || cat "$work/spctl.log"

signed_sha_rc=0
wait "$signed_sha_pid" || signed_sha_rc=$?

manifest_rc=0
wait "$manifest_pid" || manifest_rc=$?
[ ! -s "$work/manifest.err" ] || cat "$work/manifest.err" >&2

[ "$spctl_rc" -eq 0 ] || exit "$spctl_rc"
[ "$signed_sha_rc" -eq 0 ] || exit "$signed_sha_rc"
[ "$manifest_rc" -eq 0 ] || exit "$manifest_rc"
t_post=$(( $(date +%s) - t0 ))

echo "nightly-sign-shadow: timings extract=${t_extract}s sign=${t_sign}s zip_verify=${t_zip_verify}s notarize=${t_notarize}s staple=${t_staple}s post=${t_post}s"

signed_sha="$(cat "$work/signed.sha")"
python3 -I - "$input_sha" "$signed_sha" "$CMUX_JOB_ID" "$identity" <<'PY'
import json, sys
print("nightly-sign-shadow receipt:", json.dumps({
    "job": sys.argv[3], "prepared_app_sha256": sys.argv[1], "signed_tar_sha256": sys.argv[2],
    "identity": sys.argv[4], "signed_by": "/v1/codesign via scripts/sign-cmux-bundle.sh",
    "codesign": "verified", "notarized": True, "stapled": True, "spctl": "accepted", "published": False,
}, sort_keys=True))
PY
cat "$work/manifest.out"
