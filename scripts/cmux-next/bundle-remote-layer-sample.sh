#!/usr/bin/env bash
# Xcode "Bundle remote layer sample" phase of the cmux-next target: builds the any-content pane sample helper
# (Packages/Shared/CmuxRemoteLayerKit, product cmux-remote-layer-sample) and puts it at
#   Contents/Library/RemoteLayerSample/cmux-remote-layer-sample
# where `remoteLayer.open {sample: true}` finds it (RemoteLayerControl.bundledSample).
# DEV builds only, by construction: a Debug configuration whose bundle id is com.cmuxterm.app.debug[.<tag>]. Every
# other build embeds nothing and removes a stale copy. It never fails the build: a host that cannot build it (no
# Swift toolchain for macOS, a cross-build) skips it with one note line, and the pane then offers no sample.
# CMUX_NEXT_SKIP_REMOTE_LAYER_SAMPLE=1 embeds nothing.
set -euo pipefail
app="${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}"
dest="$app/Contents/Library/RemoteLayerSample"
stamp="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/bundle-remote-layer-sample.stamp"
skip() {
  echo "note: not bundling the remote layer sample helper: $1"
  rm -rf "$dest"
  mkdir -p "$(dirname "$stamp")"
  echo skipped > "$stamp"
  exit 0
}
[[ "${CMUX_NEXT_SKIP_REMOTE_LAYER_SAMPLE:-0}" == "1" ]] && skip "CMUX_NEXT_SKIP_REMOTE_LAYER_SAMPLE=1"
[[ "${CONFIGURATION:-}" == "Debug" ]] || skip "configuration '${CONFIGURATION:-}' is not Debug (DEV builds only)"
bundle_id="${PRODUCT_BUNDLE_IDENTIFIER:-}"
[[ "$bundle_id" == "com.cmuxterm.app.debug" || "$bundle_id" == com.cmuxterm.app.debug.* ]] ||
  skip "bundle id '$bundle_id' is not a DEV build's (DEV builds only)"
[[ "$(uname -s)" == Darwin ]] || skip "not a Mac"
package="${SRCROOT:?}/Packages/Shared/CmuxRemoteLayerKit"
scratch="${TARGET_TEMP_DIR:?}/remote-layer-sample"
arch="arm64"
[[ " ${ARCHS:-arm64} " == *" arm64 "* ]] || arch="${ARCHS%% *}"
# Xcode's build settings would steer SwiftPM (SDKROOT, the arch lists, CC): build in a clean environment.
log="$scratch.log"
mkdir -p "$scratch"
if ! env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" HOME="${HOME:-/tmp}" DEVELOPER_DIR="${DEVELOPER_DIR:-}" TMPDIR="${TMPDIR:-/tmp}" \
  /usr/bin/xcrun swift build -c debug --arch "$arch" --product cmux-remote-layer-sample \
  --package-path "$package" --scratch-path "$scratch" >"$log" 2>&1; then
  tail -20 "$log" >&2 || true
  skip "swift build failed (log: $log)"
fi
built="$scratch/$arch-apple-macosx/debug/cmux-remote-layer-sample"
[[ -x "$built" ]] || built="$scratch/debug/cmux-remote-layer-sample"
[[ -x "$built" ]] || skip "no built executable under $scratch"
rm -rf "$dest"
mkdir -p "$dest"
cp "$built" "$dest/cmux-remote-layer-sample"
identity="${EXPANDED_CODE_SIGN_IDENTITY:-}"
[[ -n "$identity" ]] || identity="-"
/usr/bin/codesign --force --sign "$identity" --timestamp=none "$dest/cmux-remote-layer-sample" ||
  skip "could not sign the sample helper"
mkdir -p "$(dirname "$stamp")"
shasum -a 256 "$dest/cmux-remote-layer-sample" | awk '{print $1}' > "$stamp"
echo "note: bundled the remote layer sample helper at $dest"
