#!/bin/bash
# Builds the iPhone Cable helper into OUT (default .build/iphone-coredevice): `cmux-iphone-cable` (Helper/main.swift
# with CmuxNextPhone's CablePacing.swift, the run timing its Cable tests cover) and, beside it, the shim it loads,
# `libIPhoneCoreDeviceShim.dylib` (Shim/). Needs only an Xcode toolchain: the shim
# compiles against the hand-written interfaces in Stubs/ and binds to the installed CoreDevice when the helper loads it
# (-undefined dynamic_lookup), so the build Mac's own CoreDevice version does not matter.
#   build.sh [OUT]          CODESIGN_IDENTITY (default "-", ad hoc) signs both; a real identity adds the hardened
#                           runtime, whose library validation then takes the shim (same team) and CoreDevice (Apple's).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="${1:-$here/.build/iphone-coredevice}"
identity="${CODESIGN_IDENTITY:--}"
min_macos="${CMUX_IPHONE_CABLE_MIN_MACOS:-14.0}"
mkdir -p "$out" "$out/module-cache"
xcrun swiftc --version
xcrun swiftc -emit-library -O -swift-version 5 -target "arm64-apple-macos$min_macos" \
  -module-name IPhoneCoreDeviceShim -I "$here/Stubs" -module-cache-path "$out/module-cache" \
  -Xlinker -undefined -Xlinker dynamic_lookup \
  -Xlinker -install_name -Xlinker @rpath/libIPhoneCoreDeviceShim.dylib \
  -o "$out/libIPhoneCoreDeviceShim.dylib" "$here/Shim/IPhoneCoreDeviceShim.swift"
xcrun swiftc -O -swift-version 5 -target "arm64-apple-macos$min_macos" -module-cache-path "$out/module-cache" \
  -o "$out/cmux-iphone-cable" "$here/Helper/main.swift" \
  "$here/../../Packages/macOS/CmuxNext/Sources/CmuxNextPhone/Drivers/Cable/CablePacing.swift"
rm -rf "$out/module-cache"
# Ad hoc signatures carry no team, so library validation (the hardened runtime's) would refuse the ad hoc shim.
runtime=(); [[ "$identity" == "-" ]] || runtime=(--options runtime)
for binary in "$out/libIPhoneCoreDeviceShim.dylib" "$out/cmux-iphone-cable"; do
  codesign --force ${runtime[@]+"${runtime[@]}"} --timestamp=none --sign "$identity" "$binary"
done
# The CoreDevice symbols the shim binds at load: check-symbols.sh compares them with an installed Xcode's.
nm -u "$out/libIPhoneCoreDeviceShim.dylib" > "$out/shim-undefined.txt"
ls -la "$out"
