#!/bin/bash
# Build the iPhone cable shim and its probe host into OUT (default .build/iphone-coredevice). Needs only an Xcode
# toolchain: the shim compiles against the hand-written interfaces in Stubs/ and binds to the installed CoreDevice at
# load time (-undefined dynamic_lookup), so the build Mac's own CoreDevice version does not matter.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="${1:-$here/.build/iphone-coredevice}"
mkdir -p "$out" "$out/module-cache"
xcrun swiftc --version
# The AVConference negotiator bridge is plain Objective-C reached through the runtime; compile it and let Swift see
# its C functions through the bridging header. It links nothing from the private framework (dynamic_lookup covers the
# runtime calls), so the build Mac still needs no AVConference.
xcrun clang -c -O2 -arch arm64 -mmacosx-version-min=14.0 -fobjc-arc \
  -o "$out/AVCBridge.o" "$here/Shim/AVCBridge.m"
xcrun swiftc -emit-library -O -swift-version 5 -target arm64-apple-macos14.0 \
  -module-name IPhoneCoreDeviceShim -I "$here/Stubs" -module-cache-path "$out/module-cache" \
  -import-objc-header "$here/Shim/AVCBridge.h" \
  -Xlinker -undefined -Xlinker dynamic_lookup \
  -Xlinker -install_name -Xlinker @rpath/libIPhoneCoreDeviceShim.dylib \
  -framework Foundation \
  -o "$out/libIPhoneCoreDeviceShim.dylib" "$here/Shim/IPhoneCoreDeviceShim.swift" "$out/AVCBridge.o"
xcrun clang -O2 -arch arm64 -mmacosx-version-min=14.0 -framework CoreFoundation \
  -o "$out/iu-coredevice-probe" "$here/Probe/iu-coredevice-probe.c"
codesign --force --sign - "$out/libIPhoneCoreDeviceShim.dylib"
codesign --force --sign - "$out/iu-coredevice-probe"
nm -u "$out/libIPhoneCoreDeviceShim.dylib" > "$out/shim-undefined.txt"
ls -la "$out"
