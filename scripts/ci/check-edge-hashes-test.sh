#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
checker="$repo_root/scripts/ci/check-edge-hashes.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/check-edge-hashes.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bundle"
printf 'worker module\n' > "$tmp/bundle/worker.js.mjs"
(cd "$tmp/bundle" && sha256sum ./worker.js.mjs) > "$tmp/SHA256SUMS"
bash "$checker" "$tmp/bundle" "$tmp/SHA256SUMS"

# A substring-only path check would accept this unlisted file because the
# published list contains ./worker.js.mjs.
printf 'unlisted worker\n' > "$tmp/bundle/worker.js"
if bash "$checker" "$tmp/bundle" "$tmp/SHA256SUMS" > "$tmp/stdout" 2> "$tmp/stderr"; then
  echo "checker accepted an unlisted path" >&2
  exit 1
fi
grep -qF 'not in SHA256SUMS: ./worker.js' "$tmp/stderr"

echo "check-edge-hashes collision regression passed"
