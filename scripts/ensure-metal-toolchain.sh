#!/usr/bin/env bash
set -euo pipefail

# Ghostty's Zig build invokes Apple's `metal` compiler for every macOS and iOS
# slice. Some Blacksmith images ship Xcode without the separately downloadable
# Metal Toolchain, so xcrun finds the tool name but the compiler fails at build
# time. Make the fallback self-healing and keep this a no-op on Linux.
if [[ "$(uname -s)" != "Darwin" ]]; then
  exit 0
fi

metal_ok() { xcrun --sdk macosx metal -v >/dev/null 2>&1; }

if metal_ok; then
  echo "Metal Toolchain is available"
  exit 0
fi

echo "Metal Toolchain is missing; downloading it for the selected Xcode..."
log="$(mktemp -t metal-download)"
xcodebuild -downloadComponent MetalToolchain 2>&1 | tee "$log" || true
if metal_ok; then
  echo "Metal Toolchain is ready"
  exit 0
fi

# Apple can serve a toolchain whose build differs from the Xcode build (seen:
# toolchain 27B47 for Xcode 27B48). The download then reports done, but Xcode
# does not register it, so `metal` still fails. Export the component, retag it
# with the Xcode build, and import it.
xcode_build="$(xcodebuild -version | awk '/Build version/ {print $3}')"
toolchain_build="$(sed -n 's/^Done downloading: Metal Toolchain \([^ .]*\).*/\1/p' "$log" | tail -1)"
echo "Metal Toolchain build ${toolchain_build:-unknown}, Xcode build ${xcode_build:-unknown}; importing it under the Xcode build"
export_dir="$(mktemp -d -t metal-export)"
xcodebuild -downloadComponent MetalToolchain -exportPath "$export_dir" 2>&1 | tail -3 || true
bundle="$(find "$export_dir" -maxdepth 1 -name '*.exportedBundle' -print -quit)"
if [[ -z "$bundle" ]]; then
  echo "error: Metal Toolchain export left no bundle in $export_dir" >&2
  exit 1
fi
metadata="$bundle/ExportMetadata.plist"
if [[ -n "$toolchain_build" && -n "$xcode_build" && "$toolchain_build" != "$xcode_build" && -f "$metadata" ]]; then
  sed -i '' -e "s/${toolchain_build}/${xcode_build}/g" "$metadata"
fi
xcodebuild -importComponent metalToolchain -importPath "$bundle" 2>&1 | tail -3 || true

if ! metal_ok; then
  echo "error: Metal Toolchain is still unavailable after download and import" >&2
  if [[ -f "$metadata" ]]; then
    plutil -p "$metadata" >&2 || true
  fi
  exit 1
fi
echo "Metal Toolchain is ready (imported)"
