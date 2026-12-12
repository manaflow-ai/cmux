#!/usr/bin/env bash
# A tiny Swift UI build and shoot (Leo 2026-11-29: "if we do indeed have a swift shell then let's just build more
# swift shells and redirect 99% of these ui things to, if they can't otherwise be hotswapped, do tiny builds"):
# build only the UI shell host that draws SCENE (Prototypes/UiLayerHost, one SwiftPM product, never the app), shoot
# the scene, and tar the PNGs with receipt.json (build_s, shoot_s, the host's per-scene receipt).
#
#   scripts/ci/ui-shell-shoot.sh --scene tabs [--variant pinned-tabs-gap] [--appearance light,dark] [--out DIR]
#   scripts/ci/ui-shell-shoot.sh --list-products   # host products in this checkout, without a Swift build
#   scripts/ci/ui-shell-shoot.sh --list            # every host's scenes and variants, JSON (builds every host)
#   scripts/ci/ui-shell-shoot.sh --build-all       # builds every host product, shoots nothing
#   scripts/ci/ui-shell-shoot.sh --gallery [--scene a,b] [--appearance light,dark]
#                                                  # builds the gallery (cmux-ui-gallery: every host's scenes) and
#                                                  # shoots every state of every scene, both looks by default
#   scripts/ci/ui-shell-shoot.sh --build-all --gallery   # both: the "ui shells build" CI job (it diffs the shots
#                                                  # against the base, scripts/ci/ui-gallery-diff.py)
#
#   cmux-ci run --class light --display --script scripts/ci/ui-shell-shoot.sh --ref SHA \
#     --arg=--scene --arg=tabs --arg=--appearance --arg=light,dark \
#     --artifact Prototypes/UiLayerHost/.build/ui-shell-shoot.tar
#
# --scene takes a comma list; each scene's host comes from scripts/cmux-next/check-ui-shell-scenes.py
# --product-for, and only those hosts build. OUT defaults to Prototypes/UiLayerHost/.build/ui-shell-shoot; the tar
# is OUT's parent's ui-shell-shoot.tar. On a fleet step the Xcode is chosen the way run-swift-testing-suites.sh
# chooses it. Prints `ui-shell-shoot: {...}` with the timings.
set -euo pipefail

# The pre-discovery scene checker reads this literal from the overlaid script.
# Runtime discovery below replaces it with the products in the source checkout.
HOST_PRODUCTS=(cmux-ui-layer cmux-ui-home cmux-ui-layout cmux-ui-browser cmux-ui-agentpane cmux-ui-screen cmux-ui-settings
  cmux-ui-cloud cmux-ui-actions cmux-ui-accounts cmux-ui-gallery)

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
package="$repo/Prototypes/UiLayerHost"
out="$package/.build/ui-shell-shoot"
scene_check="$repo/scripts/cmux-next/check-ui-shell-scenes.py"
scenes="" variant="" appearance="" mode=shoot gallery=0

while [ $# -gt 0 ]; do
  case "$1" in
    --scene) scenes="${2:?--scene needs a name}"; shift 2 ;;
    --variant) variant="${2:?--variant needs a name}"; shift 2 ;;
    --appearance) appearance="${2:?--appearance needs light, dark or light,dark}"; shift 2 ;;
    --out) out="${2:?--out needs a folder}"; shift 2 ;;
    --list) mode=list; shift ;;
    --list-products) mode=products; shift ;;
    --build-all) mode=build; shift ;;
    --gallery) gallery=1; shift ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "ui-shell-shoot: unknown argument $1" >&2; exit 64 ;;
  esac
done
if [ "$mode" = shoot ] && [ -z "$scenes" ] && [ "$gallery" = 0 ]; then
  echo "ui-shell-shoot: give --scene NAME[,NAME] (or --list-products, --list, --build-all)" >&2
  exit 64
fi

# The checked-out package is the source of truth, including when the CI script is an overlay.
list_products() {
  python3 - "$package/Package.swift" <<'PY'
import re
import sys

manifest = open(sys.argv[1], encoding="utf-8").read()
products = re.findall(
    r'\.executable\s*\(\s*name\s*:\s*"([^"]+)"\s*,\s*targets\s*:\s*\[\s*"([^"]+)"',
    manifest,
)
targets = {
    name: body
    for name, body in re.findall(
        r'\.executableTarget\s*\(\s*name\s*:\s*"([^"]+)"(.*?)\bpath\s*:\s*"[^"]+"',
        manifest,
        re.DOTALL,
    )
}
for product, target in products:
    if product == "cmux-ui-layer-watch":
        continue
    if target == "UiGallery" or '"UiShellShootKit"' in targets.get(target, ""):
        print(product)
PY
}
if [ "$mode" = products ]; then
  list_products
  exit
fi

if [ -n "${CMUX_CI_STEP_KEY:-}" ] && [ -z "${DEVELOPER_DIR:-}" ]; then
  xcode_env="$(mktemp)"
  GITHUB_ENV="$xcode_env" CMUX_CI_SKIP_XCODE_SELECT=1 "$repo/scripts/select-ci-xcode.sh" >&2
  DEVELOPER_DIR="$(sed -n 's/^DEVELOPER_DIR=//p' "$xcode_env" | tail -n 1)"
  rm -f "$xcode_env"
  [ -n "$DEVELOPER_DIR" ] || { echo "error: select-ci-xcode.sh selected no Xcode" >&2; exit 1; }
  export DEVELOPER_DIR
fi

now() { python3 -c 'import time; print(time.monotonic())'; }
since() { python3 -c "import sys; print(round(float(sys.argv[2]) - float(sys.argv[1]), 2))" "$1" "$(now)"; }

# The products to build: every host, or the hosts of the scenes asked for (in order, without repeats).
products=()
if [ "$mode" = shoot ] && [ "$gallery" = 1 ]; then
  products=(cmux-ui-gallery)
elif [ "$mode" = shoot ]; then
  IFS=',' read -r -a scene_list < <(printf '%s\n' "$scenes")
  for scene in "${scene_list[@]}"; do
    scene="$(echo "$scene" | tr -d '[:space:]')"
    [ -n "$scene" ] || continue
    product="$(python3 "$scene_check" --product-for "$scene")"
    case " ${products[*]-} " in *" $product "*) ;; *) products+=("$product") ;; esac
  done
else
  product_names="$(list_products)"
  HOST_PRODUCTS=()
  while IFS= read -r product; do
    if [ -n "$product" ]; then HOST_PRODUCTS+=("$product"); fi
  done < <(printf '%s\n' "$product_names")
  products=("${HOST_PRODUCTS[@]}")
fi

# swift build's compiler errors and its last lines: `tail -n 5` alone kept only "Failed frontend command" and hid the
# error itself (ui shells build run 46275212249).
build_product() {
  local log="$out.build-$1.log" status=0
  mkdir -p "$(dirname "$log")"
  swift build --package-path "$package" --product "$1" > "$log" 2>&1 || status=$?
  # Colour codes come before "error:" on a diagnostic: strip them (perl; macOS sed reads no \x1b) before the match,
  # and keep the source lines under it (run 46298684086 printed "SwiftCompile ... failed" and code, never the message).
  if [ "$status" -ne 0 ]; then
    perl -pe 's/\e\[[0-9;]*m//g' "$log" | grep -E -A4 '(^|: )error: ' | head -n 80 || true
  fi
  tail -n 5 "$log"
  return "$status"
}

build_args=()
for product in "${products[@]}"; do build_args+=(--product "$product"); done
echo "ui-shell-shoot: building ${products[*]} (swift build --package-path Prototypes/UiLayerHost)" >&2
# A binary target's framework (WebRTC.xcframework, which cmux-ui-screen and the gallery link through CmuxScreenKit)
# is not copied next to the executables by swift build's build system, and the host aborts at launch (dyld: Library
# not loaded: @rpath/WebRTC.framework). Link each xcframework's macOS slice into the bin dir's PackageFrameworks,
# one of the executables' rpaths.
link_package_frameworks() {
  local bin="$1" framework name
  mkdir -p "$bin/PackageFrameworks"
  while IFS= read -r framework; do
    name="$(basename "$framework")"
    [ -e "$bin/$name" ] || [ -e "$bin/PackageFrameworks/$name" ] || ln -s "$framework" "$bin/PackageFrameworks/$name"
  done < <(find "$package/.build/artifacts" -path '*.xcframework/macos-*/*.framework' -prune -type d 2>/dev/null)
}

t=$(now)
if [ "$mode" = build ] || [ ${#products[@]} -gt 1 ]; then
  # One product per swift build: `--product` takes one name.
  for product in "${products[@]}"; do
    build_product "$product" || { echo "ui-shell-shoot: $product did not build" >&2; exit 1; }
  done
else
  build_product "${products[0]}" || { echo "ui-shell-shoot: ${products[0]} did not build" >&2; exit 1; }
fi
build_s=$(since "$t")
bin_dir="$(swift build --package-path "$package" --show-bin-path)"
link_package_frameworks "$bin_dir"

if [ "$mode" = build ] && [ "$gallery" = 0 ]; then
  echo "ui-shell-shoot: {\"mode\": \"build\", \"products\": \"${products[*]}\", \"build_s\": $build_s}"
  exit 0
fi

if [ "$gallery" = 1 ]; then
  # Every state of every scene from the one gallery build, both looks unless --appearance says otherwise. A state
  # that fails to draw is named in gallery.json and the log (exit 1); none drawing is exit 2.
  rm -rf "$out"
  mkdir -p "$out"
  gallery_args=(--shoot "$out" --appearance "${appearance:-light,dark}")
  [ -z "$scenes" ] || gallery_args+=(--scene "$scenes")
  status=0
  t=$(now)
  "$bin_dir/cmux-ui-gallery" "${gallery_args[@]}" || status=$?
  shoot_s=$(since "$t")
  count="$(find "$out" -name '*.png' | wc -l | tr -d ' ')"
  # The gallery cycling through every state, as a video (tour.mp4 beside the shots; its frames stay out of the diff).
  tour_status=skipped
  if [ -z "$scenes" ] && [ "$status" -ne 2 ]; then
    tour="$(dirname "$out")/ui-gallery-tour"
    rm -rf "$tour"
    tour_status=0
    "$bin_dir/cmux-ui-gallery" --tour "$tour" --appearance dark --seconds 1.5 || tour_status=$?
    [ ! -f "$tour/tour.mp4" ] || cp "$tour/tour.mp4" "$out/tour.mp4"
  fi
  echo "ui-shell-shoot: {\"mode\": \"gallery\", \"build_s\": $build_s, \"shoot_s\": $shoot_s, \"pngs\": $count, \"status\": $status, \"tour\": \"$tour_status\"}"
  tar -cf "$(dirname "$out")/ui-shell-shoot.tar" -C "$out" .
  echo "ui-shell-shoot: $(dirname "$out")/ui-shell-shoot.tar" >&2
  # A state that failed to draw is reported, not a red: the diff job shows it; a gallery that drew nothing is.
  [ "$status" -ne 2 ] || exit 1
  exit 0
fi

if [ "$mode" = list ]; then
  for product in "${products[@]}"; do "$bin_dir/$product" --list; done
  exit 0
fi

rm -rf "$out"
mkdir -p "$out"
host_args=()
[ -z "$variant" ] || host_args+=(--variant "$variant")
[ -z "$appearance" ] || host_args+=(--appearance "$appearance")
status=0
t=$(now)
for product in "${products[@]}"; do
  # Each host shoots its own scenes into its own folder (its receipt.json), merged below.
  mine=()
  for scene in "${scene_list[@]}"; do
    scene="$(echo "$scene" | tr -d '[:space:]')"
    [ -n "$scene" ] || continue
    [ "$(python3 "$repo/scripts/cmux-next/check-ui-shell-scenes.py" --product-for "$scene")" = "$product" ] && mine+=("$scene")
  done
  joined="$(IFS=,; echo "${mine[*]}")"
  "$bin_dir/$product" --shoot "$out/.$product" --scene "$joined" ${host_args[@]+"${host_args[@]}"} || status=$?
done
shoot_s=$(since "$t")

python3 - "$out" "$build_s" "$shoot_s" "$scenes" "$variant" "$appearance" "${products[@]}" <<'PY'
import json, os, shutil, socket, sys
out, build_s, shoot_s, scenes, variant, appearance, *products = sys.argv[1:]
shots, total_ms = [], 0.0
for product in products:
    folder = os.path.join(out, "." + product)
    receipt = os.path.join(folder, "receipt.json")
    if not os.path.exists(receipt):
        shots.append({"product": product, "error": "the host wrote no receipt"})
        continue
    data = json.load(open(receipt, encoding="utf-8"))
    total_ms += data.get("totalMs", 0)
    for shot in data.get("shots", []):
        shot["product"] = product
        for name in shot.get("files", []):
            shutil.move(os.path.join(folder, name), os.path.join(out, name))
        shots.append(shot)
    shutil.rmtree(folder)
report = {
    "scenes": scenes.split(","), "variant": variant or None, "appearances": [a for a in appearance.split(",") if a],
    "products": products, "build_s": float(build_s), "shoot_s": float(shoot_s), "host_total_ms": round(total_ms, 1),
    "runner": socket.gethostname(), "step": os.environ.get("CMUX_CI_STEP_KEY"),
    "files": [f for shot in shots for f in shot.get("files", [])], "shots": shots,
}
json.dump(report, open(os.path.join(out, "receipt.json"), "w", encoding="utf-8"), indent=2, sort_keys=True)
summary = {k: report[k] for k in ("scenes", "variant", "appearances", "products", "build_s", "shoot_s", "files")}
print("ui-shell-shoot:", json.dumps(summary, sort_keys=True))
PY
tar -cf "$(dirname "$out")/ui-shell-shoot.tar" -C "$out" .
echo "ui-shell-shoot: $(dirname "$out")/ui-shell-shoot.tar" >&2
exit "$status"
