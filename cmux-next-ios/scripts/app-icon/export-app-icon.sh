#!/usr/bin/env bash
# The cmux app icon (the root AppIcon.icon, which the Mac and iPhone apps both ship) and every
# image we hand to the App Store from it. Run on a Mac with Xcode 26 or later (Icon Composer's ictool, actool) and
# ImageMagick 7 (`magick`).
#
#   export-app-icon.sh layers   Rebuild the icon's two layers from the flat artwork,
#                               design/cmux-icon-chevron.png: pixels with alpha >= 200 are the
#                               chevron (Liquid Glass), the rest its glow.
#                               Laid back over each other they are that artwork, pixel for pixel.
#                               Also writes chevron-tinted.png and glow-tinted.png, the layers the
#                               tinted and clear appearances draw (see tinted_layers).
#   export-app-icon.sh badges   Rebuild the Mac's badged icons (AppIcon-Nightly.icon, AppIcon-Debug.icon,
#                               AppIcon-RC.icon): AppIcon.icon's layers plus a flat badge layer on
#                               top, the band and its white text taken from the flat badged icon set
#                               of the same name (Assets.xcassets/<name>.appiconset/512@2x.png): the
#                               band redrawn in its exact colour, the text's coverage recovered from
#                               the band, both mapped from the flat icon's shape onto the canvas.
#   export-app-icon.sh pinned   Rebuild the iPhone's pinned alternate icons in cmux-next-ios/AppIcons/:
#                               AppIcon-Light.icon and AppIcon-Dark.icon are AppIcon.icon with one
#                               look specialized for every appearance (fill and specular), so a dark
#                               Home Screen keeps the light icon and the other way round;
#                               AppIcon-Tinted, -TintedDark, -Clear and -ClearDark are AppIcon.icon's
#                               tinted and clear looks as Icon Composer draws them, kept in every
#                               appearance (see flat_look); AppIcon-Mono.icon is design/AppIcon-Mono.icon.
#   export-app-icon.sh previews Render the Settings > App Icon previews (CmuxMobileSettings'
#                               AppIconPreviews.xcassets): each icon the picker offers in its light and
#                               dark looks, as the Home Screen draws them.
#   export-app-icon.sh check    Check that the layers still recompose to the flat artwork, that the
#                               marketing icon has no alpha channel, and that the Mac app's asset
#                               catalog (the icon plus the flat Assets.xcassets/AppIcon.appiconset
#                               for macOS before 26) compiles. Writes nothing.
#   export-app-icon.sh export   Write cmux-next-ios/AppStoreReview/app-icon/ (README.md there
#                               says what each file is for).
#
# Usage: cmux-next-ios/scripts/app-icon/export-app-icon.sh layers|badges|pinned|previews|check|export
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
ios=$(cd "$here/../.." && pwd)
repo=$(cd "$ios/.." && pwd)
icon="$repo/AppIcon.icon"
shared="$repo/design/cmux-icon-chevron.png"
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
  tinted_layers "$1"
}

# Tinted and clear icons are drawn from each layer's luminance. The chevron's blue gradient spans
# little luminance (cyan and blue are close), so drawn from chevron.png those looks are nearly flat.
# chevron-tinted.png keeps the chevron's alpha and maps its luminance, over the opaque pixels, onto
# 0.55..1: the same gradient, the same direction, legible once tinted. glow-tinted.png is the glow
# in white with the same alpha, so the halo keeps its shape. icon.json picks these for "tinted".
tinted_layers() {  # <dir>: writes chevron-tinted.png and glow-tinted.png from the layers there
  local lum='(0.2126*u.r+0.7152*u.g+0.0722*u.b)' lo hi
  lo=$(magick "$1/chevron.png" -fx "u.a > 0.9 ? $lum : 1" -format '%[fx:minima.r]' info:)
  hi=$(magick "$1/chevron.png" -fx "u.a > 0.9 ? $lum : 0" -format '%[fx:maxima.r]' info:)
  magick "$1/chevron.png" -alpha off -fx "min(1, max(0, 0.55 + ($lum - $lo) / ($hi - $lo) * 0.45))" \
    \( "$1/chevron.png" -alpha extract \) -compose CopyOpacity -composite PNG32:"$1/chevron-tinted.png"
  magick "$1/glow.png" -fill white -colorize 100 PNG32:"$1/glow-tinted.png"
}

check_layers() {
  mkdir -p "$tmp/tinted"
  cp "$icon/Assets/chevron.png" "$icon/Assets/glow.png" "$tmp/tinted/"
  tinted_layers "$tmp/tinted"
  local layer
  for layer in chevron-tinted glow-tinted; do
    [[ $(magick compare -metric AE "$tmp/tinted/$layer.png" "$icon/Assets/$layer.png" null: 2>&1 | awk '{print $1}') == 0 ]] \
      || fail "$layer.png is stale: run '$0 layers'"
  done
  echo "layers: the tinted layers match chevron.png and glow.png"
  magick "$icon/Assets/glow.png" "$icon/Assets/chevron.png" -compose over -composite "$tmp/recomposed.png"
  local diff
  diff=$(magick compare -metric AE "$tmp/recomposed.png" "$shared" null: 2>&1 | awk '{print $1}')
  [[ "$diff" == 0 ]] || fail "the layers differ from the flat artwork in $diff pixels: run '$0 layers'"
  echo "layers: chevron + glow recompose to the flat artwork exactly"
}

# Compile the icon the way the app build does, and pull the flattened 1024 px renditions out.
flattened() {  # <dir>
  mkdir -p "$tmp/app" "$1"
  xcrun actool --compile "$tmp/app" --platform iphoneos --minimum-deployment-target 18.0 \
    --target-device iphone --target-device ipad --app-icon AppIcon \
    --output-partial-info-plist "$tmp/partial.plist" --errors --warnings \
    --output-format human-readable-text "$icon" > "$tmp/actool.log" 2>&1 || { cat "$tmp/actool.log"; fail "actool failed"; }
  grep -q "warning:\|error:" "$tmp/actool.log" && { cat "$tmp/actool.log"; fail "actool warned on the iPhone icon"; }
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

# Compile the Mac app's catalog the way its builds do, and fail on any actool warning: Release
# (AppIcon is the app icon) and the nightly (AppIcon-Nightly is, AppIcon rides along as an alternate,
# ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES). cmux NEXT Stable is the nightly's build relabeled
# (scripts/ci/stable-next-identity.sh sets CFBundleIconName AppIcon), so its Liquid Glass icon is the
# layered AppIcon stack in that Assets.car; the flat AppIcon.icns is for macOS before 26.
check_mac() {
  local primary dir
  # Every Mac channel, with every .icon the Resources phase compiles (tests/test_app_icon_wiring.py).
  for primary in AppIcon AppIcon-Nightly AppIcon-Debug AppIcon-RC; do
    dir="$tmp/mac-$primary"; mkdir -p "$dir"
    xcrun actool --compile "$dir" --platform macosx --minimum-deployment-target 14.0 \
      --target-device mac --app-icon "$primary" --alternate-app-icon AppIcon \
      --output-partial-info-plist "$dir.plist" --errors --warnings --notices \
      --output-format human-readable-text "$icon" $(printf "$repo/%s.icon " "${badges[@]}") "$repo/Assets.xcassets" > "$dir.log" 2>&1 \
      || { cat "$dir.log"; fail "actool failed for the Mac app ($primary)"; }
    grep -q "warning:\|error:" "$dir.log" && { cat "$dir.log"; fail "actool warned on the Mac catalog ($primary)"; }
    xcrun assetutil --info "$dir/Assets.car" | python3 -Ic 'import json, sys
want = {sys.argv[1], "AppIcon"}
looks = {}
for a in json.load(sys.stdin)[1:]:
    if a.get("AssetType") == "IconImageStack":
        looks.setdefault(a.get("Name"), set()).add(a.get("Appearance"))
full = {"NSAppearanceNameAqua", "NSAppearanceNameDarkAqua", "ISAppearanceTintable"}
sys.exit(0 if all(full <= looks.get(n, set()) for n in want) else 1)' "$primary" \
      || fail "the Mac Assets.car ($primary) lacks a layered $primary or AppIcon in light, dark and tinted"
  done
  echo "mac: Release, nightly, Debug and RC catalogs compile with no warnings, each with its layered icon and AppIcon"
}

badges=(AppIcon-Nightly AppIcon-Debug AppIcon-RC)

# One badge layer, 1024 x 1024 points on the icon canvas: <flat badged png> <plain flat png> <out png>
badge_layer() {
  local badged=$1 plain=$2 out=$3 box bw bh bx by band top rgb ch bc text tw th tx ty
  # The flat icon's shape, and the band: the rows that differ strongly from the plain icon.
  box=$(magick "$plain" -alpha extract -threshold 50% -format '%w %h %X %Y' -trim info:)
  read -r bw bh bx by <<<"$box"
  band=$(magick "$plain" "$badged" -compose difference -composite -separate -evaluate-sequence max \
    -threshold 30% -format '%@' info:)
  top=${band##*+}
  rgb=$(magick "$badged" -format "%[fx:int(255*p{$((bx + bw / 4)),$((top + 8))}.r)] %[fx:int(255*p{$((bx + bw / 4)),$((top + 8))}.g)] %[fx:int(255*p{$((bx + bw / 4)),$((top + 8))}.b)]" info:)
  # The text is white over the band: its coverage is the lift of the band's darkest channel.
  read -r ch bc <<<"$(awk '{m=0; for (i=2;i<=3;i++) if ($i<$(m+1)) m=i-1; print substr("RGB",m+1,1), $(m+1)}' <<<"$rgb")"
  magick "$badged" -crop "$((bw * 3 / 4))x$((by + bh - top))+$((bx + bw / 8))+$top" +repage \
    -channel "$ch" -separate +channel -fx "max(0,min(1,(u-$bc/255)/(1-$bc/255)))" \
    -threshold 0 -format '%@' info: > "$tmp/textbox"
  text=$(cat "$tmp/textbox"); IFS='x+' read -r tw th tx ty <<<"$text"
  tx=$((tx + bx + bw / 8)); ty=$((ty + top))
  magick "$badged" -crop "${tw}x${th}+${tx}+${ty}" +repage -channel "$ch" -separate +channel \
    -fx "max(0,min(1,(u-$bc/255)/(1-$bc/255)))" "$tmp/text-alpha.png"
  magick -size "${tw}x${th}" xc:white "$tmp/text-alpha.png" -alpha off -compose CopyOpacity -composite \
    -filter Lanczos -resize "$(awk -v w="$tw" -v b="$bw" 'BEGIN{printf "%.4f%%", 100*1024/b}')" "$tmp/text.png"
  local sx sy ny tx2 ty2
  sx=$(awk -v b="$bw" 'BEGIN{print 1024/b}'); sy=$(awk -v b="$bh" 'BEGIN{print 1024/b}')
  ny=$(awk -v t="$top" -v y="$by" -v s="$sy" 'BEGIN{printf "%.2f", (t-y)*s}')
  tx2=$(awk -v t="$tx" -v x="$bx" -v s="$sx" 'BEGIN{printf "%+d", (t-x)*s}')
  ty2=$(awk -v t="$ty" -v y="$by" -v s="$sy" 'BEGIN{printf "%+d", (t-y)*s}')
  read -r r g b <<<"$rgb"
  magick -size 1024x1024 xc:none -fill "rgb($r,$g,$b)" -draw "rectangle 0,$ny 1024,1024" \
    "$tmp/text.png" -geometry "$tx2$ty2" -compose over -composite -strip "$out"
}

make_badges() {
  local name dir
  for name in "${badges[@]}"; do
    dir="$repo/$name.icon"; mkdir -p "$dir/Assets"
    cp "$icon/Assets"/{chevron,glow,chevron-tinted,glow-tinted}.png "$dir/Assets/"
    badge_layer "$repo/Assets.xcassets/$name.appiconset/512@2x.png" \
      "$repo/Assets.xcassets/AppIcon.appiconset/512@2x.png" "$dir/Assets/badge.png"
    python3 -Ic 'import json, sys
doc = json.load(open(sys.argv[1]))
doc["groups"].insert(0, {"name": "Badge", "layers": [{"glass": False, "image-name": "badge.png", "name": "badge",
  "position": {"scale": 1, "translation-in-points": [0, 0]}}], "shadow": {"kind": "none", "opacity": 0.5},
  "translucency": {"enabled": False, "value": 0.5}})
json.dump(doc, open(sys.argv[2], "w"), indent=2); open(sys.argv[2], "a").write("\n")' "$icon/icon.json" "$dir/icon.json"
    echo "badges: wrote $name.icon"
  done
}

check_badges() {
  local name
  local layer
  for name in "${badges[@]}"; do
    for layer in chevron glow chevron-tinted glow-tinted; do
      cmp -s "$icon/Assets/$layer.png" "$repo/$name.icon/Assets/$layer.png" \
        || fail "$name.icon's $layer.png differs from AppIcon.icon's: run '$0 badges'"
    done
  done
  echo "badges: each badged icon has AppIcon.icon's layers"
}

# The iPhone's alternate icons (Settings > App Icon, AppIconChoice.swift; project.yml's
# ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES), in the picker's order, all in cmux-next-ios/AppIcons.
pinned_dir="$ios/AppIcons"
alternates=()
for name in Light Dark Mono Tinted TintedDark Clear ClearDark; do
  alternates+=("AppIcon-$name:$pinned_dir/AppIcon-$name.icon")
done
# The tinted and clear looks: alternate name and the ictool rendition it keeps.
flat_looks=(Tinted:TintedLight TintedDark:TintedDark Clear:ClearLight ClearDark:ClearDark)
previews="$ios/CmuxMobileKit/Sources/CmuxMobileSettings/Resources/AppIconPreviews.xcassets"

# AppIcon.icon with one look in every appearance: <light|dark> <out.icon>. The light look is the
# automatic light fill (sampled from ictool's Default rendition) with the specular highlight; the dark
# look the automatic dark fill with none, as AppIcon.icon's own dark specialization has.
pin_look() {
  rm -rf "$2"; mkdir -p "$2/Assets"
  cp "$icon"/Assets/*.png "$2/Assets/"
  python3 -Ic 'import json, sys
look, src, dst = sys.argv[1:4]
doc = json.load(open(src))
stops = {"light": ["srgb:1.00000,1.00000,0.99902,1.00000", "srgb:0.96143,0.96143,0.96338,1.00000"],
         "dark": ["srgb:0.11765,0.11765,0.11373,1.00000", "srgb:0.05490,0.05490,0.05882,1.00000"]}[look]
fill = {"linear-gradient": stops, "orientation": {"start": {"x": 0.5, "y": 0}, "stop": {"x": 0.5, "y": 1}}}
doc.pop("fill", None)
doc["fill-specializations"] = [{"value": fill}, {"appearance": "dark", "value": fill}]
for group in doc["groups"]:
    if "specular-specializations" in group:
        group["specular-specializations"] = [{"value": look == "light"}, {"appearance": "dark", "value": look == "light"}]
json.dump(doc, open(dst, "w"), indent=2); open(dst, "a").write("\n")' "$1" "$icon/icon.json" "$2/icon.json"
}

# One of AppIcon.icon's tinted or clear looks, kept in every appearance: <ictool rendition> <out.icon>.
# The look is ictool's 1024 pt rendition of AppIcon.icon as one flat layer (no glass, no specular, no
# shadow: the rendition already has them) over a solid fill of its own edge colour, so the icon is the
# system's tinted or clear drawing whatever the Home Screen is set to. A tinted or clear Home Screen
# still restyles it, as it does every icon.
flat_look() {
  rm -rf "$2"; mkdir -p "$2/Assets"
  "$ictool" "$icon" --export-image --output-file "$tmp/look.png" --platform iOS --rendition "$1" \
    --width 1024 --height 1024 --scale 1 >/dev/null
  magick "$tmp/look.png" -depth 8 -strip PNG32:"$2/Assets/look.png"
  python3 -Ic 'import json, sys
rgb, dst = sys.argv[1], sys.argv[2]
fill = {"solid": "srgb:" + ",".join("%.5f" % float(c) for c in rgb.split()) + ",1.00000"}
doc = {"fill": fill, "groups": [{"name": "Look", "layers": [{"glass": False, "image-name": "look.png", "name": "look",
  "position": {"scale": 1, "translation-in-points": [0, 0]}}], "shadow": {"kind": "none", "opacity": 0.5},
  "specular": False, "translucency": {"enabled": False, "value": 0.5}}],
  "supported-platforms": {"circles": ["watchOS"], "squares": "shared"}}
json.dump(doc, open(dst, "w"), indent=2); open(dst, "a").write("\n")' \
    "$(magick "$2/Assets/look.png" -format '%[fx:p{512,60}.r] %[fx:p{512,60}.g] %[fx:p{512,60}.b]' info:)" "$2/icon.json"
}

make_pinned() {
  local entry
  pin_look light "$pinned_dir/AppIcon-Light.icon"
  pin_look dark "$pinned_dir/AppIcon-Dark.icon"
  for entry in "${flat_looks[@]}"; do flat_look "${entry#*:}" "$pinned_dir/AppIcon-${entry%%:*}.icon"; done
  rm -rf "$pinned_dir/AppIcon-Mono.icon"; cp -R "$repo/design/AppIcon-Mono.icon" "$pinned_dir/AppIcon-Mono.icon"
  echo "pinned: wrote ${#alternates[@]} icons in $pinned_dir"
}

check_pinned() {
  local look entry
  for look in Light Dark; do
    pin_look "$(tr 'A-Z' 'a-z' <<<"$look")" "$tmp/AppIcon-$look.icon"
    diff -r "$tmp/AppIcon-$look.icon" "$pinned_dir/AppIcon-$look.icon" >/dev/null \
      || fail "AppIcon-$look.icon is not AppIcon.icon pinned to its look: run '$0 pinned'"
  done
  for entry in "${flat_looks[@]}"; do
    flat_look "${entry#*:}" "$tmp/AppIcon-${entry%%:*}.icon"
    diff -r "$tmp/AppIcon-${entry%%:*}.icon" "$pinned_dir/AppIcon-${entry%%:*}.icon" >/dev/null \
      || fail "AppIcon-${entry%%:*}.icon is not AppIcon.icon's ${entry#*:} look: run '$0 pinned'"
  done
  diff -r "$repo/design/AppIcon-Mono.icon" "$pinned_dir/AppIcon-Mono.icon" >/dev/null \
    || fail "AppIcons/AppIcon-Mono.icon differs from design/AppIcon-Mono.icon: run '$0 pinned'"
  echo "pinned: Light and Dark are AppIcon.icon pinned, the tinted and clear looks its renditions, Mono is design's"
}

# The iPhone catalog the app build compiles: AppIcon plus every alternate, with no warnings, each icon
# layered in light, dark and tinted.
check_iphone_alternates() {
  local dir="$tmp/iphone-alt" args=() files=() entry
  mkdir -p "$dir"
  for entry in "${alternates[@]}"; do args+=(--alternate-app-icon "${entry%%:*}"); files+=("${entry#*:}"); done
  xcrun actool --compile "$dir" --platform iphoneos --minimum-deployment-target 18.0 \
    --target-device iphone --target-device ipad --app-icon AppIcon "${args[@]}" --include-all-app-icons \
    --output-partial-info-plist "$dir.plist" --errors --warnings --notices \
    --output-format human-readable-text "$icon" "${files[@]}" > "$dir.log" 2>&1 \
    || { cat "$dir.log"; fail "actool failed for the iPhone's alternate icons"; }
  grep -q "warning:\|error:" "$dir.log" && { cat "$dir.log"; fail "actool warned on the iPhone's alternate icons"; }
  plutil -extract CFBundleIcons.CFBundleAlternateIcons json -o - "$dir.plist" | python3 -Ic 'import json, sys
have = set(json.load(sys.stdin)); want = set(sys.argv[1:])
sys.exit(0 if have == want else f"alternate icons {sorted(have)} != {sorted(want)}")' $(for e in "${alternates[@]}"; do echo "${e%%:*}"; done)
  echo "iphone: AppIcon and its ${#alternates[@]} alternates compile with no warnings"
}

# One preview image set: <name> <.icon>. 60 pt at 3x, light and dark (luminosity) renditions.
preview_set() {
  local set="$previews/AppIconPreview-$1.imageset"
  mkdir -p "$set"
  "$ictool" "$2" --export-image --output-file "$set/light.png" --platform iOS --rendition Default \
    --width 60 --height 60 --scale 3 >/dev/null
  "$ictool" "$2" --export-image --output-file "$set/dark.png" --platform iOS --rendition Dark \
    --width 60 --height 60 --scale 3 >/dev/null
  magick "$set/light.png" -depth 8 -strip "$set/light.png"; magick "$set/dark.png" -depth 8 -strip "$set/dark.png"
  cat > "$set/Contents.json" <<'JSON'
{
  "images" : [
    { "filename" : "light.png", "idiom" : "universal", "scale" : "3x" },
    { "appearances" : [ { "appearance" : "luminosity", "value" : "dark" } ], "filename" : "dark.png", "idiom" : "universal", "scale" : "3x" }
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}
JSON
}

make_previews() {
  local entry
  rm -rf "$previews"; mkdir -p "$previews"
  printf '{\n  "info" : { "author" : "xcode", "version" : 1 }\n}\n' > "$previews/Contents.json"
  preview_set AppIcon "$icon"
  for entry in "${alternates[@]}"; do preview_set "${entry%%:*}" "${entry#*:}"; done
  echo "previews: wrote $previews"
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
  badges)
    make_badges
    ;;
  pinned)
    make_pinned
    ;;
  previews)
    make_previews
    ;;
  check)
    check_layers
    check_badges
    check_pinned
    check_iphone_alternates
    flattened "$tmp/flat"
    check_marketing "$tmp/flat/AppStore-1024-light.png"
    echo "marketing: 1024 x 1024, opaque sRGB, no alpha"
    check_mac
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
  *) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
