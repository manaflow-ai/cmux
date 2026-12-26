#!/usr/bin/env bash
# Xcode "Bundle remote layer sample" phase of the cmux-next target: builds the any-content pane sample helper
# (Packages/Shared/CmuxRemoteLayerKit, product cmux-remote-layer-sample) and puts it at
#   Contents/Library/RemoteLayerSample/cmux-remote-layer-sample
# where `remoteLayer.open {sample: true}` finds it (RemoteLayerPanes.sample(in:)).
# Every cmux build carries it, DEV, Nightly, RC and stable alike, so Settings > Helper Apps and the palette's "Open
# Helper…" have one helper to open on a fresh install: a Debug configuration builds it with SwiftPM's debug
# configuration, every other one with its release configuration. Release signing (scripts/sign-cmux-bundle.sh)
# signs it again with the app's Developer ID and the hardened runtime, so cmux takes it as its own code only from
# inside its own bundle (RemoteLayerOwnCode). It never fails the build: a host that cannot build it (no Swift
# toolchain for macOS, a cross-build) skips it with one note line, and the pane then offers no sample.
# CMUX_NEXT_SKIP_REMOTE_LAYER_SAMPLE=1 embeds nothing.
# The executable carries the package's RemoteLayerSample-Info.plist in its __TEXT,__info_plist section, so its signature
# binds it: CMUXHelperBackground (a background helper cmux may start at launch, PROTOCOL.md).
# Fleet builds: a Mac's xcodebuild runs this phase; the Linux pool runs it through its own components step.
set -euo pipefail
app="${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}"
dest="$app/Contents/Library/RemoteLayerSample"
stamp="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/bundle-remote-layer-sample.stamp"
key_file="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/remote-layer-sample.input-key"
skip() {
  echo "note: not bundling the remote layer sample helper: $1"
  rm -rf "$dest" "$key_file"
  mkdir -p "$(dirname "$stamp")"
  echo skipped > "$stamp"
  exit 0
}
sha256_stdin() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  else
    sha256sum | awk '{print $1}'
  fi
}
[[ "${CMUX_NEXT_SKIP_REMOTE_LAYER_SAMPLE:-0}" == "1" ]] && skip "CMUX_NEXT_SKIP_REMOTE_LAYER_SAMPLE=1"
swift_config="release"
[[ "${CONFIGURATION:-}" == "Debug" ]] && swift_config="debug"
[[ "${CMUX_REMOTE_LAYER_SAMPLE_ALLOW_NON_DARWIN:-0}" == "1" || "$(uname -s)" == Darwin ]] || skip "not a Mac"
package="${SRCROOT:?}/Packages/Shared/CmuxRemoteLayerKit"
scratch="${TARGET_TEMP_DIR:?}/remote-layer-sample"
read -r -a archs < <(printf '%s\n' "${ARCHS:-arm64}")
identity="${EXPANDED_CODE_SIGN_IDENTITY:-}"
[[ -n "$identity" ]] || identity="-"
xcrun_bin="${CMUX_XCRUN:-/usr/bin/xcrun}"
codesign_bin="${CMUX_CODESIGN:-/usr/bin/codesign}"
strip_rpaths_tool="${CMUX_STRIP_TOOLCHAIN_RPATHS_TOOL:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/strip-toolchain-rpaths.sh}"

swift_ver="$(
  env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" HOME="${HOME:-/tmp}" DEVELOPER_DIR="${DEVELOPER_DIR:-}" TMPDIR="${TMPDIR:-/tmp}" \
    "$xcrun_bin" swift --version 2>&1 || true
)"
# Single-process tree digest: replaces per-file shasum+awk forks (2*N+4 forks on every warm build).
input_key="$(
  python3 -I - "${archs[*]}" "$swift_config" "$identity" "${BASH_SOURCE[0]}" "$swift_ver" "$package" <<'PY'
import hashlib
import os
import sys

archs_str, swift_config, identity, script_path, swift_ver, pkg = sys.argv[1:7]


def sha_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


files = []
skip_top = {".build", ".swiftpm", "Tests"}
stack = [("", pkg)]
while stack:
    rel_dir, abs_dir = stack.pop()
    with os.scandir(abs_dir) as it:
        for entry in it:
            if not rel_dir and entry.name in skip_top and entry.is_dir(follow_symlinks=False):
                continue
            rel = f"{rel_dir}/{entry.name}" if rel_dir else entry.name
            if entry.is_dir(follow_symlinks=False):
                stack.append((rel, entry.path))
            elif entry.is_file(follow_symlinks=False) and not entry.name.endswith(".md"):
                files.append((f"./{rel}", entry.path))
files.sort()

h = hashlib.sha256()
h.update(
    f"v3\narchs={archs_str}\nconfig={swift_config}\nidentity={identity}\nscript={sha_file(script_path)}\n".encode()
)
if swift_ver:
    h.update((swift_ver + "\n").encode())
for rel_dot, full_path in files:
    h.update(f"{rel_dot} {sha_file(full_path)}\n".encode("utf-8", "surrogateescape"))
print(h.hexdigest())
PY
)"
if [[ -x "$dest/cmux-remote-layer-sample" && -f "$stamp" && -f "$key_file" \
      && "$(cat "$key_file" 2>/dev/null || true)" == "$input_key" ]]; then
  echo "note: remote layer sample helper unchanged at $dest"
  exit 0
fi

rm -f "$key_file" "$stamp"
# Xcode's build settings would steer SwiftPM (SDKROOT, the arch lists, CC): build in a clean environment.
# The release job thins this app for each CPU. Keep SwiftPM's configuration
# symlink separate per slice, then sign the combined executable once.
release_flags=()
if [[ "$swift_config" == "release" ]]; then
  release_flags+=(-Xswiftc -Osize -Xlinker -dead_strip)
fi
slices=()
for arch in "${archs[@]}"; do
  arch_scratch="$scratch/$arch"
  log="$arch_scratch.log"
  mkdir -p "$arch_scratch"
  if ! env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" HOME="${HOME:-/tmp}" DEVELOPER_DIR="${DEVELOPER_DIR:-}" TMPDIR="${TMPDIR:-/tmp}" \
    "$xcrun_bin" swift build -c "$swift_config" --arch "$arch" --product cmux-remote-layer-sample \
    --package-path "$package" --scratch-path "$arch_scratch" \
    ${release_flags[@]+"${release_flags[@]}"} \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$package/RemoteLayerSample-Info.plist" >"$log" 2>&1; then
    tail -20 "$log" >&2 || true
    skip "swift build failed (log: $log)"
  fi
  built="$arch_scratch/$arch-apple-macosx/$swift_config/cmux-remote-layer-sample"
  [[ -x "$built" ]] || built="$arch_scratch/$swift_config/cmux-remote-layer-sample"
  [[ -x "$built" ]] || skip "no built executable under $arch_scratch"
  slices+=("$built")
done
rm -rf "$dest"
mkdir -p "$dest"
if [[ ${#slices[@]} -eq 1 ]]; then
  cp -c "${slices[0]}" "$dest/cmux-remote-layer-sample" 2>/dev/null || cp "${slices[0]}" "$dest/cmux-remote-layer-sample"
else
  "${CMUX_LIPO:-/usr/bin/lipo}" -create "${slices[@]}" -output "$dest/cmux-remote-layer-sample" ||
    skip "could not combine sample helper architectures"
fi
# SwiftPM release/debug builds can record the build host MetalToolchain / Xcode toolchain LC_RPATH
# (e.g. .../MetalToolchain/mounts/<UUID>/Metal.xctoolchain/usr/lib/swift-6.2/macosx), which fails
# scripts/verify-bundle-load-commands.sh during Nightly/RC/Release signed-app verification.
if [[ -x "$strip_rpaths_tool" && ( -n "${CMUX_STRIP_TOOLCHAIN_RPATHS_TOOL:-}" || "$(uname -s)" == Darwin ) ]]; then
  "$strip_rpaths_tool" "$dest/cmux-remote-layer-sample" ||
    skip "could not strip toolchain rpaths from the sample helper"
fi
"$codesign_bin" --force --sign "$identity" --identifier cmux-remote-layer-sample --timestamp=none "$dest/cmux-remote-layer-sample" ||
  skip "could not sign the sample helper"
mkdir -p "$(dirname "$stamp")"
sha256_stdin < "$dest/cmux-remote-layer-sample" > "$stamp"
printf '%s\n' "$input_key" > "$key_file.tmp.$$" && mv -f "$key_file.tmp.$$" "$key_file"
echo "note: bundled the remote layer sample helper at $dest"
