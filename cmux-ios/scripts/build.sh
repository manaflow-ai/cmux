#!/bin/bash
# Build the cmux iPhone app.
#
#   scripts/build.sh [--tag TAG] [--device | --simulator] [--derived-data DIR]
#
# --tag TAG     bundle id dev.cmux.mobile.TAG and home-screen name "cmux TAG", so it installs beside other builds
# --device      an unsigned arm64 device app (sign it with scripts/sign_and_install.py); the default
# --simulator   an arm64 simulator app
# Prints `app: PATH` on its last line.
set -euo pipefail
tag="" sdk=device dd=""
while (($#)); do
  case "$1" in
    --tag) tag="$2"; shift 2 ;;
    --device) sdk=device; shift ;;
    --simulator) sdk=simulator; shift ;;
    --derived-data) dd="$2"; shift 2 ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "build.sh: unknown option $1" >&2; exit 2 ;;
  esac
done
here="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$here"
dd="${dd:-$here/build/DerivedData}"
commit="$(git rev-parse HEAD 2>/dev/null || cat SOURCE_COMMIT 2>/dev/null || true)"
settings=("CMUX_SOURCE_COMMIT=$commit" "CURRENT_PROJECT_VERSION=${CMUX_BUILD_NUMBER:-1}")
if [[ -n "$tag" ]]; then
  settings+=("CMUX_TAG=.$tag" "CMUX_DISPLAY_NAME=cmux $tag")
fi
xcodegen generate -q
if [[ "$sdk" == device ]]; then
  destination='generic/platform=iOS' products=Debug-iphoneos
  settings+=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO)
else
  destination='generic/platform=iOS Simulator' products=Debug-iphonesimulator
  settings+=(CODE_SIGN_IDENTITY=- ARCHS=arm64 ONLY_ACTIVE_ARCH=YES)
fi
mkdir -p build
log="build/xcodebuild-$sdk.log"
if ! xcodebuild -project CmuxApp.xcodeproj -scheme CmuxApp -configuration Debug -destination "$destination" \
    -derivedDataPath "$dd" -skipPackagePluginValidation -skipMacroValidation "${settings[@]}" build >"$log" 2>&1; then
  grep -E '(error|warning: unre)' "$log" | sort -u | head -40
  echo "build.sh: xcodebuild failed (log $here/$log)" >&2
  exit 1
fi
echo "app: $dd/Build/Products/$products/CmuxApp.app"
