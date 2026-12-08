#!/usr/bin/env bash
# nightly.yml nightly-next-sign-dmg, on the signer with the signing identity only: check the unsigned DMG
# nightly-next-notary-app built against its digest, sign it (codesign-retry.sh, as notarize-nightly-dmg.sh's
# package_signed_dmg does) and delete the keychain before anything else runs.
#   sign-dmg.sh <dmg>
set -euo pipefail
dmg="${1:?usage: sign-dmg.sh <dmg>}"
: "${DMG_SHA256:?}" "${APPLE_SIGNING_IDENTITY:?}"
echo "$DMG_SHA256  $dmg" | shasum -a 256 -c -
trap './scripts/ci/signing-keychain.sh delete || true' EXIT
./scripts/ci/signing-keychain.sh create
unset APPLE_CERTIFICATE_BASE64 APPLE_CERTIFICATE_PASSWORD
./scripts/ci/signing-keychain.sh unlock
./scripts/codesign-retry.sh --force --timestamp --keychain build.keychain --sign "$APPLE_SIGNING_IDENTITY" "$dmg"
/usr/bin/codesign --verify --verbose=2 "$dmg"
echo "sha256=$(shasum -a 256 "$dmg" | cut -d' ' -f1)" >> "$GITHUB_OUTPUT"
