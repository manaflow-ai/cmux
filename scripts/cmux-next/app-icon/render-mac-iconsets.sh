#!/usr/bin/env bash
# Renders the Mac app icon PNG sets in Assets.xcassets from AppIcon.icon (the
# Icon Composer icon the Mac and iPhone apps ship), so the PNG sets never drift
# from it:
#
#   AppIcon.appiconset          light and dark (macOS before 26, Finder previews)
#   AppIconLight, AppIconDark   the 1024 px light and dark images (image sets)
#   AppIcon-Debug.appiconset    light, with the DEV band (tagged dev builds)
#   AppIcon-Nightly.appiconset  light, with the NIGHTLY band
#   AppIcon-RC.appiconset       light, with the RC band
#
# Each PNG is the macOS icon grid: the rendered icon at 824 of 1024 px, centered,
# over a soft drop shadow. A channel set keeps its own band (rows 792 and down of
# its current 1024 px image, the band color and its bold sans label) over the new
# base, so a rerun leaves the bands as they are.
#
# Needs Xcode (Icon Composer's ictool) and ImageMagick 7 (`magick`).
# Usage: scripts/cmux-next/app-icon/render-mac-iconsets.sh   (from the repo root)
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
icon="$root/AppIcon.icon"
assets="$root/Assets.xcassets"
developer_dir="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
ictool="$developer_dir/../Applications/Icon Composer.app/Contents/Executables/ictool"
[[ -x "$ictool" ]] || { echo "error: no ictool at $ictool (set DEVELOPER_DIR to an Xcode 26 or later)" >&2; exit 1; }
command -v magick >/dev/null || { echo "error: ImageMagick 7 (magick) is required" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# One appearance rendered on the macOS grid: 824 px icon at (100, 100), shadow under it.
render() { # rendition out
  "$ictool" "$icon" --export-image --output-file "$work/$1-full.png" --platform macOS \
    --rendition "$1" --width 1024 --height 1024 --scale 1 >/dev/null
  magick "$work/$1-full.png" -resize 824x824 "$work/$1-824.png"
  magick -size 1024x1024 xc:none \
    \( "$work/$1-824.png" -alpha extract -background black -alpha shape \
       -channel A -evaluate multiply 0.28 +channel -blur 0x12 \) -geometry +100+112 -compose over -composite \
    "$work/$1-824.png" -geometry +100+100 -compose over -composite \
    "$2"
}

# name -> pixel size, for the ten mac slots of every set.
slots=(16:16 16@2x:32 32:32 32@2x:64 128:128 128@2x:256 256:256 256@2x:512 512:512 512@2x:1024)

write_set() { # master.png set-dir suffix
  local slot name px
  for slot in "${slots[@]}"; do
    name="${slot%%:*}"; px="${slot##*:}"
    magick "$1" -filter Lanczos -resize "${px}x${px}" -strip -depth 8 -define png:color-type=6 -define png:compression-level=9 "$2/$name$3.png"
  done
}

render Default "$work/light.png"
render Dark "$work/dark.png"
write_set "$work/light.png" "$assets/AppIcon.appiconset" ""
write_set "$work/dark.png" "$assets/AppIcon.appiconset" "_dark"
cp "$assets/AppIcon.appiconset/512@2x.png" "$assets/AppIconLight.imageset/AppIconLight.png"
cp "$assets/AppIcon.appiconset/512@2x_dark.png" "$assets/AppIconDark.imageset/AppIconDark.png"

# The icon's own shape (no shadow), to clip a band to it.
magick "$work/Default-824.png" -alpha extract -strip -type Grayscale "$work/mask-824.png"
magick -size 1024x1024 xc:black "$work/mask-824.png" -geometry +100+100 -compose over -composite \
  -fill black -draw "rectangle 0,0 1023,791" -alpha off "$work/band-mask.png"

for set in AppIcon-Debug AppIcon-Nightly AppIcon-RC; do
  dir="$assets/$set.appiconset"
  # The band: the current image from row 792 down, inside the icon's shape.
  magick "$dir/512@2x.png" -alpha off "$work/band-mask.png" -compose CopyOpacity -composite "$work/$set-band.png"
  magick "$work/light.png" "$work/$set-band.png" -compose over -composite "$work/$set.png"
  write_set "$work/$set.png" "$dir" ""
done

echo "rendered: AppIcon (light, dark), AppIconLight, AppIconDark, AppIcon-Debug, AppIcon-Nightly, AppIcon-RC"
