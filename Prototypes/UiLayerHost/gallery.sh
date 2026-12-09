#!/usr/bin/env bash
# cmux NEXT's UI, just the UI (Leo, 2026-12-08: "swift playgrounds that are literaly just our app, but the ui"):
# build the gallery (cmux-ui-gallery, every UI shell host's scenes in one app) and open it. No daemon, acpmux,
# Ghostty, Chromium, network, signing or web bundle. Debug only, on a Mac with a screen (a fleet Mac, a dev Mac;
# never Leo's own Mac and never by quitting his NIGHTLY: it is a separate process with its own windows).
#
#   Prototypes/UiLayerHost/gallery.sh [--select SCENE[/VARIANT]] [--size WxH|natural]
#                                     [--appearance system|light|dark]
#   Prototypes/UiLayerHost/gallery.sh --list          # every state's ID (JSON)
#   Prototypes/UiLayerHost/gallery.sh --shoot DIR     # every state, light and dark, into DIR (what CI runs)
#   Prototypes/UiLayerHost/gallery.sh --tour DIR [--seconds S]  # the gallery cycling through every state: DIR/tour.mp4
#
# The gallery keeps the selected state, size and look, so a rebuild and relaunch comes back where you were.
# Hot reload of a saved view in place: the ui-hot-reload lane's live code (docs/cmux-next/live-code.md).
#
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
package="$root/Prototypes/UiLayerHost"
args=()
while (($#)); do
  case "$1" in
    --list) args+=(--list); shift ;;
    --select|--size|--appearance|--shoot|--scene|--themes|--tour|--seconds)
      [[ $# -ge 2 ]] || { echo "gallery.sh: $1 needs a value" >&2; exit 2; }
      args+=("$1" "$2"); shift 2 ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "gallery.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done

started=$(python3 -c 'import time; print(time.monotonic())')
swift build --package-path "$package" --product cmux-ui-gallery >&2
bin_dir="$(swift build --package-path "$package" --show-bin-path)"
bin="$bin_dir/cmux-ui-gallery"
# WebRTC.framework (a binary target, linked through CmuxScreenKit) is not copied next to the executable; without it
# dyld aborts at launch. Link each xcframework's macOS slice into PackageFrameworks, one of the executable's rpaths.
mkdir -p "$bin_dir/PackageFrameworks"
while IFS= read -r framework; do
  name="$(basename "$framework")"
  [ -e "$bin_dir/$name" ] || [ -e "$bin_dir/PackageFrameworks/$name" ] || ln -s "$framework" "$bin_dir/PackageFrameworks/$name"
done < <(find "$package/.build/artifacts" -path '*.xcframework/macos-*/*.framework' -prune -type d 2>/dev/null)
python3 -c "import sys,time; print(f'ui-gallery: built in {time.monotonic()-float(sys.argv[1]):.1f} s', file=sys.stderr)" "$started"

exec "$bin" ${args[@]+"${args[@]}"}
