#!/usr/bin/env bash
# Regenerates the flat Assets.xcassets/AppIcon*.appiconset PNGs from the Icon Composer
# documents in AppIcons/. The .icon files are the source of truth: actool compiles them for
# macOS 26 and later (Liquid Glass, Default/Dark/Clear/Tinted) and builds the .icns fallback
# from them. The appiconsets stay for scripts that make an .icns without actool
# (scripts/ci/stable-next-identity.sh, the Screen Sharing helper) and must show the same art.
#
# Needs macOS with Xcode 26 or later (Icon Composer's ictool). Usage:
#   scripts/icons/render-legacy-appiconsets.sh            # all four icons
#   scripts/icons/render-legacy-appiconsets.sh AppIcon-RC # one icon
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ICTOOL="${ICTOOL:-$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool}"
[[ -x "$ICTOOL" ]] || { echo "ictool not found at $ICTOOL (needs Xcode 26 or later)" >&2; exit 1; }

names=("$@")
[[ ${#names[@]} -gt 0 ]] || names=(AppIcon AppIcon-Debug AppIcon-Nightly AppIcon-RC)

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

for name in "${names[@]}"; do
  icon="$ROOT/AppIcons/$name.icon"
  set_dir="$ROOT/Assets.xcassets/$name.appiconset"
  [[ -d "$icon" && -f "$set_dir/Contents.json" ]] || { echo "missing $icon or $set_dir" >&2; exit 1; }
  # One line per image: filename, pixel size, rendition (Dark for a luminosity=dark entry).
  /usr/bin/python3 -I - "$set_dir/Contents.json" > "$work/$name.list" <<'PY'
import json, sys
for image in json.load(open(sys.argv[1]))["images"]:
    if "filename" not in image:
        continue
    points = float(image["size"].split("x")[0])
    pixels = int(round(points * float(image["scale"].rstrip("x"))))
    dark = any(a.get("value") == "dark" for a in image.get("appearances", []))
    print(image["filename"], pixels, "Dark" if dark else "Default")
PY
  while read -r file pixels rendition; do
    # macOS icon grid: the 824 pt body is centered in the 1024 pt canvas.
    body=$(( (pixels * 824 + 512) / 1024 ))
    "$ICTOOL" "$icon" --export-image --output-file "$work/body.png" --platform macOS \
      --rendition "$rendition" --width "$body" --height "$body" --scale 1 </dev/null >/dev/null
    sips -p "$pixels" "$pixels" "$work/body.png" --out "$set_dir/$file" </dev/null >/dev/null
  done < "$work/$name.list"
  echo "rendered $set_dir"
done
