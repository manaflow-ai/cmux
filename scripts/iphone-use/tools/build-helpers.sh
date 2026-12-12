#!/bin/bash
# Build the judge's two Mac helpers into OUT (default /tmp/iphone-use/judge/bin):
#   simdrive  the app's own simulator stack (CmuxNextPhone's SimulatorKit HID and CoreSimulator accessibility
#             bridge, compiled from the package sources with tools/simdrive's stubs and a JSON-lines main)
#   ocr       Vision text recognition for drivers with no accessibility tree
#
#   build-helpers.sh [--host SSH_HOST] [OUT]
#
# --host compiles on another Mac over ssh and copies the binaries back (for a Mac whose PATH guard refuses local
# compiles). Nothing here builds the app.
set -euo pipefail
host=""
if [[ "${1:-}" == "--host" ]]; then host="$2"; shift 2; fi
out="${1:-/tmp/iphone-use/judge/bin}"
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
phone="$repo/Packages/macOS/CmuxNext/Sources/CmuxNextPhone"
compat="$repo/Packages/macOS/CmuxNext/Sources/CmuxNextCompat"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/simdrive" "$stage/ocr" "$out"
for f in Live/ObjCPrivateCalls Live/SimulatorKitRuntime Live/SimulatorHIDTransport Live/SimulatorHIDSending \
         Live/SimulatorKitHID Live/SimulatorKitHID+Accessibility Live/SimulatorScreenSource \
         Live/SimulatorAccessibilityBridge Live/PhoneTouch Live/PhoneKeyStroke SimulatorAccessibilityTree \
         PhoneElement PhoneRect PhoneKey; do
  cp "$phone/$f.swift" "$stage/simdrive/"
done
cp "$compat/Mutex.swift" "$compat/CheckedKVC.swift" "$stage/simdrive/"
cp "$here/simdrive/"*.swift "$stage/simdrive/"
# One module: drop the package's module imports and access-level imports.
sed -i '' -e '/^import CmuxNextCompat$/d' -e 's/^public import /import /' "$stage/simdrive/"*.swift
cp "$here/ocr/main.swift" "$stage/ocr/"
build='cd "$1" && xcrun swiftc -swift-version 6 -O -o simdrive/simdrive simdrive/*.swift && xcrun swiftc -O -o ocr/ocr ocr/main.swift'
if [[ -n "$host" ]]; then
  remote="/tmp/cmux-judge-helpers-$$"
  ssh "$host" "rm -rf $remote && mkdir -p $remote"
  scp -q -r "$stage/simdrive" "$stage/ocr" "$host:$remote/"
  ssh "$host" "bash -c '$build' _ $remote"
  scp -q "$host:$remote/simdrive/simdrive" "$host:$remote/ocr/ocr" "$out/"
  ssh "$host" "rm -rf $remote"
else
  bash -c "$build" _ "$stage"
  cp "$stage/simdrive/simdrive" "$stage/ocr/ocr" "$out/"
fi
echo "built $out/simdrive $out/ocr"
