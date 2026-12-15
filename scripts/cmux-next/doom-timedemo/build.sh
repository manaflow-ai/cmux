#!/usr/bin/env bash
# Doom for the timedemo bench (scripts/cmux-next/doom-timedemo-bench.py), built from pinned sources into
# OUT/<recipe hash>/ and linked as OUT/current: bin/doom-null (no drawing), bin/doom-kitty (every frame a kitty
# graphics image), Doom.app (a plain Cocoa window: the app pane's first test app), wad/freedoom1.wad, and site/ (the
# WASM build for the browser surface, when emscripten is at hand or EMSDK_INSTALL=1 lets this script fetch it).
#
# Engine: doomgeneric (GPL-2.0-or-later) at a pinned commit, fetched as a tarball and checked by sha256; port/ holds
# this bench's backends (GPL-2.0-or-later, as they link the engine). IWAD: Freedoom 0.13.0 (BSD-3-Clause), checked by
# sha256. id Software's commercial WADs are never used.
#
#   scripts/cmux-next/doom-timedemo/build.sh OUT
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="${1:?usage: build.sh OUT}"

DG_SHA=e257a09527062bfb986b6e5e0780839b6cbd5b71
DG_URL="https://codeload.github.com/ozkl/doomgeneric/tar.gz/$DG_SHA"
DG_SHA256=26f8f60daa6c6e4d3c01e5eac9fb700d592dede803d13ac848154ff356b2a2e7
FD_URL=https://github.com/freedoom/freedoom/releases/download/v0.13.0/freedoom-0.13.0.zip
FD_SHA256=3f9b264f3e3ce503b4fb7f6bdcb1f419d93c7b546f4df3e874dd878db9688f59
EMSDK_VERSION="${EMSDK_VERSION:-7.0.5}"

recipe="$(cat "$0" "$here"/port/* | shasum -a 256 | cut -c1-16)"
dest="$out/$recipe"
mkdir -p "$out"
if [[ -f "$dest/.done" ]]; then
  ln -sfn "$dest" "$out/current"
  echo "doom-timedemo build: cached $dest"
  exit 0
fi
work="$(mktemp -d "$out/.build.XXXXXX")"
trap 'rm -rf "$work"' EXIT

fetch() {  # URL SHA256 FILE: a download kept by its sha256 in $out/downloads, so a rebuild fetches nothing
  local kept="$out/downloads/$2"
  if [[ -s "$kept" && "$(shasum -a 256 "$kept" | cut -d' ' -f1)" == "$2" ]]; then cp "$kept" "$3"; return; fi
  # A stalled transfer (under 10 KB/s for 30 s) is retried, never waited on (2026-12-15: a GitHub release
  # download sat at 13 MB for 25 minutes).
  curl -fsSL --retry 3 --retry-all-errors --connect-timeout 20 --speed-limit 10000 --speed-time 30 -o "$3" "$1"
  got="$(shasum -a 256 "$3" | cut -d' ' -f1)"
  [[ "$got" == "$2" ]] || { echo "doom-timedemo build: $1: sha256 $got, expected $2" >&2; exit 1; }
  mkdir -p "$out/downloads" && cp "$3" "$kept.tmp.$$" && mv "$kept.tmp.$$" "$kept"
}

fetch "$DG_URL" "$DG_SHA256" "$work/dg.tgz"
fetch "$FD_URL" "$FD_SHA256" "$work/fd.zip"
tar -xzf "$work/dg.tgz" -C "$work"
src="$work/doomgeneric-$DG_SHA/doomgeneric"
(cd "$work" && unzip -q fd.zip)
mkdir -p "$work/stage/bin" "$work/stage/wad" "$work/stage/site"
cp "$work"/freedoom-0.13.0/freedoom1.wad "$work"/freedoom-0.13.0/freedoom2.wad "$work/stage/wad/"
cp "$work"/freedoom-0.13.0/COPYING.txt "$work/stage/wad/FREEDOOM-COPYING.txt"

# Native: the null, kitty and Cocoa backends (port/), no upstream file changed.
cp "$here"/port/dg_bench.c "$here"/port/dg_bench.h "$here"/port/doomgeneric_null.c "$here"/port/doomgeneric_kitty.c \
   "$here"/port/doomgeneric_cocoa.m "$here"/port/Info.plist "$here"/port/Makefile.bench "$src/"
make -C "$src" -f Makefile.bench -j"$(sysctl -n hw.ncpu)" doom-null doom-kitty Doom.app >"$work/native.log" 2>&1 \
  || { tail -40 "$work/native.log" >&2; exit 1; }
cp "$src/doom-null" "$src/doom-kitty" "$work/stage/bin/"
cp -R "$src/Doom.app" "$work/stage/"

# WASM: the page reports its timedemo to JS instead of exiting (port/g_game-timedemo.patch, emscripten only).
emcc_bin="$(command -v emcc || true)"
if [[ -z "$emcc_bin" && "${EMSDK_INSTALL:-1}" == 1 ]]; then
  emsdk="$out/emsdk-$EMSDK_VERSION"
  if [[ ! -x "$emsdk/upstream/emscripten/emcc" ]]; then
    git clone -q --depth 1 https://github.com/emscripten-core/emsdk.git "$emsdk"
    "$emsdk/emsdk" install "$EMSDK_VERSION" >/dev/null
    "$emsdk/emsdk" activate "$EMSDK_VERSION" >/dev/null
  fi
  # shellcheck disable=SC1091
  source "$emsdk/emsdk_env.sh" >/dev/null 2>&1
  emcc_bin="$(command -v emcc || true)"
fi
if [[ -n "$emcc_bin" ]]; then
  wsrc="$work/wasm"
  cp -R "$src" "$wsrc"
  patch -s -d "$wsrc" -p2 <"$here/port/g_game-timedemo.patch"
  cp "$here/port/doomgeneric_wasm.c" "$wsrc/"
  objs=()
  cf=(-O3 -flto -DDOOMGENERIC_RESX=320 -DDOOMGENERIC_RESY=200 -DNORMALUNIX -DLINUX -D_DEFAULT_SOURCE -w -I"$wsrc")
  for s in dummy am_map doomdef doomstat dstrings d_event d_items d_iwad d_loop d_main d_mode d_net f_finale f_wipe \
           g_game hu_lib hu_stuff info i_cdmus i_endoom i_joystick i_scale i_sound i_system i_timer memio m_argv \
           m_bbox m_cheat m_config m_controls m_fixed m_menu m_misc m_random p_ceilng p_doors p_enemy p_floor p_inter \
           p_lights p_map p_maputl p_mobj p_plats p_pspr p_saveg p_setup p_sight p_spec p_switch p_telept p_tick \
           p_user r_bsp r_data r_draw r_main r_plane r_segs r_sky r_things sha1 sounds statdump st_lib st_stuff \
           s_sound tables v_video wi_stuff w_checksum w_file w_main w_wad z_zone w_file_stdc i_input i_video \
           doomgeneric doomgeneric_wasm; do
    emcc "${cf[@]}" -c "$wsrc/$s.c" -o "$wsrc/$s.wo" &
    objs+=("$wsrc/$s.wo")
  done
  wait
  emcc -O3 -flto "${objs[@]}" -o "$work/stage/site/doom.js" -sALLOW_MEMORY_GROWTH=0 -sINITIAL_MEMORY=64MB \
    -sSTACK_SIZE=1MB -sEXIT_RUNTIME=0 -sFORCE_FILESYSTEM=1 -sEXPORTED_RUNTIME_METHODS=FS,callMain -sINVOKE_RUN=0 \
    -sENVIRONMENT=web,worker,node -sMODULARIZE=0 --closure 0
  cp "$here/port/index.html" "$work/stage/site/"
  cp "$work/stage/wad/freedoom1.wad" "$work/stage/site/"
else
  echo "doom-timedemo build: no emcc and EMSDK_INSTALL=0: no site/ (the browser surface reports it missing)" >&2
fi

rm -rf "$dest"
mv "$work/stage" "$dest"
touch "$dest/.done"
ln -sfn "$dest" "$out/current"
echo "doom-timedemo build: $dest"
