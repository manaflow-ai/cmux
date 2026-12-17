#!/usr/bin/env bash
# nightly-next-one, after "Install the prebuilt app": sign the App Store packages inside the prebuilt app.
# The compile guest has no environment secret, so its "Build the web bundles" step ran without CMUX_STORE_SIGNING_KEY
# and the packages in the app are unsigned (Unverified). Only the signer holds the key (STORE_SIGNING_KEY, secret
# CMUX_STORE_SIGNING_KEY of env artifacts); it signs each package in place with store-package-sign.py, the same
# signer sync-app-runtime.sh --store runs, before codesign seals the app. No key: unsigned, as a keyless build ships.
set -euo pipefail
scripts/ci/store-signing-key.sh start
trap 'scripts/ci/store-signing-key.sh stop' EXIT
key="$RUNNER_TEMP/cmux-store-signing-key/key.pem"
if [ ! -s "$key" ]; then
  echo "::warning title=Store packages::no store signing key for this job; the prebuilt app's store packages ship unsigned (Unverified)"
  exit 0
fi
products="build-universal/Build/Products/Release"
count=0
while IFS= read -r package; do
  python3 scripts/cmux-next/store-package-sign.py --key "$key" "$package"
  count=$((count + 1))
done < <(find "$products" -type d -path '*/AppPlatform/store/*' -prune -print)
echo "signed $count store package(s) in the prebuilt app"
[ "$count" -gt 0 ] || { echo "::error title=Store packages::the prebuilt app holds no AppPlatform/store package to sign"; exit 1; }
