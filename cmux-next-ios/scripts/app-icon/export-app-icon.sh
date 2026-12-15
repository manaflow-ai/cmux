#!/usr/bin/env bash
# The iPhone app icon (cmux-next-ios/AppIcon.icon) and every image we hand to the App Store
# from it. Run on a Mac with Xcode 26 or later (Icon Composer's ictool, actool) and
# ImageMagick 7 (`magick`).
#
#   export-app-icon.sh layers   Rebuild the icon's two layers from the shared artwork, the one
#                               layer of the root AppIcon.icon (the Mac app's icon): pixels with
#                               alpha >= 200 are the chevron (Liquid Glass), the rest its glow.
#                               Laid back over each other they are that artwork, pixel for pixel.
#   export-app-icon.sh check    Check that the layers still recompose to the shared artwork and
#                               that the marketing icon has no alpha channel. Writes nothing.
#   export-app-icon.sh export   Write cmux-next-ios/AppStoreReview/app-icon/ (README.md there
#                               says what each file is for).
#
# Usage: cmux-next-ios/scripts/app-icon/export-app-icon.sh layers|check|export
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
ios=$(cd "$here/../.." && pwd)
repo=$(cd "$ios/.." && pwd)
icon="$ios/AppIcon.icon"
shared="$repo/AppIcon.icon/Assets/cmux-icon-chevron 2.png"
out="$ios/AppStoreReview/app-icon"
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
ictool="$DEVELOPER_DIR/../Applications/Icon Composer.app/Contents/Executables/ictool"

fail() { echo "export-app-icon: $*" >&2; exit 1; }
command -v magick >/dev/null || fail "needs ImageMagick 7 (brew install imagemagick)"
[[ -x "$ictool" ]] || fail "no ictool at $ictool (Xcode 26 or later)"

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# The threshold between chevron and glow, as an alpha value out of 255.
core='a >= 200/255 - 1e-6'

split_layers() {  # <dir>: writes chevron.png and glow.png there
  magick "$shared" -channel RGBA -fx "$core ? u : 0" "$1/chevron.png"
  magick "$shared" -channel RGBA -fx "$core ? 0 : u" "$1/glow.png"
}

check_layers() {
  magick "$icon/Assets/glow.png" "$icon/Assets/chevron.png" -compose over -composite "$tmp/recomposed.png"
  local diff
  diff=$(magick compare -metric AE "$tmp/recomposed.png" "$shared" null: 2>&1 | awk '{print $1}')
  [[ "$diff" == 0 ]] || fail "the layers differ from the shared artwork in $diff pixels: run '$0 layers'"
  echo "layers: chevron + glow recompose to the shared artwork exactly"
}

# Compile the icon the way the app build does, and pull the flattened 1024 px renditions out.
flattened() {  # <dir>
  mkdir -p "$tmp/app" "$1"
  xcrun actool --compile "$tmp/app" --platform iphoneos --minimum-deployment-target 18.0 \
    --target-device iphone --target-device ipad --app-icon AppIcon \
    --output-partial-info-plist "$tmp/partial.plist" --errors --warnings \
    "$icon" > "$tmp/actool.log" 2>&1 || { cat "$tmp/actool.log"; fail "actool failed"; }
  xcrun clang -fobjc-arc -framework Foundation -framework ImageIO -framework CoreGraphics \
    "$here/carx.m" -o "$tmp/carx"
  mkdir -p "$tmp/car"
  "$tmp/carx" "$tmp/app/Assets.car" AppIcon1024x1024_ "$tmp/car" >/dev/null
  local look file
  for look in Any:light Dark:dark Tintable:tinted; do
    file=$(ls "$tmp/car"/AppIcon1024x1024_*"${look%%:*}"_* 2>/dev/null | head -1)
    [[ -n "$file" ]] || fail "actool made no ${look%%:*} 1024 px icon"
    # App Store Connect refuses an icon with an alpha channel; actool's is already opaque.
    magick "$file" -alpha off -strip "$1/AppStore-1024-${look##*:}.png"
  done
}

check_marketing() {  # <file>
  local channels
  channels=$(magick identify -format '%[channels]' "$1")
  [[ "$channels" == srgb* && "$channels" != srgba* ]] || fail "$1 has channels '$channels', not opaque sRGB"
  [[ $(magick identify -format '%wx%h' "$1") == 1024x1024 ]] || fail "$1 is not 1024 x 1024"
}

render() {  # <rendition> <px> <file>
  "$ictool" "$icon" --export-image --output-file "$3" --platform iOS --rendition "$1" \
    --width "$2" --height "$2" --scale 1 >/dev/null
}

case ${1:-} in
  layers)
    split_layers "$icon/Assets"
    check_layers
    ;;
  check)
    check_layers
    flattened "$tmp/flat"
    check_marketing "$tmp/flat/AppStore-1024-light.png"
    echo "marketing: 1024 x 1024, opaque sRGB, no alpha"
    ;;
  export)
    check_layers
    rm -rf "$out/appearances" "$out/sizes" "$out"/AppStore-1024-*.png
    mkdir -p "$out/appearances" "$out/sizes"
    flattened "$out"
    check_marketing "$out/AppStore-1024-light.png"
    # Each appearance as the system draws it on the Home Screen (masked, transparent corners).
    for r in Default:light Dark:dark TintedLight:tinted-light TintedDark:tinted-dark \
             ClearLight:clear-light ClearDark:clear-dark; do
      render "${r%%:*}" 1024 "$out/appearances/${r##*:}.png"
    done
    # Every size iOS shows the icon at (points x scale), light and dark.
    for s in 180:home-60pt@3x 120:home-60pt@2x 167:ipad-pro-83.5pt@2x 152:ipad-76pt@2x \
             120:spotlight-40pt@3x 80:spotlight-40pt@2x 87:settings-29pt@3x 58:settings-29pt@2x \
             60:notification-20pt@3x 40:notification-20pt@2x; do
      render Default "${s%%:*}" "$out/sizes/${s##*:}-light.png"
      render Dark "${s%%:*}" "$out/sizes/${s##*:}-dark.png"
    done
    echo "wrote $out"
    ;;
  *) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
