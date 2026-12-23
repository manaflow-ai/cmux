#!/bin/bash
# Build the cmux iPhone driver runner for real phones, then sign it on this Mac for development.
#
#   build.sh [--host SSH_HOST] [--out DIR] [--profile UUID] [--device UDID ...]
#
# 1. Builds unsigned (`xcodebuild build-for-testing`, generic iOS device, CODE_SIGNING_ALLOWED=NO) from a
#    generated project (xcodegen). With --host, the build runs on that Mac over ssh (a Mac that refuses local
#    builds hands the build to one that takes them) and the products come back with rsync.
# 2. Gives the generated runner app the host's icon and home-screen name (brand_runner.py): Xcode makes it from
#    the stock XCTRunner template, which would show as a generic test runner.
# 3. Signs every bundle on this Mac (sign.py): this keychain's Apple Development identity and a development
#    profile whose app id is the team wildcard (7WLXT3NR37.*) and that names each --device.
# Prints the .xctestrun path on its last line; run.sh starts it on a phone.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd -P)"
out="${HOME}/Library/Caches/cmux-phone-driver/build"
profile="" host=""
devices=()
while (($#)); do
  case "$1" in
    --host) host="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    --profile) profile="$2"; shift 2 ;;
    --device) devices+=(--device "$2"); shift 2 ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    *) echo "build.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

build_cmd='cd "$1" && export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer PATH="$HOME/.local/bin:/opt/homebrew/bin:$PATH" &&
  xcodegen generate --quiet &&
  xcodebuild build-for-testing -project CmuxPhoneDriver.xcodeproj -scheme CmuxPhoneDriverRunner \
    -destination "generic/platform=iOS" -derivedDataPath "$2" CODE_SIGNING_ALLOWED=NO -quiet'

mkdir -p "$out"
if [[ -n "$host" ]]; then
  remote_src="/tmp/cmux-phone-driver-src" remote_dd="/tmp/cmux-phone-driver-dd"
  rsync -a --delete --exclude '*.xcodeproj' "$here/" "$host:$remote_src/" >&2
  ssh "$host" "bash -c '$build_cmd' _ $remote_src $remote_dd" >&2
  rm -rf "$out/Build/Products"
  mkdir -p "$out/Build"
  rsync -a "$host:$remote_dd/Build/Products" "$out/Build/" >&2
else
  bash -c "$build_cmd" _ "$here" "$out" >&2
fi

xctestrun="$(ls -t "$out"/Build/Products/*.xctestrun | head -1)"
python3 -I "$here/scripts/brand_runner.py" --products "$out/Build/Products" >&2
python3 -I "$here/scripts/sign.py" --products "$out/Build/Products" ${profile:+--profile "$profile"} ${devices[@]+"${devices[@]}"} >&2
echo "$xctestrun"
