#!/usr/bin/env bash
# Xcode "Embed CEF" phase of the cmux-next target. Puts the Chromium engine
# into the app bundle (plans/cmux-next/browser.md, "Distribution"):
#
#   Contents/Frameworks/Chromium Embedded Framework.framework   (artifact)
#   Contents/Frameworks/libcmux_cef_shim.dylib                  (CEFShim)
#   Contents/Frameworks/<PRODUCT_NAME> Helper.app               (+ GPU, Renderer, Plugin, Alerts)
#
# then signs them inside out with the build's identity (ad hoc for dev
# builds) through sign-cef.sh. Xcode signs the outer app afterwards; release
# signing (scripts/sign-cmux-bundle.sh) re-signs them with sign-cef.sh.
#
# The artifact ships CEF's flat framework (binary, Libraries/, Resources/ at
# the top). Xcode's product validation rejects that layout ("did not contain
# an Info.plist"), so the framework is embedded as a standard versioned
# bundle: Versions/A/{binary,Libraries,Resources}, Versions/Current -> A, and
# top-level symlinks. CEF and the helpers keep using the top-level paths.
#
# Idempotent: copies only what changed and skips signing when the embedded
# stamp (artifact, layout, shim, product name, identity) matches and the
# framework signature still verifies. When the artifact is unavailable (no
# network, no access to the private manaflow-ai/cef release) or
# CMUX_NEXT_SKIP_CEF=1, it removes any prior CEF payload before exiting 0: the
# app then reports the Chromium engine as unavailable. CMUX_NEXT_REQUIRE_CEF=1
# turns a missing artifact into a build failure (release and CEF verification
# builds).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FW_NAME="Chromium Embedded Framework.framework"
FW_BINARY="Chromium Embedded Framework"
source "$SCRIPT_DIR/cef-locale-allowlist.sh"
# Bump when the embedded layout changes so existing app bundles are redone.
LAYOUT="versioned-3-locale-fallback-allowlist-credits-license-stripped-libs-no-intro-sounds-trimmed-paks-kept-images-aliases-keep-distiller-no-gpu-shader-cache-gz-credits-no-swiftshader"

app="${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}"
frameworks="$app/Contents/Frameworks"
phase_stamp="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/embed-cef.stamp"
embed_cef_work_tmp=""
on_exit() {
  status=$?
  if [[ -n "$embed_cef_work_tmp" ]]; then
    rm -rf "$embed_cef_work_tmp"
  fi
  if (( status == 0 )); then
    mkdir -p "$(dirname "$phase_stamp")"
    printf 'completed\n' > "$phase_stamp"
  fi
  exit "$status"
}
trap on_exit EXIT
rm -f "$phase_stamp"

# The built-in full uBlock Origin (a Chromium extension, so it rides on this
# phase; it does not need the CEF artifact). Its own failures are warnings
# unless CMUX_NEXT_REQUIRE_UBLOCK=1.
"$SCRIPT_DIR/bundle-ublock.sh"

# Remove the complete CEF payload when this build explicitly has no CEF. A
# valid prior payload must not survive a skip, or a dependency-analysis stamp
# would make the app claim CEF is unavailable while still shipping stale code.
remove_embed() {
  rm -rf "${frameworks:?}/$FW_NAME" "${frameworks:?}/libcmux_cef_shim.dylib" "${app:?}/Contents/Resources/ChromiumLocales"
  for helper in "$frameworks"/*" Helper"*.app "$frameworks"/*" Chromium Host.app"; do
    if [[ -e "$helper" ]]; then rm -rf "$helper"; fi
  done
  return 0
}

if [[ "${CMUX_NEXT_SKIP_CEF:-0}" == "1" ]]; then
  echo "note: CMUX_NEXT_SKIP_CEF=1, not embedding CEF"
  remove_embed
  exit 0
fi
# Which artifacts this build needs. A universal build (ARCHS has both) embeds
# a lipo-merged framework (merge-cef-universal.sh) and a universal shim when
# the manifest has an x86_64 artifact; without one it embeds the arm64 engine
# and scripts/cmux-next/drop-cef-without-arch.sh removes it from the thin
# x86_64 variant. An x86_64-only build uses the x86_64 artifact alone.
want_arm=0; want_x86=0
[[ " ${ARCHS:-arm64} " == *" arm64 "* ]] && want_arm=1
[[ " ${ARCHS:-arm64} " == *" x86_64 "* ]] && want_x86=1
ensure_args=(--optional)
[[ "${CMUX_NEXT_REQUIRE_CEF:-0}" == "1" ]] && ensure_args=()
arm_dir=""; x86_dir=""
if (( want_arm && want_x86 )); then
  embed_cef_work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/embed-cef-parallel.XXXXXX")"
  # `${a[@]+...}`: bash 3.2 (Xcode's /bin/bash) treats an empty array as
  # unset under `set -u`, so CMUX_NEXT_REQUIRE_CEF=1 failed here.
  # Optional even with CMUX_NEXT_REQUIRE_CEF while the x86_64 engine is new:
  # a universal build then keeps the arm64 engine.
  "$SCRIPT_DIR/ensure-cef.sh" ${ensure_args[@]+"${ensure_args[@]}"} > "$embed_cef_work_tmp/arm_dir" &
  arm_ensure_pid=$!
  "$SCRIPT_DIR/ensure-cef.sh" --optional --arch x86_64 > "$embed_cef_work_tmp/x86_dir" &
  x86_ensure_pid=$!
  arm_ensure_rc=0; x86_ensure_rc=0
  wait "$arm_ensure_pid" || arm_ensure_rc=$?
  wait "$x86_ensure_pid" || x86_ensure_rc=$?
  if (( arm_ensure_rc != 0 )); then exit "$arm_ensure_rc"; fi
  if (( x86_ensure_rc != 0 )); then exit "$x86_ensure_rc"; fi
  arm_dir="$(cat "$embed_cef_work_tmp/arm_dir")"
  x86_dir="$(cat "$embed_cef_work_tmp/x86_dir")"
elif (( want_arm )); then
  arm_dir="$("$SCRIPT_DIR/ensure-cef.sh" ${ensure_args[@]+"${ensure_args[@]}"})"
elif (( want_x86 )); then
  x86_dir="$("$SCRIPT_DIR/ensure-cef.sh" --optional --arch x86_64)"
fi
# Two engine versions never merge: their resource paks differ and merge-cef-universal.sh refuses
# them (the manifest can pin x86_64 behind arm64, cmux.48 against cmux.52 on 2026-11-17). A
# universal build then keeps the arm64 engine and the thin x86_64 variant drops it, as with no
# x86_64 artifact at all.
if [[ -n "$arm_dir" && -n "$x86_dir" && "$(basename "$arm_dir")" != "$(basename "$x86_dir" | sed 's/-x86_64$//')" ]]; then
  echo "warning: the x86_64 CEF ($(basename "$x86_dir")) is not the arm64 engine ($(basename "$arm_dir")); embedding arm64 only, Intel ships without the Chromium engine"
  x86_dir=""
fi
cache_root="$("$SCRIPT_DIR/cef-cache-root.sh")"
shim_archs=()
if [[ -n "$arm_dir" && -n "$x86_dir" ]]; then
  cef_dir="$("$SCRIPT_DIR/merge-cef-universal.sh" "$arm_dir" "$x86_dir" "$cache_root/universal" | tail -n 1)"
  shim_archs=(arm64 x86_64)
elif [[ -n "$arm_dir" ]]; then
  cef_dir="$arm_dir"; shim_archs=(arm64)
elif [[ -n "$x86_dir" ]]; then
  cef_dir="$x86_dir"; shim_archs=(x86_64)
else
  cef_dir=""
fi
if [[ -z "$cef_dir" ]]; then
  echo "warning: no CEF artifact for ARCHS=${ARCHS:-}; not embedding CEF"
  remove_embed
  exit 0
fi

product="${PRODUCT_NAME:?}"
bundle_id="${PRODUCT_BUNDLE_IDENTIFIER:?}"
identity="${EXPANDED_CODE_SIGN_IDENTITY:-}"
[[ -z "$identity" ]] && identity="-"

# 1. Shim and helper binary, cached per artifact and shim source. The
# cache is content-addressed and its entries are immutable
# (build-cef-shim.sh), so concurrent builds from several worktrees share it
# without a lock.
# Each arch's shim builds against that arch's own dist; a universal build
# lipo-merges the two into a content-addressed directory.
shim_for() { # <arch> <dist>
  CMUX_CEF_ARCH="$1" "$SCRIPT_DIR/build-cef-shim.sh" "$2" "$cache_root/shim" | tail -n 1
}
if (( ${#shim_archs[@]} == 2 )); then
  if [[ -z "$embed_cef_work_tmp" ]]; then
    embed_cef_work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/embed-cef-parallel.XXXXXX")"
  fi
  shim_for arm64 "$arm_dir" > "$embed_cef_work_tmp/arm_shim" &
  arm_shim_pid=$!
  shim_for x86_64 "$x86_dir" > "$embed_cef_work_tmp/x86_shim" &
  x86_shim_pid=$!
  arm_shim_rc=0; x86_shim_rc=0
  wait "$arm_shim_pid" || arm_shim_rc=$?
  wait "$x86_shim_pid" || x86_shim_rc=$?
  if (( arm_shim_rc != 0 )); then exit "$arm_shim_rc"; fi
  if (( x86_shim_rc != 0 )); then exit "$x86_shim_rc"; fi
  arm_shim="$(cat "$embed_cef_work_tmp/arm_shim")"
  x86_shim="$(cat "$embed_cef_work_tmp/x86_shim")"
  universal_key="$(/usr/bin/python3 -I - "$arm_shim/.build-key" "$x86_shim/.build-key" <<'PY'
import hashlib, sys
a = open(sys.argv[1], "r", encoding="utf-8", errors="surrogateescape").read().rstrip("\n")
b = open(sys.argv[2], "r", encoding="utf-8", errors="surrogateescape").read().rstrip("\n")
print(hashlib.sha256(f"{a} {b}".encode("utf-8", "surrogateescape")).hexdigest())
PY
)"
  shim_out="$cache_root/shim/universal-${universal_key:0:16}"
  # A use refreshes the entry, so build-cef-shim.sh's week-old pruning of
  # this directory keeps it.
  touch -c "$shim_out" 2>/dev/null || true
  if [[ ! -f "$shim_out/.build-key" ]]; then
    shim_tmp="$(mktemp -d "$cache_root/shim/.universal.XXXXXX")"
    lipo -create "$arm_shim/libcmux_cef_shim.dylib" "$x86_shim/libcmux_cef_shim.dylib" -output "$shim_tmp/libcmux_cef_shim.dylib"
    lipo -create "$arm_shim/cmux-cef-helper" "$x86_shim/cmux-cef-helper" -output "$shim_tmp/cmux-cef-helper"
    lipo -create "$arm_shim/cmux-chromium-host" "$x86_shim/cmux-chromium-host" -output "$shim_tmp/cmux-chromium-host"
    chmod +x "$shim_tmp/cmux-cef-helper" "$shim_tmp/cmux-chromium-host"
    printf '%s' "$universal_key" > "$shim_tmp/.build-key"
    /usr/bin/python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$shim_tmp" "$shim_out" 2>/dev/null || rm -rf "$shim_tmp"
  fi
else
  shim_out="$(shim_for "${shim_archs[0]}" "$cef_dir")"
fi

# 2. Framework and shim.
mkdir -p "$frameworks"
# Signing rewrites the framework binary, so a plain rsync would recopy 367 MiB
# every build. Copy only when the artifact changed.
# Stamps live outside the bundle: any extra file in Contents/Frameworks breaks
# the app's signature ("code object is not signed at all").
stamp_dir="${DERIVED_FILE_DIR:-${TMPDIR:-/tmp}}/cmux-cef-embed"
mkdir -p "$stamp_dir"
source_stamp="$stamp_dir/source"
# Chromium ships 228 locale catalogs (55 languages in four grammatical genders,
# cef_chromium_locales). With a CEF that loads locale paks from outside its
# framework, every language's base catalog is kept and all but en (en-US, the
# fallback) leave the framework for Contents/Resources/ChromiumLocales, where
# scripts/cmux-next/language-packs.py makes each a first-use download (CMUX-570).
# Otherwise keep every catalog CEF resolves for cmux's 21 app languages and
# their regional macOS variants, including es_419, pt_PT and en_GB.
# Unsupported app languages bs and km fall back to en.
chromium_locales_dir="$app/Contents/Resources/ChromiumLocales"
# sign-cef.sh's own hash is in the key, so a change to its signing rules (the
# plain helper's allow-jit, say) re-signs a warm build and busts the ad-hoc
# embedded framework cache. Read cef-manifest.json once and hash sign-cef.sh in
# a single python3 -I call instead of 2 python3 + Perl shasum + cut spawns.
IFS=$'\t' read -r locales_outside chromium_version sign_rules < <(
  /usr/bin/python3 -I - "$SCRIPT_DIR/cef-manifest.json" "$SCRIPT_DIR/sign-cef.sh" <<'PY'
import hashlib, json, sys
with open(sys.argv[1], "r", encoding="utf-8") as mf:
    manifest = json.load(mf)
outside = 1 if manifest.get("locale_paks_outside_framework") is True else 0
chromium = str(manifest["chromium"])
h = hashlib.sha256()
with open(sys.argv[2], "rb") as sf:
    for chunk in iter(lambda: sf.read(65536), b""):
        h.update(chunk)
print(f"{outside}\t{chromium}\t{h.hexdigest()[:16]}")
PY
)
if (( locales_outside )); then
  CEF_LOCALE_ALLOWLIST="$(cef_chromium_locales)"
else
  CEF_LOCALE_ALLOWLIST="$(cef_locale_allowlist)"
fi
source_value="$cef_dir $LAYOUT locales-outside-$locales_outside"
if [[ "$identity" == "-" && "${CMUX_CEF_EMBED_CACHE:-1}" != "0" ]]; then
  source_value="$source_value adhoc-cache-$sign_rules"
fi
keep_cef_locale() {
  case $'\n'"$CEF_LOCALE_ALLOWLIST"$'\n' in
    *$'\n'"$1"$'\n'*) return 0 ;;
    *) return 1 ;;
  esac
}
prune_cef_locales() {
  local resources="$1" locale_dir locale
  local drop_dirs=()
  for locale_dir in "$resources"/*.lproj; do
    [[ -d "$locale_dir" ]] || continue
    locale="${locale_dir##*/}"
    locale="${locale%.lproj}"
    if ! keep_cef_locale "$locale"; then
      drop_dirs+=("$locale_dir")
    fi
  done
  if (( ${#drop_dirs[@]} > 0 )); then
    rm -rf "${drop_dirs[@]}"
  fi
}
clone_tree_fast() {
  local src="$1" dst="$2" dst_dir
  rm -rf "$dst"
  dst_dir="${dst%/*}"
  if [[ "$dst_dir" != "$dst" ]]; then
    mkdir -p "$dst_dir"
  fi
  if [[ "${OSTYPE:-}" == darwin* ]]; then
    if [[ -d "$src" && ! -L "$src" && -f "$SCRIPT_DIR/../ci/apfs_clone.py" ]] &&
      /usr/bin/python3 -I "$SCRIPT_DIR/../ci/apfs_clone.py" "$src" "$dst" 2>/dev/null; then
      return 0
    fi
    rm -rf "$dst"
    if /bin/cp -cR "$src" "$dst" 2>/dev/null; then
      return 0
    fi
    rm -rf "$dst"
  fi
  if command -v ditto >/dev/null 2>&1; then
    ditto "$src" "$dst"
  else
    cp -R "$src" "$dst"
  fi
}
prepare_cef_framework() {
  local fw="$1" locales_dest="$2"
  local item pak lib
  rm -rf "$fw"
  mkdir -p "$fw/Versions/A"
  for item in "$FW_BINARY" Libraries Resources; do
    clone_tree_fast "$cef_dir/$FW_NAME/$item" "$fw/Versions/A/$item"
  done
  prune_cef_locales "$fw/Versions/A/Resources"
  # Chrome's first-run intro sounds (IDR_INTRO_SOUND_*, 4.8 MB of FLAC that does
  # not compress) and the chrome:// pages cmux never shows (New Tab page,
  # History, Bookmarks, Password Manager, Chrome's omnibox popup and side
  # panels, its AI assistant: 4.8 MB), and the strings of those Chrome features in
  # every locale.pak (3.8 MB). Ids come from the artifact's own headers and the
  # framework's own WebUI resource maps; with none it leaves the paks as they are.
  if [[ -f "$fw/Versions/A/Resources/resources.pak" ]]; then
    /usr/bin/python3 -I "$SCRIPT_DIR/cef-pak-drop.py" "$fw/Versions/A/Resources/resources.pak" \
      "$cef_dir/include/cef_pack_resources.h" --webui "$fw/Versions/A/$FW_BINARY"
  fi
  local locale_paks=()
  for pak in "$fw/Versions/A/Resources"/*.lproj/locale.pak; do
    if [[ -f "$pak" ]]; then locale_paks+=("$pak"); fi
  done
  if (( ${#locale_paks[@]} > 0 )); then
    /usr/bin/python3 -I "$SCRIPT_DIR/cef-pak-drop.py" --strings "$cef_dir/include/cef_pack_strings.h" ${locale_paks[@]+"${locale_paks[@]}"}
  fi
  # Chromium recreates this precomputed GPU shader cache under its profile on
  # first use. It is architecture- and driver-specific, so shipping it costs
  # 0.9 MiB without removing any runtime capability.
  rm -f "$fw/Versions/A/Resources/gpu_shader_cache.bin"
  # The V8 code cache of Chromium's own chrome:// WebUI pages (webui_code_cache.<arch>.pak,
  # 3.7 MB since CEF 159). Only renderers read it, through AddOptionalDataPackFromPath
  # (chrome/app/chrome_main_delegate.cc), and only for chrome:// WebUI scripts, which
  # cmux never shows (cef-pak-drop.py above drops most of their pages). Without it such a
  # script compiles on first use, as it did before CEF 159; cmux's own pages never used it.
  rm -f "$fw/Versions/A/Resources"/webui_code_cache.*.pak
  # SwiftShader, Chromium's CPU Vulkan driver (libvk_swiftshader.dylib, its ICD
  # manifest and the Vulkan loader libvulkan.dylib: 16.0 MB). Chromium 157 on
  # macOS loads it only when a switch asks for it (--enable-unsafe-swiftshader,
  # --use-angle=swiftshader) or the AllowSwiftShaderFallback feature is on, which
  # it is not by default (ui/gl/gl_features.cc); cmux sets none of them. Without
  # them a blocked or crashed GPU falls back to software compositing, as it does
  # today. Chromium dlopens these files by path; nothing links them.
  rm -f "$fw/Versions/A/Libraries/libvk_swiftshader.dylib" "$fw/Versions/A/Libraries/vk_swiftshader_icd.json" \
    "$fw/Versions/A/Libraries/libvulkan.dylib" "$fw/Versions/A/Libraries/libvulkan.1.dylib"
  # Locale paks that download on first use leave the framework before it is
  # signed (its seal covers Resources); the app's own seal covers them until
  # language-packs.py moves them into their packs at signing.
  rm -rf "$locales_dest"
  if (( locales_outside )); then
    mkdir -p "$locales_dest"
    local locale_dir
    local move_dirs=()
    for locale_dir in "$fw/Versions/A/Resources"/*.lproj; do
      [[ -d "$locale_dir" && "${locale_dir##*/}" != en.lproj ]] || continue
      move_dirs+=("$locale_dir")
    done
    if (( ${#move_dirs[@]} > 0 )); then
      mv "${move_dirs[@]}" "$locales_dest/"
    fi
  fi
  # CEF's dylibs ship with local symbols and debug stabs. Drop them before
  # signing; exported symbols stay.
  for lib in "$fw/Versions/A/Libraries"/*.dylib; do
    if [[ -f "$lib" ]]; then "${CMUX_STRIP_TOOL:-strip}" -S -x "$lib"; fi
  done
  # Chromium's CREDITS.html (license notices), before signing seals Resources,
  # as CREDITS.html.gz (nothing reads it at runtime; chrome://credits is served
  # from resources.pak): the artifact's own file, else the INTERIM stock credits
  # for the pinned Chromium (chromium-credits/README.md). Release gate:
  # check-cef-credits.sh.
  if ! "$SCRIPT_DIR/install-cef-credits.sh" "$cef_dir" "$fw/Versions/A/Resources" "$chromium_version"; then
    if [[ "${CMUX_NEXT_REQUIRE_CEF:-0}" == "1" ]]; then
      echo "error: no Chromium CREDITS.html for this CEF; a release must ship it" >&2
      exit 1
    fi
    echo "warning: no Chromium CREDITS.html for this CEF; this dev build ships without it"
  fi
  # CEF's own LICENSE.txt (BSD-3-Clause): the artifact's, else the pinned stock
  # copy (cef-license/README.md). Release gate: bundle-map.json.
  "$SCRIPT_DIR/install-cef-license.sh" "$cef_dir" "$fw/Versions/A/Resources"
  ln -s A "$fw/Versions/Current"
  for item in "$FW_BINARY" Libraries Resources; do
    ln -s "Versions/Current/$item" "$fw/$item"
  done
}

framework_cloned_signed=0
cef_dir_base="${cef_dir%/}"
cef_dir_base="${cef_dir_base##*/}"
if [[ ! -f "$source_stamp" || ! -L "$frameworks/$FW_NAME/Versions/Current" || "$(<"$source_stamp")" != "$source_value" ]]; then
  if [[ "$identity" == "-" && "${CMUX_CEF_EMBED_CACHE:-1}" != "0" ]]; then
    # Dev (ad-hoc) builds across all tags/worktrees share one content-addressed,
    # already-prepared and ad-hoc-signed framework in $cache_root/embedded/.
    # Each dev build APFS-clones it (clonefile(2), ~10 ms, 0 extra physical
    # blocks) instead of copying, pak-trimming, stripping and signing 290 MiB
    # again. Release/team-signed builds (identity != "-") skip this cache so
    # timestamps and CMUX_CEF_REUSE_FRAMEWORK behave identically.
    embed_key="$(/usr/bin/python3 -I - \
      "$source_value" "$chromium_version" "${CMUX_STRIP_TOOL:-strip}" \
      "$cef_dir/$FW_NAME/$FW_BINARY" "$cef_dir/$FW_NAME/Resources/resources.pak" "$cef_dir/$FW_NAME/Libraries/libcef_sandbox.dylib" \
      "$SCRIPT_DIR/embed-cef.sh" "$SCRIPT_DIR/cef-pak-drop.py" "$SCRIPT_DIR/cef-locale-allowlist.sh" <<'PY'
import hashlib, os, sys

source_value, chromium_version, strip_tool = sys.argv[1:4]
stat_paths = sys.argv[4:7]
hash_paths = sys.argv[7:10]

parts = []
for p in stat_paths:
    try:
        st = os.stat(p)
        parts.append(f"{p}:{st.st_size}:{st.st_mtime_ns}")
    except OSError:
        parts.append(f"{p}:missing")
input_sig = "|".join(parts)

hashes = []
for p in hash_paths:
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    hashes.append(h.hexdigest())
script_hashes = " ".join(hashes) + " "

payload = f"{source_value}\n{chromium_version}\n{input_sig}\n{script_hashes}\n{strip_tool}".encode("utf-8", "surrogateescape")
print(hashlib.sha256(payload).hexdigest()[:16])
PY
)"
    embed_cache_dir="$cache_root/embedded"
    embed_cache_entry="$embed_cache_dir/${cef_dir_base}-${embed_key}"
    if [[ ! -f "$embed_cache_entry/.ready" ]]; then
      mkdir -p "$embed_cache_dir"
      cache_stage="$(mktemp -d "$embed_cache_dir/.stage.XXXXXX")"
      stage_app="$cache_stage/App.app"
      mkdir -p "$stage_app/Contents/Frameworks"
      if prepare_cef_framework "$stage_app/Contents/Frameworks/$FW_NAME" "$stage_app/Contents/Resources/ChromiumLocales" &&
        "$SCRIPT_DIR/sign-cef.sh" "$stage_app" "-" --framework-only; then
        printf '%s\n' "$source_value" > "$cache_stage/.ready"
        /usr/bin/python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$cache_stage" "$embed_cache_entry" 2>/dev/null || rm -rf "$cache_stage"
      else
        rm -rf "$cache_stage"
        exit 1
      fi
    fi
    touch -c "$embed_cache_entry" 2>/dev/null || true
    clone_tree_fast "$embed_cache_entry/App.app/Contents/Frameworks/$FW_NAME" "$frameworks/$FW_NAME"
    rm -rf "$chromium_locales_dir"
    if (( locales_outside )) && [[ -d "$embed_cache_entry/App.app/Contents/Resources/ChromiumLocales" ]]; then
      clone_tree_fast "$embed_cache_entry/App.app/Contents/Resources/ChromiumLocales" "$chromium_locales_dir"
    fi
    framework_cloned_signed=1
  else
    prepare_cef_framework "$frameworks/$FW_NAME" "$chromium_locales_dir"
  fi
  printf '%s' "$source_value" > "$source_stamp"
fi
# Signing also rewrites the shim and helper binaries, so compare against the
# shim build key, not the bytes.
shim_key="$(<"$shim_out/.build-key")"
binary_stamp="$stamp_dir/binaries"
[[ -f "$binary_stamp" && "$(<"$binary_stamp")" == "$shim_key $product" ]] && binaries_current=1 || binaries_current=0
copy_if_changed() {
  if (( binaries_current )) && [[ -f "$2" ]]; then
    return 0
  fi
  # Remove first: overwriting a signed Mach-O in place gets it SIGKILLed.
  rm -f "$2"
  if [[ "${OSTYPE:-}" == darwin* ]]; then
    /bin/cp -c "$1" "$2" 2>/dev/null || cp "$1" "$2"
  else
    cp "$1" "$2"
  fi
}
copy_if_changed "$shim_out/libcmux_cef_shim.dylib" "$frameworks/libcmux_cef_shim.dylib"

# 3. Helper apps. CEF derives the variant names from the base helper name.
min_os="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
kinds=("" " (GPU)" " (Renderer)" " (Plugin)" " (Alerts)")
suffixes=("" ".gpu" ".renderer" ".plugin" ".alerts")
wanted=()
for i in "${!kinds[@]}"; do
  name="$product Helper${kinds[$i]}"
  wanted+=("$name.app")
  contents="$frameworks/$name.app/Contents"
  mkdir -p "$contents/MacOS"
  copy_if_changed "$shim_out/cmux-cef-helper" "$contents/MacOS/$name"
  plist="$contents/Info.plist"
  tmp_plist="$(mktemp)"
  cat > "$tmp_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>$name</string>
  <key>CFBundleExecutable</key><string>$name</string>
  <key>CFBundleIdentifier</key><string>$bundle_id.helper${suffixes[$i]}</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${MARKETING_VERSION:-1.0}</string>
  <key>CFBundleVersion</key><string>${CURRENT_PROJECT_VERSION:-1}</string>
  <key>LSEnvironment</key><dict><key>MallocNanoZone</key><string>0</string></dict>
  <key>LSFileQuarantineEnabled</key><true/>
  <key>LSMinimumSystemVersion</key><string>$min_os</string>
  <key>LSUIElement</key><string>1</string>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
PLIST
  chmod 0644 "$tmp_plist"
  if ! cmp -s "$tmp_plist" "$plist"; then mv "$tmp_plist" "$plist"; else rm -f "$tmp_plist"; fi
  chmod 0644 "$plist"
done
# Helpers left over from another product name (a renamed tag).
for existing in "$frameworks"/*" Helper"*.app; do
  [[ -e "$existing" ]] || continue
  base="${existing##*/}"
  keep=0
  for w in "${wanted[@]}"; do [[ "$w" == "$base" ]] && keep=1; done
  (( keep )) || rm -rf "$existing"
done

# 3b. The Chromium host app (prototype behind browserHost.helperPrototype,
# plans/cmux-next/cef-helper-app-DESIGN.md): Chromium's browser process in an
# app of its own, which uses the helpers above for its child processes. Debug
# builds only, so Release, RC and NIGHTLY bundles do not change.
host_app="$frameworks/$product Chromium Host.app"
if [[ "${CONFIGURATION:-}" == "Debug" ]]; then
  host_name="$product Chromium Host"
  mkdir -p "$host_app/Contents/MacOS"
  copy_if_changed "$shim_out/cmux-chromium-host" "$host_app/Contents/MacOS/$host_name"
  tmp_plist="$(mktemp)"
  cat > "$tmp_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>$host_name</string>
  <key>CFBundleExecutable</key><string>$host_name</string>
  <key>CFBundleIdentifier</key><string>$bundle_id.chromium-host</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$host_name</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${MARKETING_VERSION:-1.0}</string>
  <key>CFBundleVersion</key><string>${CURRENT_PROJECT_VERSION:-1}</string>
  <key>LSEnvironment</key><dict><key>MallocNanoZone</key><string>0</string></dict>
  <key>LSMinimumSystemVersion</key><string>$min_os</string>
  <key>LSUIElement</key><string>1</string>
  <key>NSPrincipalClass</key><string>ChromiumHostApplication</string>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
PLIST
  chmod 0644 "$tmp_plist"
  if ! cmp -s "$tmp_plist" "$host_app/Contents/Info.plist"; then mv "$tmp_plist" "$host_app/Contents/Info.plist"; else rm -f "$tmp_plist"; fi
  chmod 0644 "$host_app/Contents/Info.plist"
else
  rm -rf "$host_app"
fi

printf '%s' "$shim_key $product" > "$binary_stamp"

# 4. Sign inside out, unless nothing changed since the last signature.
stamp="$stamp_dir/signed"
stamp_value="$cef_dir_base $LAYOUT $shim_key $product $identity $sign_rules"
if [[ -f "$stamp" && "$(<"$stamp")" == "$stamp_value" ]] &&
  codesign --verify "$frameworks/$FW_NAME" >/dev/null 2>&1 &&
  codesign --verify "$frameworks/$product Helper.app" >/dev/null 2>&1; then
  exit 0
fi

if (( framework_cloned_signed )); then
  CMUX_CEF_SKIP_FRAMEWORK_SIGN=1 "$SCRIPT_DIR/sign-cef.sh" "$app" "$identity"
else
  "$SCRIPT_DIR/sign-cef.sh" "$app" "$identity"
fi
printf '%s' "$stamp_value" > "$stamp"
echo "==> embedded CEF $cef_dir_base into $app"
