#!/usr/bin/env bash
# Compiles the CEF shim's sources (Packages/macOS/CmuxNext/CEFShim, the C ABI header in CmuxNextBrowser/CEF/Shim)
# the way the app build's Embed CEF phase does: ensure-cef.sh fetches the pinned Chromium engine, then
# build-cef-shim.sh compiles the wrapper, the shim and the helpers with xcrun clang++ and exits non-zero on a
# compile error. The pull request compile (cmux-next/compile) is a Linux SwiftPM build that never runs Xcode
# script phases, and release-compile is skipped once it passes, so before this a shim compile error first failed
# in the nightly signer (#66874: shim_history_actor.mm called fork_api() outside namespace cmux_shim).
# A fleet step, started by .github/workflows/cmux-next-cef-shim-compile.yml:
#   cmux-ci run --class isolated --script scripts/cmux-next/cef-shim-compile-step.sh --ref <sha>
# Exit: 0 compiled; 69 no engine on this worker (not judged); else the compile's own failure.
# The output cache (cef-cache-root.sh /shim) is content-addressed on the sources, so a changed source always
# compiles and an unchanged one reuses the earlier result.
set -euo pipefail
cd "$(dirname "$0")/../.."
[[ "$(uname -s)" == Darwin ]] || { echo "cef-shim-compile-step: needs macOS (xcrun clang++)" >&2; exit 2; }
cef="$(env -u GH_TOKEN -u GITHUB_TOKEN scripts/cmux-next/ensure-cef.sh --optional)"
if [[ -z "$cef" || ! -d "$cef" ]]; then
  echo "cef-shim-compile-step: the pinned CEF engine is unavailable on this worker; not judged" >&2
  exit 69
fi
out="$(scripts/cmux-next/build-cef-shim.sh "$cef" "$(scripts/cmux-next/cef-cache-root.sh)/shim")"
echo "cef-shim-compile-step: compiled $out"
if [[ -f "$out/libcmux_cef_shim.dylib" ]]; then
  stat -f "%z %N" "$out/libcmux_cef_shim.dylib" "$out/cmux-cef-helper" "$out/cmux-rb-host-helper" "$out/cmux-chromium-host"
  size "$out/libcmux_cef_shim.dylib" "$out/cmux-cef-helper" "$out/cmux-rb-host-helper" "$out/cmux-chromium-host"
fi
