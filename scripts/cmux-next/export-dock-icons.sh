#!/usr/bin/env bash
# Regenerate the Mac Dock images and Settings previews from the same pinned
# Icon Composer documents as the iPhone. Requires Xcode 26+ and ImageMagick 7.
set -euo pipefail

cd "$(dirname "$0")/../.."
developer=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
ictool="$developer/../Applications/Icon Composer.app/Contents/Executables/ictool"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

export_icon() {
  local source=$1 asset=AppIcon$2 preview=webviews/src/pages/settings/assets/app-icon-$3.png
  local dest="Assets.xcassets/$asset.imageset"
  "$ictool" "cmux-next-ios/AppIcons/AppIcon-$source.icon" --export-image \
    --platform macOS --rendition Default --width 512 --height 512 --scale 1 \
    --output-file "$tmp/$asset.png" >/dev/null
  mkdir -p "$dest"
  # ictool fills the canvas. Match the 824/1024 pt artwork bounds of a Mac icon.
  magick "$tmp/$asset.png" -resize 412x412 -background none -gravity center -extent 512x512 \
    -depth 8 -strip "PNG32:$dest/$asset.png"
  magick "$dest/$asset.png" -resize 128x128 -depth 8 -strip "PNG32:$preview"
  cat > "$dest/Contents.json" <<JSON
{
  "images" : [
    {
      "filename" : "$asset.png",
      "idiom" : "universal"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON
}

# AppIconLight and AppIconDark are the older, flat Mac artwork.
export_icon Light ComposerLight light
export_icon Dark ComposerDark dark
export_icon Mono Mono mono
export_icon Tinted Tinted tinted
export_icon TintedDark TintedDark tinted-dark
export_icon Clear Clear clear
export_icon ClearDark ClearDark clear-dark
