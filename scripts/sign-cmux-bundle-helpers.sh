#!/usr/bin/env bash
# Step 0 and 1 of scripts/sign-cmux-bundle.sh: stamp the cmux server launchd
# plists from the FINAL bundle id, then Developer ID sign every Mach-O helper
# under Contents/Resources/bin and Contents/Resources/libexec, and the sample
# helper app under Contents/Library/RemoteLayerSample.
#
#   scripts/sign-cmux-bundle-helpers.sh <app-path> <helper-entitlements> <signing-identity>
#
# Helpers get minimal hardened-runtime entitlements (no application-identifier).
# libexec/cmux-server-helper is a root LaunchDaemon and gets none, with the
# identifier cmux-server-helper. Symlinks (bin/cmux-tui, bin/acpmux -> cmux)
# and scripts are left to the bundle seal: a codesigned script stores its
# signature in an extended attribute, which Sparkle's BinaryDelta refuses to
# diff. Plists under Contents/Library carry no signature of their own; the app
# signature seals them.
#
# Env: CMUX_TIMESTAMP=none for un-timestamped local signatures;
# CMUX_CODESIGN_TOOL and CMUX_FILE_TOOL override the tools (tests).
set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "usage: $0 <app-path> <helper-entitlements> <signing-identity>" >&2
  exit 2
fi

APP_PATH="$1"
HELPER_ENTITLEMENTS="$2"
IDENTITY="$3"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FILE_TOOL="${CMUX_FILE_TOOL:-/usr/bin/file}"
SERVER_HELPER_STAMP_TOOL="${CMUX_BUNDLE_SERVER_HELPER_TOOL:-$SCRIPT_DIR/cmux-next/bundle-server-helper.sh}"
STRIP_RPATHS_TOOL="${CMUX_STRIP_TOOLCHAIN_RPATHS_TOOL:-$SCRIPT_DIR/cmux-next/strip-toolchain-rpaths.sh}"
if [[ "${CMUX_TIMESTAMP:-}" == "none" ]]; then
  TS_FLAG=(--timestamp=none)
else
  TS_FLAG=(--timestamp)
fi
COMMON=(--force --options runtime "${TS_FLAG[@]}" --sign "$IDENTITY")

# 0. The cmux server's LaunchDaemon (helper) and LaunchAgent (server) plists
# follow the FINAL bundle id (nightly and RC rename the bundle after the build,
# and release jobs install the cmux CLI after it); stable drops both.
"$SERVER_HELPER_STAMP_TOOL" --stamp "$APP_PATH"

# 1. CLI and private helpers (independent sibling binaries signed in parallel).
# shellcheck source=codesign-parallel.sh
source "$SCRIPT_DIR/codesign-parallel.sh"
trap 'cmux_codesign_parallel_cleanup' EXIT
cmux_codesign_parallel_init
for helper_dir in bin libexec; do
  for helper in "$APP_PATH/Contents/Resources/$helper_dir"/*; do
    # bin/cmux-tui and bin/acpmux are relative symlinks to bin/cmux, which is
    # signed as itself; the bundle seal records the links.
    if [[ -L "$helper" ]]; then
      echo "==> leaving symlink $(basename "$helper") -> $(readlink "$helper") to the bundle seal"
      continue
    fi
    [[ -f "$helper" && -x "$helper" ]] || continue
    if ! "$FILE_TOOL" -b "$helper" | grep -q 'Mach-O'; then
      echo "==> leaving non-Mach-O helper $(basename "$helper") to the bundle seal"
      continue
    fi
    if [[ "$helper_dir/$(basename "$helper")" == "libexec/cmux-server-helper" ]]; then
      # A root LaunchDaemon gets no entitlements (no JIT, no library validation opt-out).
      echo "==> signing root helper $helper_dir/cmux-server-helper (no entitlements)"
      cmux_codesign_parallel_run "$helper_dir/cmux-server-helper"         "$SCRIPT_DIR/codesign-retry.sh" "${COMMON[@]}" --identifier cmux-server-helper "$helper"
      continue
    fi
    echo "==> signing helper $helper_dir/$(basename "$helper")"
    cmux_codesign_parallel_run "$helper_dir/$(basename "$helper")"       "$SCRIPT_DIR/codesign-retry.sh" "${COMMON[@]}" --entitlements "$HELPER_ENTITLEMENTS" "$helper"
  done
done
# 1b. The sample helper app (scripts/cmux-next/bundle-remote-layer-sample.sh), a pane helper cmux starts from
# inside its own bundle: the hardened runtime, no entitlements, its own identifier. cmux takes it as its own code
# by this signature (RemoteLayerOwnCode), so notarization and the check must both see the app's team on it.
sample="$APP_PATH/Contents/Library/RemoteLayerSample/cmux-remote-layer-sample"
if [[ -f "$sample" && -x "$sample" && ! -L "$sample" ]]; then
  # Strip any host Xcode/MetalToolchain LC_RPATH before Developer ID signing (covers prebuilt/cached
  # apps produced before bundle-remote-layer-sample.sh stripped them as well as fresh builds).
  if [[ -x "$STRIP_RPATHS_TOOL" ]] && [[ -n "${CMUX_STRIP_TOOLCHAIN_RPATHS_TOOL:-}" || ( "$(uname -s)" == Darwin && -x /usr/bin/otool && "$(/usr/bin/file -b "$sample" 2>/dev/null || true)" == *Mach-O* ) ]]; then
    echo "==> stripping non-bundled toolchain rpaths from Library/RemoteLayerSample/cmux-remote-layer-sample"
    "$STRIP_RPATHS_TOOL" "$sample"
  fi
  echo "==> signing sample helper Library/RemoteLayerSample/cmux-remote-layer-sample (no entitlements)"
  cmux_codesign_parallel_run "remote-layer-sample" \
    "$SCRIPT_DIR/codesign-retry.sh" "${COMMON[@]}" --identifier cmux-remote-layer-sample "$sample"
fi
cmux_codesign_parallel_wait
