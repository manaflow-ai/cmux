#!/bin/bash
# Lists every CoreDevice symbol the built shim needs that this Mac's Xcode CoreDevice does not export (empty output:
# this Mac can load the shim). Reads binaries only; runs nothing.
#   check-symbols.sh SHIM_DYLIB
set -euo pipefail
shim="$1"
pf=/Library/Developer/PrivateFrameworks
exports="$(mktemp)"; trap 'rm -f "$exports"' EXIT
for bin in "$pf/CoreDevice.framework/Versions/A/CoreDevice" \
           "$pf/CoreDeviceUtilities.framework/Versions/A/CoreDeviceUtilities" \
           "$pf/CoreDevice.framework/Versions/A/Frameworks/CoreDeviceMediaStreamSupport.framework/Versions/A/CoreDeviceMediaStreamSupport"; do
  nm -gU "$bin" | awk '{print $3}'
done | sort -u > "$exports"
nm -u "$shim" | grep -E '^_\$s(10CoreDevice|19CoreDeviceProtocols|28CoreDeviceMediaStreamSupport)' | sort -u | comm -23 - "$exports"
