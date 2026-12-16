#!/usr/bin/env bash
# ensure-openssl-pq.sh finds the OpenSSL a finished job on this host built under HOME's cache, even when the
# runner's tool cache is a fresh per-job directory. An owned elastic runner (<host>-el-<hex>) runs each job in its own
# unit with a fresh work dir (RUNNER_TOOL_CACHE under it) while every unit on the host shares HOME, so the point jobs of
# cmux-machine-channel.yml rebuilt OpenSSL from source on every run, 2.5 min each (run 49355773067, 2026-12-14).
# Run: bash scripts/ci/tests/ensure-openssl-pq-cache.test.sh (no build, no network).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
key=809c73022dfbda5d
mkdir -p "$tmp/home/.cache/cmux-openssl/$key/bin" "$tmp/tool" "$tmp/bin"
printf '#!/bin/bash\necho "OpenSSL 3.5.10 1 Dec 2026"\n' >"$tmp/home/.cache/cmux-openssl/$key/bin/openssl"
chmod +x "$tmp/home/.cache/cmux-openssl/$key/bin/openssl"
# The only openssl on PATH is too old, and no curl: a rebuild fails instead of reaching the network.
printf '#!/bin/bash\necho "OpenSSL 3.0.13 30 Jan 2024"\n' >"$tmp/bin/openssl"
chmod +x "$tmp/bin/openssl"
for tool in mkdir dirname basename mktemp rm; do
  ln -s "$(command -v "$tool")" "$tmp/bin/$tool"
done
out="$(env -i HOME="$tmp/home" PATH="$tmp/bin" RUNNER_TOOL_CACHE="$tmp/tool" RUNNER_TEMP="$tmp" \
  "$BASH" "$here/ensure-openssl-pq.sh" 2>&1)" || { echo "FAIL: ensure-openssl-pq exited non-zero: $out"; exit 1; }
want="$(cd "$tmp/home/.cache/cmux-openssl/$key/bin" && pwd -P)/openssl"
case "$out" in
  "ensure-openssl-pq: $want "*) ;;
  *) echo "FAIL: wanted the HOME cache's $want, got: $out"; exit 1 ;;
esac
# An explicit CMUX_OPENSSL_CACHE still wins.
mkdir -p "$tmp/explicit/bin"
cp "$tmp/home/.cache/cmux-openssl/$key/bin/openssl" "$tmp/explicit/bin/openssl"
out="$(env -i HOME="$tmp/home" PATH="$tmp/bin" CMUX_OPENSSL_CACHE="$tmp/explicit" RUNNER_TEMP="$tmp" \
  "$BASH" "$here/ensure-openssl-pq.sh" 2>&1)"
case "$out" in
  "ensure-openssl-pq: $(cd "$tmp/explicit/bin" && pwd -P)/openssl "*) ;;
  *) echo "FAIL: CMUX_OPENSSL_CACHE not used: $out"; exit 1 ;;
esac
echo "PASS: ensure-openssl-pq host cache (2 cases)"
