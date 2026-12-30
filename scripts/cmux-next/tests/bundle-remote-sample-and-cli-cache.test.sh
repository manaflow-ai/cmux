#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/bundle-remote-cli-cache.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# ---- Test 1: bundle-remote-layer-sample.sh ----
fixture="$tmp/repo"
pkg="$fixture/Packages/Shared/CmuxRemoteLayerKit"
mkdir -p "$fixture/scripts/cmux-next" "$pkg/Sources" "$tmp/bin" "$tmp/build/cmux.app" "$tmp/temp"
cp "$repo_root/scripts/cmux-next/bundle-remote-layer-sample.sh" "$fixture/scripts/cmux-next/"
chmod +x "$fixture/scripts/cmux-next/bundle-remote-layer-sample.sh"
printf '// Package.swift v1\n' >"$pkg/Package.swift"
printf 'print("hello")\n' >"$pkg/Sources/main.swift"

log="$tmp/calls.log"
: >"$log"

cat >"$tmp/bin/xcrun" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "swift" && "\${2:-}" == "--version" ]]; then
  echo "Apple Swift version 6.1"
  exit 0
fi
echo "xcrun \$*" >>"$log"
scratch=""
arch="arm64"
cfg="debug"
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    -c) cfg="\$2"; shift 2 ;;
    --scratch-path) scratch="\$2"; shift 2 ;;
    --arch) arch="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "\$scratch/\$arch-apple-macosx/\$cfg"
printf '#!/bin/sh\necho %s\n' "\$arch" >"\$scratch/\$arch-apple-macosx/\$cfg/cmux-remote-layer-sample"
chmod +x "\$scratch/\$arch-apple-macosx/\$cfg/cmux-remote-layer-sample"
EOF

cat >"$tmp/bin/lipo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == -create && "$4" == -output ]]
cat "$2" "$3" > "$5"
chmod +x "$5"
EOF
chmod +x "$tmp/bin/lipo"

cat >"$tmp/bin/strip-rpaths" <<EOF
#!/usr/bin/env bash
set -euo pipefail
echo "strip-rpaths \$*" >>"$log"
EOF

cat >"$tmp/bin/codesign" <<EOF
#!/usr/bin/env bash
set -euo pipefail
echo "codesign \$*" >>"$log"
EOF
chmod +x "$tmp/bin/xcrun" "$tmp/bin/strip-rpaths" "$tmp/bin/codesign"

assert_count() {
  local pattern="$1" want="$2" label="$3"
  local got
  got="$(grep -c "^$pattern " "$log" || true)"
  if [[ "$got" -ne "$want" ]]; then
    echo "FAIL [$label]: expected $want '$pattern' calls, got $got" >&2
    cat "$log" >&2
    exit 1
  fi
}

run_sample() {
  : >"$log"
  env TARGET_BUILD_DIR="$tmp/build" WRAPPER_NAME="cmux.app" TARGET_TEMP_DIR="$tmp/temp" \
    SRCROOT="$fixture" CONFIGURATION="${SAMPLE_CFG:-Debug}" \
    PRODUCT_BUNDLE_IDENTIFIER="${SAMPLE_BUNDLE_ID:-com.cmuxterm.app.debug}" ARCHS="${SAMPLE_ARCHS:-arm64}" \
    EXPANDED_CODE_SIGN_IDENTITY="${SAMPLE_ID:-AppleDev}" \
    CMUX_REMOTE_LAYER_SAMPLE_ALLOW_NON_DARWIN=1 \
    CMUX_LIPO="$tmp/bin/lipo" CMUX_XCRUN="$tmp/bin/xcrun" CMUX_STRIP_TOOLCHAIN_RPATHS_TOOL="$tmp/bin/strip-rpaths" CMUX_CODESIGN="$tmp/bin/codesign" \
    bash "$fixture/scripts/cmux-next/bundle-remote-layer-sample.sh" >/dev/null
}

# 1a. Cold build invokes swift build + strip-toolchain-rpaths + codesign (strip before codesign).
run_sample
assert_count xcrun 1 "sample cold"
assert_count strip-rpaths 1 "sample cold"
assert_count codesign 1 "sample cold"
strip_line="$(grep -n "^strip-rpaths " "$log" | head -1 | cut -d: -f1)"
sign_line="$(grep -n "^codesign " "$log" | head -1 | cut -d: -f1)"
[[ "$strip_line" -lt "$sign_line" ]] || { echo "FAIL: strip-rpaths must run before codesign"; cat "$log" >&2; exit 1; }
[[ -x "$tmp/build/cmux.app/Contents/Library/RemoteLayerSample/cmux-remote-layer-sample" ]]
[[ -f "$tmp/temp/bundle-remote-layer-sample.stamp" ]]
# The executable carries the package's Info.plist (CMUXHelperBackground), bound by its signature.
grep -q -- "-Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker $pkg/RemoteLayerSample-Info.plist" "$log" ||
  { echo "FAIL: swift build did not embed RemoteLayerSample-Info.plist" >&2; cat "$log" >&2; exit 1; }
if grep -q -- "-Osize" "$log"; then
  echo "FAIL [sample debug]: Debug build should not pass -Osize" >&2
  cat "$log" >&2
  exit 1
fi
grep -q -- "--identifier cmux-remote-layer-sample" "$log" ||
  { echo "FAIL: codesign did not keep the identifier" >&2; exit 1; }
grep -q "<key>CMUXHelperBackground</key>" "$repo_root/Packages/Shared/CmuxRemoteLayerKit/RemoteLayerSample-Info.plist" ||
  { echo "FAIL: the sample's Info.plist does not declare CMUXHelperBackground" >&2; exit 1; }

# 1b. Warm unchanged rebuild skips swift build, strip-rpaths, and codesign.
run_sample
assert_count xcrun 0 "sample warm"
assert_count strip-rpaths 0 "sample warm"
assert_count codesign 0 "sample warm"

# 1c. Editing a source file invalidates cache and rebuilds + strips + re-signs.
printf '// edit\n' >>"$pkg/Sources/main.swift"
run_sample
assert_count xcrun 1 "sample source edit"
assert_count strip-rpaths 1 "sample source edit"
assert_count codesign 1 "sample source edit"

# 1d. Changing signing identity invalidates cache and rebuilds + re-signs.
SAMPLE_ID="DeveloperID" run_sample
assert_count xcrun 1 "sample sign id change"
assert_count codesign 1 "sample sign id change"

# 1e. Deleting destination binary triggers rebuild.
rm -rf "$tmp/build/cmux.app/Contents/Library/RemoteLayerSample"
SAMPLE_ID="DeveloperID" run_sample
assert_count xcrun 1 "sample missing output"
assert_count codesign 1 "sample missing output"

# 1f. A Release build (Nightly, RC, stable) bundles it too, built with SwiftPM's release configuration, and its
# bundle id does not matter: a Nightly user has the sample to open.
SAMPLE_CFG="Release" SAMPLE_ID="DeveloperID" SAMPLE_BUNDLE_ID="com.cmuxterm.app.nightly" run_sample
assert_count xcrun 1 "sample release"
assert_count codesign 1 "sample release"
grep -q -- "-c release" "$log" || { echo "FAIL [sample release]: not built with -c release" >&2; cat "$log" >&2; exit 1; }
grep -q -- "-Xswiftc -Osize" "$log" || { echo "FAIL [sample release]: missing -Xswiftc -Osize" >&2; cat "$log" >&2; exit 1; }
grep -q -- "-Xlinker -dead_strip" "$log" || { echo "FAIL [sample release]: missing -Xlinker -dead_strip" >&2; cat "$log" >&2; exit 1; }
[[ -x "$tmp/build/cmux.app/Contents/Library/RemoteLayerSample/cmux-remote-layer-sample" ]]

# A universal release must replace a warm arm64 helper before the Intel bundle is thinned.
sample="$tmp/build/cmux.app/Contents/Library/RemoteLayerSample/cmux-remote-layer-sample"
SAMPLE_CFG=Release SAMPLE_ID=DeveloperID SAMPLE_ARCHS="arm64 x86_64" run_sample
grep -qx 'echo arm64' "$sample"
grep -qx 'echo x86_64' "$sample" || { echo "FAIL: missing Intel helper slice" >&2; exit 1; }
assert_count codesign 1 "universal sample"
SAMPLE_CFG=Release SAMPLE_ID=DeveloperID SAMPLE_ARCHS="arm64 x86_64" run_sample
assert_count xcrun 0 "universal sample warm"

# 1g. Switching back to Debug rebuilds (the configuration is part of the input key).
SAMPLE_ID="DeveloperID" run_sample
assert_count xcrun 1 "sample config change"
grep -q -- "-c debug" "$log"

# 1h. CMUX_NEXT_SKIP_REMOTE_LAYER_SAMPLE=1 removes destination and clears input key.
CMUX_NEXT_SKIP_REMOTE_LAYER_SAMPLE=1 run_sample
[[ ! -e "$tmp/build/cmux.app/Contents/Library/RemoteLayerSample" ]]
[[ ! -e "$tmp/temp/remote-layer-sample.input-key" ]]

# ---- Test 2: bundle-cli-resources.sh code-mode.tar.xz cache ----
cli_build="$tmp/cli-build"
cli_temp="$tmp/cli-temp"
mkdir -p "$cli_build/cmux.app/Contents/Resources" "$cli_temp"
pack_log="$tmp/pack.log"
: >"$pack_log"

real_py="$(command -v python3)"
cat >"$tmp/bin/python3" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    *pack-code-mode.py) echo "pack-code-mode" >>"$pack_log" ;;
    *compact-json.py) echo "compact-json" >>"$pack_log" ;;
  esac
done
exec "$real_py" "\$@"
EOF
chmod +x "$tmp/bin/python3"

run_cli() {
  : >"$pack_log"
  env PATH="$tmp/bin:$PATH" \
    TARGET_BUILD_DIR="$cli_build" UNLOCALIZED_RESOURCES_FOLDER_PATH="cmux.app/Contents/Resources" \
    TARGET_TEMP_DIR="$cli_temp" SRCROOT="$repo_root" \
    bash "$repo_root/scripts/cmux-next/bundle-cli-resources.sh" >/dev/null
}

# 2a. Cold build runs compact-json (3x) + pack-code-mode (1x) and populates cache.
run_cli
[[ "$(grep -c "^pack-code-mode$" "$pack_log" || true)" -eq 1 ]]
[[ "$(grep -c "^compact-json$" "$pack_log" || true)" -eq 3 ]]
[[ -s "$cli_build/cmux.app/Contents/Resources/code-mode.tar.xz" ]]

# 2b. Warm rebuild skips compact-json (0x) and pack-code-mode (0x).
run_cli
[[ "$(grep -c "^pack-code-mode$" "$pack_log" || true)" -eq 0 ]]
[[ "$(grep -c "^compact-json$" "$pack_log" || true)" -eq 0 ]]
[[ -s "$cli_build/cmux.app/Contents/Resources/code-mode.tar.xz" ]]

# 2c. Removing destination tarball restores it from cache with 0 pack-code-mode calls.
rm -f "$cli_build/cmux.app/Contents/Resources/code-mode.tar.xz"
run_cli
[[ "$(grep -c "^pack-code-mode$" "$pack_log" || true)" -eq 0 ]]
[[ -s "$cli_build/cmux.app/Contents/Resources/code-mode.tar.xz" ]]

echo "PASS: bundle-remote-sample-and-cli-cache.test.sh"
