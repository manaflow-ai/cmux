#!/usr/bin/env bash
# Xcode "Bundle iPhone Cable helper" phase for cmux-next: builds `cmux-iphone-cable` and the CoreDevice shim it loads
# (Native/IPhoneCoreDevice/build.sh: swiftc against hand-written interfaces, no Xcode CoreDevice needed to build) into
# Contents/Resources/bin, where CableHelperProcess finds them. The release signing step signs every Mach-O in
# Resources/bin with the app's team, which the helper's library validation needs for the shim.
#
# Fails soft: a build without the helper is still a valid build; iPhone Use then says Cable is unavailable and
# Automatic uses Bluetooth. CMUX_NEXT_REQUIRE_IPHONE_CABLE=1 turns a failed helper build into an error.
set -euo pipefail

repo_root="${SRCROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
dest_dir="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}/bin"
work="${TARGET_TEMP_DIR:-${TMPDIR:-/tmp}}/iphone-cable-helper"
stamp="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/bundle-iphone-cable-helper.stamp"
rm -f "$stamp" "$dest_dir/cmux-iphone-cable" "$dest_dir/libIPhoneCoreDeviceShim.dylib"

skip() {
  if [[ "${CMUX_NEXT_REQUIRE_IPHONE_CABLE:-}" == 1 ]]; then
    echo "error: the iPhone Cable helper did not build: $1" >&2
    exit 1
  fi
  echo "warning: the iPhone Cable helper is not bundled ($1); iPhone Use offers Bluetooth only in this build" >&2
  mkdir -p "$(dirname "$stamp")"
  printf 'skipped\n' > "$stamp"
  exit 0
}

case " ${ARCHS:-arm64} " in
  *" arm64 "*) ;;
  *) skip "it is built for arm64 only, this build is ${ARCHS:-}" ;;
esac
rm -rf "$work"; mkdir -p "$(dirname "$work")"
identity="${EXPANDED_CODE_SIGN_IDENTITY:-}"
[[ -n "$identity" ]] || identity="-"
if ! CODESIGN_IDENTITY="$identity" "$repo_root/Native/IPhoneCoreDevice/build.sh" "$work" > "$work.log" 2>&1; then
  tail -20 "$work.log" >&2 || true
  skip "Native/IPhoneCoreDevice/build.sh failed"
fi
mkdir -p "$dest_dir"
cp -f "$work/cmux-iphone-cable" "$work/libIPhoneCoreDeviceShim.dylib" "$dest_dir/"
chmod 755 "$dest_dir/cmux-iphone-cable"
mkdir -p "$(dirname "$stamp")"
printf 'completed\n' > "$stamp"
echo "bundled cmux-iphone-cable and its shim into $dest_dir"
