#!/usr/bin/env bash
# Consume a locally staged scripts/create-dmg-kit.sh pack. The independent digest
# comes from release configuration, never from the archive or its neighbours.
# A miss leaves the caller's fresh npm prefix absent for the pinned install.
set -euo pipefail

miss() { echo "::notice::Release create-dmg kit miss: $1" >&2; exit 1; }
pin="${RELEASE_CREATE_DMG_KIT_SHA256:-}"
[[ -n "$pin" ]] || miss "no SHA-256 configured"
[[ "$pin" =~ ^[a-f0-9]{64}$ ]] || miss "invalid SHA-256 pin"
archive="${CMUX_TOOLCHAIN_STORE:-/Users/Shared/cmux-toolchain-store}/create-dmg-kit/$pin.tar.gz"
[[ -f "$archive" ]] || miss "archive missing for $pin"

# Verify a private snapshot before extraction. Never execute a pack's wrapper
# or Node: use the same setup-node binary as the ordinary release install.
stage="$(mktemp -d "${RUNNER_TEMP:?}/kit.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
cp "$archive" "$stage/kit.tar.gz" || miss "cannot copy archive"
digest="$(shasum -a 256 "$stage/kit.tar.gz")"
[[ "${digest%% *}" == "$pin" ]] || miss "archive SHA-256 mismatch"
tar -xzf "$stage/kit.tar.gz" -C "$stage" ./bin/node ./lib || miss "invalid archive"
cmp -s "$1" "$stage/bin/node" || miss "Node differs from setup-node"
cli="$stage/lib/node_modules/create-dmg/cli.js"
[[ -f "$cli" ]] || miss "CLI missing"
version="$("$1" "$cli" --version)" || miss "CLI failed to start"
[[ "$version" == "${CREATE_DMG_VERSION:?}" ]] || miss "expected $CREATE_DMG_VERSION, found $version"
mkdir "$stage/prefix"
mv "$stage/lib" "$stage/prefix/lib"
mv "$stage/prefix" "${npm_config_prefix:?}"
echo "Verified resident create-dmg $version ($pin)"
