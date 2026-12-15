#!/usr/bin/env bash
# Removes the embedded remote browser host (embed-remote-browser-host.sh) from
# an app bundle when its binary has no slice for <arch>. The pinned host is
# arm64-only (streamed iPhone browser tabs are guarded by `#if arch(arm64)` in
# IPhoneBrowserHosts.swift), so a thin x86_64 variant cut from the universal
# build would otherwise fail scripts/thin-app-bundle.sh.
#
# Usage: drop-remote-browser-host-without-arch.sh <app> <arm64|x86_64>
# Run before thinning and signing.
set -euo pipefail
app="${1:?usage: drop-remote-browser-host-without-arch.sh <app> <arch>}"
arch="${2:?usage: drop-remote-browser-host-without-arch.sh <app> <arch>}"
helper="$app/Contents/Helpers/cmux-remote-browser-host.app"
binary="$helper/Contents/MacOS/cmux-remote-browser-host"
[[ -d "$helper" ]] || { echo "no remote browser host embedded"; exit 0; }
if [[ -f "$binary" ]] && lipo "$binary" -verify_arch "$arch" 2>/dev/null; then
  echo "remote browser host has an $arch slice; keeping it"
  exit 0
fi
actual="unknown"
[[ -f "$binary" ]] && actual="$(lipo -archs "$binary" 2>/dev/null || echo unknown)"
echo "::warning title=No remote browser host for $arch::cmux-remote-browser-host has no $arch slice ($actual); dropping it from the $arch variant"
rm -rf "$helper"
rmdir "$app/Contents/Helpers" 2>/dev/null || true
exit 0
