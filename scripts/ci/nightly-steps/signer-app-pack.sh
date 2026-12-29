#!/usr/bin/env bash
# nightly.yml signer-app: "Pack the signed app" for the Mac DMG job (signer-dmg-image), which staples
# the ticket once Apple has accepted these bytes (submit-app.sh submits the same bundle). Its
# Info.plist also goes out on its own (info_sha256), so signer-dmg writes the appcast without
# downloading the whole app.
set -euo pipefail
: "${SIGNER_WORK:?}" "${CHANNEL_APP_NAME:?}"

sha256_stdin() {
  if [[ "$(uname -s)" == Darwin ]] && command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 | awk '{print $NF}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum | cut -d' ' -f1
  else
    shasum -a 256 | cut -d' ' -f1
  fi
}

sha256_file() {
  if [[ "$(uname -s)" == Darwin ]] && command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$1" | awk '{print $NF}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

mkdir -p signer-out
# Single-pass tar + tee + sha256: avoids writing ~868 MiB to disk and immediately re-reading it.
sha="$(tar -C "$SIGNER_WORK" -cf - "$CHANNEL_APP_NAME.app" | tee signer-out/signed-app.tar | sha256_stdin)"
[[ "$sha" =~ ^[0-9a-f]{64}$ ]] || { echo "failed to compute signed-app.tar sha256 (got '${sha:-empty}')" >&2; exit 1; }
echo "sha256=$sha" >> "$GITHUB_OUTPUT"
echo "Signed app tar sha256: $sha" >> "$GITHUB_STEP_SUMMARY"
mkdir -p signer-out/info
cp "$SIGNER_WORK/$CHANNEL_APP_NAME.app/Contents/Info.plist" signer-out/info/Info.plist
info_sha="$(sha256_file signer-out/info/Info.plist)"
[[ "$info_sha" =~ ^[0-9a-f]{64}$ ]] || { echo "failed to compute Info.plist sha256 (got '${info_sha:-empty}')" >&2; exit 1; }
echo "info_sha256=$info_sha" >> "$GITHUB_OUTPUT"
