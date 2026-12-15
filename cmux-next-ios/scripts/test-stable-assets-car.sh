#!/usr/bin/env bash
# Test of stable-assets-car.sh on a Mac with Xcode: compile the app's asset
# catalog (cmux-next-ios/AppIcon.icon + App/Assets.xcassets) twice with actool, the way an
# archive does, and check that
#   1. the second Assets.car is byte-identical to the first after the script,
#   2. a change of key part stores a new entry instead of reusing,
#   3. a cached file whose renditions differ is not reused.
# Prints whether the two raw actool outputs differed (the problem it fixes).
#
# Usage: cmux-next-ios/scripts/test-stable-assets-car.sh
set -euo pipefail

# actool is Xcode's: on Linux (the changed-test job runs every edited test there) there is nothing to
# compile. The ios-stable-assets-car fleet step (ci/steps.d/ios-stable-assets-car.toml) runs it on a Mac.
if [[ "$(uname -s)" != Darwin ]] || ! command -v xcrun >/dev/null 2>&1; then
  echo "SKIP: needs Xcode's actool on a Mac; the ios-stable-assets-car fleet step runs it"
  exit 0
fi

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(git -C "$script_dir" rev-parse --show-toplevel)
ios="$repo/cmux-next-ios"
tool="$script_dir/stable-assets-car.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

target=$(awk '/^  deploymentTarget:/ { getline; gsub(/[^0-9.]/, ""); print; exit }' "$ios/project.yml")
[[ -n "$target" ]] || fail "no iOS deployment target in project.yml"
echo "actool: $(xcrun actool --version 2>/dev/null | tr -d ' \n\t' | head -c 200)"

compile() {  # <app dir>
  mkdir -p "$1"
  xcrun actool --compile "$1" --platform iphoneos --minimum-deployment-target "$target" \
    --target-device iphone --target-device ipad --app-icon AppIcon \
    --output-partial-info-plist "$1.partial.plist" --output-format human-readable-text \
    --notices --warnings --errors \
    "$ios/AppIcon.icon" "$ios/App/Assets.xcassets" > "$1.actool.log" 2>&1 \
    || { cat "$1.actool.log"; fail "actool failed"; }
  [[ -f "$1/Assets.car" ]] || { cat "$1.actool.log"; fail "actool made no Assets.car"; }
}

cache="$tmp/cache"
compile "$tmp/a.app"
compile "$tmp/b.app"
if cmp -s "$tmp/a.app/Assets.car" "$tmp/b.app/Assets.car"; then
  echo "raw actool outputs: identical (nothing to fix on this toolchain)"
else
  echo "raw actool outputs: differ in $(cmp -l "$tmp/a.app/Assets.car" "$tmp/b.app/Assets.car" 2>/dev/null | wc -l | tr -d ' ') bytes"
fi

out=$("$tool" "$tmp/a.app" "$cache" key=one); echo "a: $out"
[[ $out == "assets.car: stored "* ]] || fail "first build should store, got: $out"
out=$("$tool" "$tmp/b.app" "$cache" key=one); echo "b: $out"
[[ $out == "assets.car: reused "* ]] || fail "second build should reuse, got: $out"
cmp -s "$tmp/a.app/Assets.car" "$tmp/b.app/Assets.car" || fail "Assets.car differs after reuse"
echo "1. reuse: byte-identical"

compile "$tmp/c.app"
out=$("$tool" "$tmp/c.app" "$cache" key=two); echo "c: $out"
[[ $out == "assets.car: stored "* ]] || fail "another key should store, got: $out"
echo "2. other key: stored, not reused"

# A catalog with other renditions under key=one: drop the launch image.
cp -R "$ios/App/Assets.xcassets" "$tmp/other.xcassets"
rm -rf "$tmp/other.xcassets/LaunchMark.imageset"
mkdir -p "$tmp/d.app"
xcrun actool --compile "$tmp/d.app" --platform iphoneos --minimum-deployment-target "$target" \
  --target-device iphone --target-device ipad --app-icon AppIcon \
  --output-partial-info-plist "$tmp/d.partial.plist" \
  "$ios/AppIcon.icon" "$tmp/other.xcassets" > "$tmp/d.actool.log" 2>&1 || { cat "$tmp/d.actool.log"; fail "actool failed"; }
before=$(shasum -a 256 < "$tmp/d.app/Assets.car")
out=$("$tool" "$tmp/d.app" "$cache" key=one); echo "d: $out"
[[ $out == "assets.car: stored "* ]] || fail "other renditions under one key should replace the entry, got: $out"
[[ $(shasum -a 256 < "$tmp/d.app/Assets.car") == "$before" ]] || fail "the fresh Assets.car was replaced"
echo "3. other renditions: fresh file kept"
echo "PASS"
