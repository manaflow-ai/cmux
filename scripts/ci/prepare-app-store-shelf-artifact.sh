#!/usr/bin/env bash
# Prepare the standalone daemon for the nightly shelf check. On any miss the
# caller builds the exact checkout with Cargo.
set -euo pipefail

sha="$1"
[[ "$(uname -s):$(uname -m)" == Linux:x86_64 ]]
[[ "$sha" =~ ^[a-f0-9]{40}$ && "$(git rev-parse HEAD)" == "$sha" ]]

stage="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/app-store-shelf.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
started=$SECONDS
binary=cmux-tui-x86_64-unknown-linux-musl
base="https://files.cmux.com/cmux-tui/$sha"
download=(curl -fsS --proto '=https' --connect-timeout 10)

"${download[@]}" --max-time 20 --max-filesize 65536 "$base/manifest.json" -o "$stage/manifest.json"
digest="$(jq -er --arg sha "$sha" --arg binary "$binary" '
  select(.commit == $sha and .sourceCommit == $sha and
         .sourceRepository == "https://github.com/manaflow-ai/cmux" and
         (has("adoptedFrom") | not))
  | .binaries[$binary] | strings | select(test("^[a-f0-9]{64}$"))
' "$stage/manifest.json")"
manifest_digest="$(sha256sum "$stage/manifest.json" | cut -d ' ' -f 1)"
"${download[@]}" --max-time 20 --max-filesize 1048576 \
  "https://files.cmux.com/cmux-tui-attestations/sha256-$manifest_digest.sigstore.json" -o "$stage/manifest.sigstore.json"

source scripts/ci/ensure-gh-attestation.sh
bash scripts/ci/timeout.sh 30s gh attestation verify "$stage/manifest.json" \
  --bundle "$stage/manifest.sigstore.json" \
  --repo manaflow-ai/cmux \
  --signer-workflow manaflow-ai/cmux/.github/workflows/cmux-tui-artifacts.yml \
  --source-digest "$sha"

"${download[@]}" --max-time 90 --max-filesize 536870912 "$base/$binary" -o "$stage/daemon"
echo "$digest  $stage/daemon" | sha256sum --check --quiet
chmod u+x "$stage/daemon"
version="$(bash scripts/ci/timeout.sh 10s "$stage/daemon" --version)"
[[ "$version" == *"${sha:0:7}"* ]]

# Standalone release daemons find bundled packages next to the executable.
env -u CMUX_APP_FIRST_PARTY_DIR -u CMUX_APP_SAMPLES_DIR -u CMUX_STORE_SIGNING_KEY_FILE \
  CMUX_APP_PLATFORM_DIR="$stage/apps" bash scripts/cmux-next/sync-app-runtime.sh

echo "app store shelf: verified $sha ($digest) and staged bundled apps in $((SECONDS - started)) s"
echo "path=$stage/daemon" >> "$GITHUB_OUTPUT"
trap - EXIT
