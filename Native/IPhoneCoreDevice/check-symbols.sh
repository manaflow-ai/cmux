#!/bin/bash
# Lists every CoreDevice (and CoreDeviceUtilities) symbol the built shim needs that this Mac's Xcode CoreDevice does not export, and exits 1 when
# there is one: that Xcode can't load the shim, so Cable would say it is unavailable there. Reads binaries only; runs
# nothing. Exits 0 with a note on a Mac without Xcode's CoreDevice (nothing to check against).
#   check-symbols.sh SHIM_DYLIB
set -euo pipefail
shim="$1"
pf=/Library/Developer/PrivateFrameworks
if [[ ! -e "$pf/CoreDevice.framework/Versions/A/CoreDevice" ]]; then
  echo "check-symbols: no Xcode CoreDevice on this Mac; nothing to check" >&2
  exit 0
fi
exports="$(mktemp)"; missing="$(mktemp)"; trap 'rm -f "$exports" "$missing"' EXIT
for bin in "$pf/CoreDevice.framework/Versions/A/CoreDevice" \
           "$pf/CoreDeviceUtilities.framework/Versions/A/CoreDeviceUtilities"; do
  nm -gU "$bin" | awk '{print $3}'
done | sort -u > "$exports"
nm -u "$shim" | grep -E '^_\$s(10CoreDevice|19CoreDevice(Protocols|Utilities))' | sort -u | comm -23 - "$exports" > "$missing" || true
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$pf/CoreDevice.framework/Resources/Info.plist" 2>/dev/null || echo unknown)"
if [[ -s "$missing" ]]; then
  echo "check-symbols: CoreDevice $version lacks $(wc -l < "$missing" | tr -d ' ') symbol(s) the shim needs:" >&2
  xcrun swift-demangle < "$missing" >&2 || cat "$missing" >&2
  exit 1
fi
echo "check-symbols: CoreDevice $version exports every symbol the shim needs"
