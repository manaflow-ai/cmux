#!/usr/bin/env bash
# A stale PCM retry must remove every derived build state that can name the
# deleted PCM (module caches, intermediates, products, stat caches: a retry
# that kept Build/Products failed again on the same missing Darwin PCM, e.g.
# cmux-next.yml run 37308680992), keeping only the package checkouts; and
# retries that report a missing serialized module scan count as stale.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLEANUP="$ROOT_DIR/scripts/cmux-next/clear-stale-scheme-build-state.sh"
DETECT="$ROOT_DIR/scripts/cmux-next/stale-pcm-retry-needed.sh"
tmp="$(mktemp -d /tmp/cmux-stale-pcm.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/ModuleCache.noindex" \
  "$tmp/Build/Intermediates.noindex/ExplicitPrecompiledModules" \
  "$tmp/Build/Intermediates.noindex/SwiftExplicitPrecompiledModules" \
  "$tmp/Build/Intermediates.noindex/XCBuildData" \
  "$tmp/Build/Intermediates.noindex/OtherStaleState" \
  "$tmp/Build/Products" "$tmp/SDKStatCaches.noindex" "$tmp/SourcePackages"
touch "$tmp/ModuleCache.noindex/old.pcm" \
  "$tmp/Build/Intermediates.noindex/ExplicitPrecompiledModules/old.pcm" \
  "$tmp/Build/Intermediates.noindex/SwiftExplicitPrecompiledModules/old.pcm" \
  "$tmp/Build/Intermediates.noindex/XCBuildData/build.db" \
  "$tmp/Build/Intermediates.noindex/OtherStaleState/old.dat" \
  "$tmp/Build/Products/old.swiftmodule" "$tmp/SDKStatCaches.noindex/old.sdkstatcache" \
  "$tmp/SourcePackages/keep"

"$CLEANUP" "$tmp"

for removed in \
  "$tmp/ModuleCache.noindex" \
  "$tmp/Build" \
  "$tmp/SDKStatCaches.noindex"; do
  test ! -e "$removed" || { echo "FAIL: stale build state remains: $removed" >&2; exit 1; }
done
for kept in "$tmp/SourcePackages/keep"; do
  test -e "$kept" || { echo "FAIL: cleanup removed reusable state: $kept" >&2; exit 1; }
done
echo "PASS: stale PCM cleanup removes all derived build state but the package checkouts"

log="$tmp/reload.log"
printf "error: Failed to query serialized dependencies at '%s/Build/Intermediates.noindex/ExplicitPrecompiledModules/_Builtin_intrinsics.scan'\n" "$tmp" >"$log"
"$DETECT" "$log"
printf "Sources/App.swift:1: error: cannot find 'x' in scope\n" >"$log"
if "$DETECT" "$log"; then
  echo "FAIL: ordinary compile failure requested stale retry" >&2
  exit 1
fi
echo "PASS: missing serialized module scans request the stale retry"

# An ios-live pair builds its Mac app in PAIR/mac-dd beside its checkout PAIR/src (scripts/ios-live/host.sh
# pair-up): the retry may clear that one folder of its own pair, nothing wider. Outside /tmp, which the
# clear script allows on its own. A refusal left cmux10s-mac-mini pair 1's stale module for its second build.
mkdir -p "$HOME/.cache"
pair="$(mktemp -d "$HOME/.cache/cmux-stale-pcm-pair.XXXXXX")"
trap 'rm -rf "$tmp" "$pair"' EXIT
mkdir -p "$pair/src/scripts/cmux-next" "$pair/mac-dd/Build/Intermediates.noindex" "$pair/other-dd/Build"
cp "$CLEANUP" "$pair/src/scripts/cmux-next/"
bash "$pair/src/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$pair/mac-dd"
test ! -e "$pair/mac-dd/Build" || { echo "FAIL: the pair's mac-dd kept its stale build state" >&2; exit 1; }
for refused in "$pair/other-dd" "$pair/mac-dd/Build" "$pair"; do
  mkdir -p "$pair/mac-dd/Build"
  if bash "$pair/src/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$refused" 2>/dev/null; then
    echo "FAIL: the pair's checkout cleared $refused" >&2; exit 1
  fi
done
test -e "$pair/other-dd/Build" || { echo "FAIL: a refused clear removed $pair/other-dd/Build" >&2; exit 1; }
mv "$pair/src" "$pair/checkout"
if bash "$pair/checkout/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$pair/mac-dd" 2>/dev/null; then
  echo "FAIL: a checkout not named src cleared its sibling mac-dd" >&2; exit 1
fi
echo "PASS: an ios-live pair's retry clears its own mac-dd and nothing wider"
