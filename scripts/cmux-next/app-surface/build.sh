#!/usr/bin/env bash
# Doom drawing into a cmux app pane's surfaces (app pane option 3), and the pane stand-in that measures it against
# window capture. Builds into OUT/<recipe hash>/ and links OUT/current:
#   bin/doom-appsurface    doomgeneric + doomgeneric_appsurface.m + libcmux_app_surface.a (pane or window mode)
#   bin/app-surface-pane   app_surface_pane.m + libcmux_app_surface.a (scripts/measure/app-surface-doom.sh drives it)
#   wad/freedoom1.wad
#
# Engine: doomgeneric (GPL-2.0-or-later) at the pinned commit the Doom timedemo bench uses (#83876), checked by
# sha256. IWAD: Freedoom 0.13.0 (BSD-3-Clause), checked by sha256. id Software's WADs are never used.
#
#   scripts/cmux-next/app-surface/build.sh OUT
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
out="${1:?usage: build.sh OUT}"

DG_SHA=e257a09527062bfb986b6e5e0780839b6cbd5b71
DG_URL="https://codeload.github.com/ozkl/doomgeneric/tar.gz/$DG_SHA"
DG_SHA256=26f8f60daa6c6e4d3c01e5eac9fb700d592dede803d13ac848154ff356b2a2e7
FD_URL=https://github.com/freedoom/freedoom/releases/download/v0.13.0/freedoom-0.13.0.zip
FD_SHA256=3f9b264f3e3ce503b4fb7f6bdcb1f419d93c7b546f4df3e874dd878db9688f59

crate="$repo/cmux-tui/crates/cmux-app-surface"
recipe="$({ cat "$0" "$here"/*.m "$crate"/Cargo.toml "$crate"/sdk/*.h; find "$crate/src" -name '*.rs' -print0 | sort -z | xargs -0 cat; } | shasum -a 256 | cut -c1-16)"
dest="$out/$recipe"
mkdir -p "$out"
if [[ -f "$dest/.done" ]]; then
  ln -sfn "$dest" "$out/current"
  echo "app-surface build: cached $dest"
  exit 0
fi
work="$(mktemp -d "$out/.build.XXXXXX")"
trap 'rm -rf "$work"' EXIT

fetch() {  # URL SHA256 FILE
  curl -fsSL --retry 3 -o "$3" "$1"
  got="$(shasum -a 256 "$3" | cut -d' ' -f1)"
  [[ "$got" == "$2" ]] || { echo "app-surface build: $1: sha256 $got, expected $2" >&2; exit 1; }
}

# The app library (C ABI), release, arm64.
(cd "$repo/cmux-tui" && cargo build -q --release -p cmux-app-surface --lib)
lib="$(cd "$repo/cmux-tui" && cargo metadata -q --format-version 1 --no-deps | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')/release/libcmux_app_surface.a"
[[ -f "$lib" ]] || { echo "app-surface build: no $lib" >&2; exit 1; }

fetch "$DG_URL" "$DG_SHA256" "$work/dg.tgz"
fetch "$FD_URL" "$FD_SHA256" "$work/fd.zip"
tar -xzf "$work/dg.tgz" -C "$work"
src="$work/doomgeneric-$DG_SHA/doomgeneric"
(cd "$work" && unzip -q fd.zip)
mkdir -p "$work/stage/bin" "$work/stage/wad"
cp "$work"/freedoom-0.13.0/freedoom1.wad "$work/stage/wad/"
cp "$work"/freedoom-0.13.0/COPYING.txt "$work/stage/wad/FREEDOOM-COPYING.txt"

cflags=(-O2 -g -arch arm64 -mmacosx-version-min=13.0 -DNORMALUNIX -D_DEFAULT_SOURCE -Wno-everything -I"$src" -I"$crate/sdk")
objs=()
for s in dummy am_map doomdef doomstat dstrings d_event d_items d_iwad d_loop d_main d_mode d_net f_finale f_wipe \
         g_game hu_lib hu_stuff info i_cdmus i_endoom i_joystick i_scale i_sound i_system i_timer memio m_argv \
         m_bbox m_cheat m_config m_controls m_fixed m_menu m_misc m_random p_ceilng p_doors p_enemy p_floor p_inter \
         p_lights p_map p_maputl p_mobj p_plats p_pspr p_saveg p_setup p_sight p_spec p_switch p_telept p_tick \
         p_user r_bsp r_data r_draw r_main r_plane r_segs r_sky r_things sha1 sounds statdump st_lib st_stuff \
         s_sound tables v_video wi_stuff w_checksum w_file w_main w_wad z_zone w_file_stdc i_input i_video doomgeneric; do
  clang "${cflags[@]}" -c "$src/$s.c" -o "$work/$s.o" &
  objs+=("$work/$s.o")
done
wait
frameworks=(-framework Cocoa -framework QuartzCore -framework IOSurface -framework CoreFoundation)
clang "${cflags[@]}" -fobjc-arc -c "$here/doomgeneric_appsurface.m" -o "$work/doomgeneric_appsurface.o"
clang "${cflags[@]}" "${objs[@]}" "$work/doomgeneric_appsurface.o" "$lib" -o "$work/stage/bin/doom-appsurface" -lm "${frameworks[@]}"
clang -O2 -g -arch arm64 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wno-deprecated-declarations -I"$crate/sdk" \
  "$here/app_surface_pane.m" "$lib" -o "$work/stage/bin/app-surface-pane" "${frameworks[@]}" \
  -framework ScreenCaptureKit -framework AVFoundation -framework CoreMedia -framework CoreVideo
codesign --force --sign - "$work/stage/bin/doom-appsurface" "$work/stage/bin/app-surface-pane" 2>/dev/null || true

rm -rf "$dest"
mv "$work/stage" "$dest"
touch "$dest/.done"
ln -sfn "$dest" "$out/current"
echo "app-surface build: $dest"
