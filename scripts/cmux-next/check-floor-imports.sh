#!/usr/bin/env bash
# A built cmux app imports no system symbol the oldest macOS at hand lacks (check-floor-imports.py says why: the 27.2
# SDK compiles APIs macOS 26 does not have at the macOS 14 floor, and the app then dies at launch there).
#
#   scripts/cmux-next/check-floor-imports.sh APP [MORE PATHS...]
#
# Against the oldest macOS SDK installed (/Applications/Xcode*.app) when it is older than the selected Xcode's SDK, and
# against this Mac's own OS when it is older than that SDK. Neither older: nothing to check, and it says so. reload.sh
# runs it on every build: under CI (CI=true) a missing symbol fails the build; locally it warns.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
[ "$#" -ge 1 ] || { echo "usage: check-floor-imports.sh APP [PATH...]" >&2; exit 2; }
paths=("$@")
app="$1"
products="$(dirname "$app")/PackageFrameworks"
[ -d "$products" ] && paths+=("$products")

major_minor() { printf '%s\n' "$1" | awk -F. '{printf "%d%03d\n", $1, $2}'; }
build_sdk="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)"
[ -n "$build_sdk" ] || { echo "check-floor-imports: no macOS SDK selected; skipped"; exit 0; }
build_key="$(major_minor "$build_sdk")"

oldest="" oldest_key=""
for sdk in /Applications/Xcode*.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX[0-9]*.sdk; do
  [ -d "$sdk" ] || continue
  version="$(basename "$sdk" .sdk)"; version="${version#MacOSX}"
  key="$(major_minor "$version")"
  if [ "$key" -lt "$build_key" ] && { [ -z "$oldest_key" ] || [ "$key" -lt "$oldest_key" ]; }; then
    oldest="$sdk" oldest_key="$key"
  fi
done

rc=0 ran=0
if [ -n "$oldest" ]; then
  ran=1
  python3 -I "$here/check-floor-imports.py" --floor-sdk "$oldest" "${paths[@]}" || rc=$?
fi
os_version="$(sw_vers -productVersion 2>/dev/null || echo 0)"
if [ "$(major_minor "$os_version")" -lt "$build_key" ]; then
  ran=1
  python3 -I "$here/check-floor-imports.py" "${paths[@]}" || { r=$?; [ "$rc" -ne 0 ] || rc=$r; }
fi
if [ "$ran" -eq 0 ]; then
  echo "check-floor-imports: neither an SDK nor this OS ($os_version) is older than the build's SDK $build_sdk; nothing to check here"
  exit 0
fi
if [ "$rc" -eq 1 ] && [ "${CI:-}" != true ]; then
  echo "warning: check-floor-imports: this build imports system symbols an older macOS lacks (above); it will not launch there" >&2
  exit 0
fi
exit "$rc"
