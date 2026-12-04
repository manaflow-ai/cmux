#!/usr/bin/env bash
# PROOF ONLY (not for merge): build CCmuxAppFFI universal (arm64 + x86_64) the way app-ffi-release.yml now
# builds every release, link the package against that local xcframework instead of the arm64-only pin, and run
# the Release compile check for x86_64. Shows an x86_64 Release link passes once the published FFI is universal.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  pinned="$(awk '$1 == "26" { print $2 }' "$repo_root/scripts/ci/xcode-pins.txt")"
  export DEVELOPER_DIR="/Applications/Xcode_${pinned}.app/Contents/Developer"
fi
echo "proof: DEVELOPER_DIR=$DEVELOPER_DIR"
cd "$repo_root/cmux-tui"
rustup target add aarch64-apple-darwin x86_64-apple-darwin
out="$repo_root/.build/proof-app-ffi"
rm -rf "$out"
CMUX_APP_FFI_ARCHS=arm64,x86_64 CMUX_APP_FFI_OUT="$out" ../scripts/cmux-next/build-app-ffi.sh
lib="$out/CCmuxAppFFI.xcframework/macos-arm64_x86_64/libcmux_app_ffi.dylib"
echo "proof: FFI slice archs: $(lipo -archs "$lib")"
pkg="$repo_root/Packages/macOS/CmuxNext"
rm -rf "$pkg/ProofFFI"; mkdir -p "$pkg/ProofFFI"
cp -R "$out/CCmuxAppFFI.xcframework" "$pkg/ProofFFI/"
python3 - "$pkg/Package.swift" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p).read()
new, n = re.subn(r'let appFFI: Target = \.binaryTarget\(\s*name: "CCmuxAppFFI",\s*url: appFFIPin\.url,\s*checksum: appFFIPin\.checksum\s*\)',
                 'let appFFI: Target = .binaryTarget(name: "CCmuxAppFFI", path: "ProofFFI/CCmuxAppFFI.xcframework")', s)
assert n == 1, "Package.swift appFFI block not found"
open(p, "w").write(new)
PY
echo "proof: Package.swift links ProofFFI/CCmuxAppFFI.xcframework (universal)"
[[ "${1:-}" == --prep-only ]] && exit 0
exec "$repo_root/scripts/cmux-next/check-release-compile.sh" --archs x86_64
