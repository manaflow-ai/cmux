#!/usr/bin/env bash
# Builds CCmuxAppFFI.xcframework: the ONE Rust library the cmux macOS app
# links (cmux-tui/crates/cmux-app-ffi = the remote desktop core C ABI + the
# sidebar layout reducer C ABI + the cmux-motion C ABI over one Rust
# runtime), as a dynamic library: libcmux_app_ffi.dylib, install name
# @rpath/libcmux_app_ffi.dylib. The app carries it at
# Contents/Frameworks/libcmux_app_ffi.dylib, which Xcode embeds from the package's dynamic xcframework,
# so a change to the FFI crates alone swaps that one file and restarts the app
# with its sessions kept (hot-apply.py's ffi part) instead of building the app.
# Apple's compact unwind encodes at most three personality routines per image;
# this library is an image of its own with Rust's one, and a new in-tree C ABI
# still joins it, never another Rust library. The headers keep their modules
# (CCmuxRdFFI, CCmuxLayoutReducerFFI, ...), so Swift imports do not change.
# Published by app-ffi-release.yml and pinned in
# Packages/macOS/CmuxNext/Package.swift.
#
# The library exports exactly the C ABIs the headers declare, as the static
# library did: cargo builds the crate's static library, and one clang
# -dynamiclib link per architecture force-loads it with that export list (every
# Rust and std symbol, rust_eh_personality included, stays local), the native
# libraries rustc names for it, and -dead_strip. dsymutil keeps the symbol
# names in the xcframework's dSYM before the library is stripped of them.
#
# Usage: build-app-ffi.sh [--list-exports | --list-headers]
# Environment:
#   CMUX_APP_FFI_ARCHS  macOS architectures, arm64 and/or x86_64 (default: host)
#   CMUX_APP_FFI_OUT    output directory (default: cmux-tui/target/cmux-app-ffi)
#   CMUX_APP_FFI_PERSIST_TARGET=1  keep cargo's target directory across runs, in the
#                       fleet's per-toolchain Rust target root (scripts/ci/fleet-rust-cache.sh),
#                       so a self-hosted runner recompiles only changed crates
set -euo pipefail
REPAIR_URL="https://github.com/manaflow-ai/cmuxterm-hq/blob/main/REPAIR.md"
trap 'echo "error: app FFI build failed; see $REPAIR_URL" >&2' ERR

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
crates="$repo_root/cmux-tui/crates"
crate_dir="$crates/cmux-app-ffi"
out_root="${CMUX_APP_FFI_OUT:-$repo_root/cmux-tui/target/cmux-app-ffi}"
case "$out_root" in ""|"/") echo "error: CMUX_APP_FFI_OUT must name a directory" >&2; exit 2 ;; esac
# Absolute: xcodebuild -create-xcframework takes the dSYM only by absolute path.
[[ "$out_root" == /* ]] || out_root="$PWD/$out_root"
lib_name="libcmux_app_ffi.a"
dylib_name="libcmux_app_ffi.dylib"
headers_in=("$crates/acpmux-client/include/acpmux_client.h:CAcpmuxClientFFI"
            "$crates/cmux-rd-ffi/include/cmux_rd_ffi.h:CCmuxRdFFI"
            "$crates/cmux-rd-core/include/cmux_screen_kit.h:CCmuxScreenKitFFI"
            "$crates/cmux-layout-reducer-ffi/include/cmux_layout_reducer_ffi.h:CCmuxLayoutReducerFFI"
            "$crates/cmux-palette-ranker/include/cmux_palette_ranker.h:CCmuxPaletteRankerFFI"
            "$crates/cmux-app-ffi/include/cmux_motion_ffi.h:CCmuxMotionFFI"
            "$crates/cmux-app-ffi/include/cmux_wallpaper_ffi.h:CCmuxWallpaperFFI"
            "$crates/cmux-app-ffi/include/cmux_launch_record.h:CCmuxLaunchRecordFFI"
            "$crates/cmux-launch-draft/include/cmux_launch_draft.h:CCmuxLaunchDraftFFI"
            "$crates/cmux-app-ffi/include/cmux_sign_clone_sweep.h:CCmuxSignCloneSweepFFI"
            "$crates/cmux-app-ffi/include/cmux_files_lister.h:CCmuxFilesListerFFI"
            "$crates/cmux-app-ffi/include/cmux_system_calendar.h:CCmuxSystemCalendarFFI"
            "$crates/cmux-app-ffi/include/cmux_settings.h:CCmuxSettingsFFI"
            "$crates/cmux-app-ffi/include/cmux_updater.h:CCmuxUpdaterFFI"
            "$crates/cmux-app-ffi/include/cmux_home.h:CCmuxHomeFFI"
            "$crates/cmux-app-ffi/include/cmux_interactivity.h:CCmuxInteractivityFFI"
            "$crates/cmux-launch-shell/include/cmux_launch_shell.h:CCmuxLaunchShellFFI"
            "$crates/cmux-layout-cache/include/cmux_layout_cache.h:CCmuxLayoutCacheFFI"
            "$crates/cmux-app-ffi/include/cmux_background_ready.h:CCmuxBackgroundReadyFFI"
            "$crates/cmux-agent-pane-policy/include/cmux_agent_pane_policy.h:CCmuxAgentPanePolicyFFI"
            "$crates/cmux-action-catalog/include/cmux_action_catalog.h:CCmuxActionCatalogFFI"
            "$crates/cmux-cookie-sync/include/cmux_cookie_sync.h:CCmuxCookieSyncFFI"
            "$crates/cmux-browser-profile/include/cmux_browser_profile.h:CCmuxBrowserProfileFFI"
            "$crates/cmux-daemon-conn-core/include/cmux_daemon_conn.h:CCmuxDaemonConnFFI"
            "$crates/cmux-daemon-launch-core/include/cmux_daemon_launch.h:CCmuxDaemonLaunchFFI"
            "$crates/cmux-health-core/include/cmux_health.h:CCmuxHealthFFI"
            "$crates/cmux-keymap/include/cmux_keymap.h:CCmuxKeymapFFI"
            "$crates/cmux-launch-image/include/cmux_launch_image.h:CCmuxLaunchImageFFI"
            "$crates/cmux-pane-pictures/include/cmux_pane_pictures.h:CCmuxPanePicturesFFI"
            "$crates/cmux-design-core/include/cmux_design.h:CCmuxDesignFFI"
            "$crates/cmux-chat-markdown/include/cmux_chat_markdown.h:CCmuxChatMarkdownFFI"
            "$crates/cmux-acpmux-remote-wire/include/cmux_acpmux_remote_wire.h:CCmuxAcpmuxRemoteWireFFI"
            "$crates/cmux-screenshots/include/cmux_screenshots.h:CCmuxScreenshotsFFI"
            "$crates/cmux-screen-stream/include/cmux_screen_stream.h:CCmuxScreenStreamFFI"
            "$crates/cmux-sdk-ffi/include/cmux_sdk_ffi.h:CCmuxSdkFFI"
            "$crates/cmux-terminal-prediction/include/cmux_terminal_prediction.h:CCmuxTerminalPredictionFFI"
            "$crates/cmux-update-prewarm-core/include/cmux_update_prewarm.h:CCmuxUpdatePrewarmFFI"
            "$crates/cmux-url-input/include/cmux_url_input.h:CCmuxURLInputFFI")

# Also available on Linux so the header/export contract needs no macOS build.
list_exports() {
  python3 -I - "${headers_in[@]}" <<'PY'
import re, sys

pat = re.compile(r"\b(?:cmux_|acpmux_client_|acpmux_page_driver_)[a-z0-9_]+(?=\()")
exports = set()
for entry in sys.argv[1:]:
    header_path = entry.split(":", 1)[0]
    with open(header_path, "r", encoding="utf-8", errors="replace") as f:
        for m in pat.finditer(f.read()):
            exports.add("_" + m.group(0))
for name in sorted(exports):
    print(name)
PY
}
if [[ "${1:-}" == --list-exports ]]; then
  list_exports
  exit
fi
# HEADER:MODULE per line, for the Linux parity check's header comparison.
if [[ "${1:-}" == --list-headers ]]; then
  printf '%s\n' "${headers_in[@]}"
  exit
fi

prism_hydrate="$repo_root/scripts/dev/prism-hydrate-artifacts.py"
if [[ "${CMUX_APP_FFI_NO_PRISM_CACHE:-0}" != 1 && -f "$prism_hydrate" ]] && command -v python3 >/dev/null 2>&1; then
  if MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"       python3 -I "$prism_hydrate" hydrate --artifact app-ffi --repo "$repo_root" --dest "$out_root" --strict --json >/dev/null 2>&1       && [[ -f "$out_root/CCmuxAppFFI.xcframework/Info.plist" && -f "$out_root/macos/$lib_name" && -f "$out_root/macos/$dylib_name" ]]; then
    echo "==> hydrated $out_root/CCmuxAppFFI.xcframework from Prism CAS" >&2
    printf 'built %s\n' "$out_root/CCmuxAppFFI.xcframework"
    exit 0
  fi
fi

for tool in cargo rustup xcodebuild lipo clang dsymutil strip codesign; do
  command -v "$tool" >/dev/null 2>&1 || { echo "error: $tool is required" >&2; exit 1; }
done

targets=()
for arch in ${CMUX_APP_FFI_ARCHS:-$(uname -m)}; do
  arch="${arch//,/ }"
  for one in $arch; do
    case "$one" in
      arm64|aarch64) targets+=(aarch64-apple-darwin) ;;
      x86_64) targets+=(x86_64-apple-darwin) ;;
      *) echo "error: unsupported architecture $one" >&2; exit 2 ;;
    esac
  done
done
installed="$(cd "$crate_dir" && rustup target list --installed)"
for target in "${targets[@]}"; do
  grep -Fxq "$target" < <(printf '%s\n' "$installed") || { echo "error: Rust target $target is not installed" >&2; exit 1; }
done

export CARGO_TARGET_DIR="$out_root/cargo"
# A self-hosted runner keeps cargo's target directory between runs. Under
# runner.temp, which is wiped after every job, each release compiled all ~250
# crates cold: 160-170 s of a 4m17s-4m33s arm64 cargo build went to dependencies,
# and 98-101 s to cmux-app-ffi itself (the staticlib and its fat LTO, which no
# compiler cache can reuse) in app FFI release runs 45777589600 and 45762822886 (2026-11-26).
# Cargo locks the directory against two builds at once, and its fingerprints
# include the toolchain, the target, the profile's LTO and RUSTFLAGS.
if [[ "${CMUX_APP_FFI_PERSIST_TARGET:-0}" == 1 ]]; then
  # shellcheck source=scripts/ci/fleet-rust-cache.sh
  source "$repo_root/scripts/ci/fleet-rust-cache.sh"
  # A directory that cannot be resolved or made keeps the job-private one: a
  # release never fails for want of a warm cache.
  if persistent="$(fleet_rust_target_dir cmux-app-ffi "" "$crate_dir")" && mkdir -p "$persistent"; then
    export CARGO_TARGET_DIR="$persistent"
    echo "==> persistent cargo target directory $CARGO_TARGET_DIR" >&2
  else
    echo "warning: no persistent cargo target directory; building cold in $CARGO_TARGET_DIR" >&2
  fi
fi
export MACOSX_DEPLOYMENT_TARGET=14.0
# Machine code only: Xcode's ld and nm cannot read a newer rustc's bitcode.
# Fat LTO keeps it so: rustc itself runs the one optimization over this crate,
# std and every dependency and writes machine code, so no bitcode reaches
# Xcode (iroh-ffi, the app's other Rust library, ships the same way). Without
# it every crate kept its own copy of each generic it instantiated and nothing
# was inlined across crates. CMUX_APP_FFI_LTO=off builds the old way, for
# scripts/measure/app-ffi-size.sh only.
lto="${CMUX_APP_FFI_LTO:-fat}"
case "$lto" in fat|off) ;; *) echo "error: CMUX_APP_FFI_LTO must be fat or off" >&2; exit 2 ;; esac
export CARGO_PROFILE_RELEASE_LTO="$lto"
# rustc refuses -C embed-bitcode=no together with LTO.
if [[ "$lto" == off ]]; then
  export RUSTFLAGS="${RUSTFLAGS:+$RUSTFLAGS }-C embed-bitcode=no"
fi
# The SQLite that rusqlite bundles here keeps each block's size in its own header
# instead of asking malloc_default_zone()->size(). That virtual zone follows zones[0]: the
# app's early delegating zone, then PartitionAlloc's once CEF loads, and neither owns
# SQLite's older blocks. A 0 there crashed nightly 4294166855401 at launch (#41049).
export LIBSQLITE3_FLAGS="${LIBSQLITE3_FLAGS:+$LIBSQLITE3_FLAGS }-DSQLITE_WITHOUT_ZONEMALLOC"

work="$(mktemp -d "${TMPDIR:-/tmp}/cmux-app-ffi.XXXXXX")"
trap 'rm -rf "$work"' EXIT
exports="$work/exports.txt"
list_exports > "$exports"

headers="$out_root/headers"
rm -rf "$headers"
python3 -I - "$headers" "${headers_in[@]}" <<'PY'
import os, shutil, sys

headers_root = sys.argv[1]
for entry in sys.argv[2:]:
    header, module = entry.split(":", 1)
    mod_dir = os.path.join(headers_root, module)
    os.makedirs(mod_dir, exist_ok=True)
    header_base = os.path.basename(header)
    shutil.copy2(header, os.path.join(mod_dir, header_base))
    with open(os.path.join(mod_dir, "module.modulemap"), "w", encoding="utf-8") as mf:
        mf.write(f'module {module} {{\n    header "{header_base}"\n    export *\n}}\n')
PY

mkdir -p "$out_root/macos"
built_static_libs=() built_natives=()
sha256_stdin() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  else
    echo "error: shasum or sha256sum is required" >&2
    return 1
  fi
}

hash_file_or_absent() {
  if [[ -f "$1" ]]; then
    sha256_stdin < "$1"
  else
    printf 'absent\n'
  fi
}

# Single-process key digest: replaces env|awk|sort + 6x shasum+awk forks per target
# with one python3 -I call (byte-identical SHA-256 key so warm caches stay valid).
native_static_libs_key() {
  local target="$1" static_lib="$2" rustc_ver
  rustc_ver="$(cd "$crate_dir" && rustc --version --verbose 2>/dev/null || rustc --version 2>/dev/null || printf 'unknown\n')"
  python3 -I - "$target" "$lto" "$rustc_ver" "$crate_dir" "$repo_root/cmux-tui/rust-toolchain.toml" "$static_lib" <<'PY'
import hashlib
import os
import sys

target, lto, rustc_ver, crate_dir, toolchain_path, static_lib = sys.argv[1:7]


def sha_or_absent(path: str) -> str:
    if not os.path.isfile(path):
        return "absent"
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


profile_env = "\n".join(
    f"{k}={v}" for k, v in sorted(os.environ.items()) if k.startswith("CARGO_PROFILE_RELEASE_")
)
payload = (
    f"v1\n"
    f"target={target}\n"
    f"profile=release\n"
    f"lto={lto}\n"
    f"profile_env={profile_env}\n"
    f"features={os.environ.get('CMUX_APP_FFI_FEATURES', '')}\n"
    f"deployment_target={os.environ.get('MACOSX_DEPLOYMENT_TARGET', '')}\n"
    f"rustflags={os.environ.get('RUSTFLAGS', '')}\n"
    f"encoded_rustflags={os.environ.get('CARGO_ENCODED_RUSTFLAGS', '')}\n"
    f"cargo_build_rustflags={os.environ.get('CARGO_BUILD_RUSTFLAGS', '')}\n"
    f"libsqlite3_flags={os.environ.get('LIBSQLITE3_FLAGS', '')}\n"
    f"rustc={rustc_ver}\n"
    f"toolchain={sha_or_absent(toolchain_path)}\n"
    f"cargo_lock={sha_or_absent(os.path.join(crate_dir, 'Cargo.lock'))}\n"
    f"cargo_toml={sha_or_absent(os.path.join(crate_dir, 'Cargo.toml'))}\n"
    f"build_rs={sha_or_absent(os.path.join(crate_dir, 'build.rs'))}\n"
    f"static_lib={sha_or_absent(static_lib)}\n"
)
print(hashlib.sha256(payload.encode("utf-8", "surrogateescape")).hexdigest())
PY
}

read_native_static_libs_cache() {
  local cache_file="$1" expected_key="$2"
  [[ -r "$cache_file" ]] || return 1
  local line1="" line2=""
  {
    IFS= read -r line1 || return 1
    IFS= read -r line2 || return 1
  } < "$cache_file"
  [[ "$line1" == "key=$expected_key" ]] || return 1
  [[ "$line2" == native=* ]] || return 1
  local value="${line2#native=}"
  [[ -n "$value" ]] || return 1
  printf '%s\n' "$value"
}

write_native_static_libs_cache() {
  local cache_file="$1" key="$2" value="$3"
  local tmp_file="${cache_file}.tmp.$$.${RANDOM:-0}"
  if printf 'key=%s\nnative=%s\n' "$key" "$value" > "$tmp_file" 2>/dev/null; then
    mv -f "$tmp_file" "$cache_file" 2>/dev/null || rm -f "$tmp_file" 2>/dev/null || true
  else
    rm -f "$tmp_file" 2>/dev/null || true
  fi
}

for target in "${targets[@]}"; do
  if [[ -f "$repo_root/scripts/cmux-next/lib/rust-cache-env.sh" ]]; then
    # shellcheck source=lib/rust-cache-env.sh
    source "$repo_root/scripts/cmux-next/lib/rust-cache-env.sh"
    cmux_next_rust_cache_env
  fi
  echo "==> cargo build cmux-app-ffi ($target)" >&2
  # --print native-static-libs: the system libraries and frameworks the static
  # library needs, which the dylib's own link names (the app's link did before).
  # When Cargo skips rustc on a warm unchanged build it prints no note, so we
  # cache the note beside the staticlib keyed on all inputs and only touch
  # src/lib.rs to re-extract on a cache miss (avoiding a ~100 s fat-LTO relink).
  build_slice() {
    if [[ -n "${CMUX_APP_FFI_FEATURES:-}" ]]; then
      (cd "$crate_dir" && cargo rustc --lib --locked --release --features "$CMUX_APP_FFI_FEATURES" --target "$target" -- --print native-static-libs) 2>&1 \
        | tee "$work/$target.cargo.log" >&2
    else
      (cd "$crate_dir" && cargo rustc --lib --locked --release --target "$target" -- --print native-static-libs) 2>&1 \
        | tee "$work/$target.cargo.log" >&2
    fi
  }
  run_build_slice() {
    if ! build_slice; then
      # A kept directory is one per Mac, shared by every runner on it. Every app FFI release
      # from 07:33Z to 10:53Z on 2026-11-27 failed there on four Macs with
      # `error[E0463]: can't find crate for cmux_embed_macros` (runs 45966494059, 45978120624,
      # 45983215588, 45985112967; no input or toolchain change since the green 45959223747),
      # so the FFI pin sat 336 min behind. A release never fails for want of a warm cache:
      # build cold in the job's own directory, as before the kept one.
      [[ "$CARGO_TARGET_DIR" != "$out_root/cargo" ]] || exit 1
      echo "warning: the build in the kept cargo target directory $CARGO_TARGET_DIR failed; building cold in $out_root/cargo" >&2
      echo "::warning title=app FFI kept target::the build in $CARGO_TARGET_DIR failed for $target; this release builds cold" >&2
      export CARGO_TARGET_DIR="$out_root/cargo"
      build_slice
    fi
  }
  run_build_slice
  static_lib="$CARGO_TARGET_DIR/$target/release/$lib_name"
  native_cache="$CARGO_TARGET_DIR/$target/release/${lib_name}.native-static-libs.cache"
  native="$(sed -n 's/^note: native-static-libs: //p' "$work/$target.cargo.log" | tail -n 1)"
  if [[ -n "$native" ]]; then
    if [[ -f "$static_lib" ]]; then
      cache_key="$(native_static_libs_key "$target" "$static_lib")"
      write_native_static_libs_cache "$native_cache" "$cache_key" "$native"
    fi
  else
    cache_key=""
    if [[ -f "$static_lib" ]]; then
      cache_key="$(native_static_libs_key "$target" "$static_lib")"
      native="$(read_native_static_libs_cache "$native_cache" "$cache_key" || true)"
    fi
    if [[ -n "$native" ]]; then
      echo "==> reused cached native-static-libs for $target (skipped lib.rs touch / relink)" >&2
    else
      echo "==> native-static-libs cache miss for $target; touching src/lib.rs to re-extract" >&2
      touch "$crate_dir/src/lib.rs"
      run_build_slice
      static_lib="$CARGO_TARGET_DIR/$target/release/$lib_name"
      native_cache="$CARGO_TARGET_DIR/$target/release/${lib_name}.native-static-libs.cache"
      native="$(sed -n 's/^note: native-static-libs: //p' "$work/$target.cargo.log" | tail -n 1)"
      [[ -n "$native" ]] || { echo "error: cargo printed no native-static-libs for $target" >&2; exit 1; }
      if [[ -f "$static_lib" ]]; then
        cache_key="$(native_static_libs_key "$target" "$static_lib")"
        write_native_static_libs_cache "$native_cache" "$cache_key" "$native"
      fi
    fi
  fi
  built_static_libs+=("$static_lib")
  built_natives+=("$native")
done

xcframework="$out_root/CCmuxAppFFI.xcframework"
lib="$out_root/macos/$dylib_name"
dsym="$out_root/macos/$dylib_name.dSYM"
xcframework_stamp_file="$out_root/CCmuxAppFFI.xcframework.stamp"
xcframework_stamp="$(
  {
    printf 'v1\ndeploy=%s\ntargets=%s\nfeatures=%s\nscript=%s\nexports=%s\n' \
      "$MACOSX_DEPLOYMENT_TARGET" \
      "${targets[*]}" \
      "${CMUX_APP_FFI_FEATURES:-}" \
      "$(hash_file_or_absent "${BASH_SOURCE[0]}")" \
      "$(hash_file_or_absent "$exports")"
    for entry in "${headers_in[@]}"; do
      header="${entry%%:*}"; module="${entry##*:}"
      printf 'header=%s:%s:%s\n' "$module" "$(basename "$header")" "$(hash_file_or_absent "$header")"
    done
    i=0
    for target in "${targets[@]}"; do
      printf 'slice=%s:%s:%s\n' "$target" "$(hash_file_or_absent "${built_static_libs[$i]}")" "${built_natives[$i]}"
      i=$((i + 1))
    done
  } | sha256_stdin
)"

if [[ -f "$xcframework/Info.plist" && -f "$lib" && -f "$out_root/macos/$lib_name" && -d "$dsym" \
      && -f "$xcframework_stamp_file" && "$(cat "$xcframework_stamp_file" 2>/dev/null || true)" == "$xcframework_stamp" ]] \
  && find "$xcframework" -name "$dylib_name" -type f 2>/dev/null | grep -q .; then
  echo "==> reused $xcframework (all FFI inputs unchanged)" >&2
  printf 'built %s\n' "$xcframework"
  exit 0
fi

rm -f "$xcframework_stamp_file"
rm -rf "$out_root/slices"
mkdir -p "$out_root/slices"
dylibs=() libs=()
i=0
for target in "${targets[@]}"; do
  static_lib="${built_static_libs[$i]}"
  native="${built_natives[$i]}"
  i=$((i + 1))
  # clang links libSystem itself (-lSystem, -lc and -lm are in it).
  native_libs=()
  for one in $native; do case "$one" in -lSystem|-lc|-lm) ;; *) native_libs+=("$one") ;; esac; done
  arch="${target%%-*}"; [[ "$arch" == aarch64 ]] && arch=arm64
  # One prelinked object whose only globals are the C ABIs: every Rust and std
  # symbol, rust_eh_personality included, becomes local (one copy per image).
  # It is also kept as a static archive (macos/libcmux_app_ffi.a, not in the
  # xcframework) for the Linux cross-compile parity check, which builds the same
  # object (scripts/ci/macos-cross.sh ffi).
  clang -target "$arch-apple-macos$MACOSX_DEPLOYMENT_TARGET" -r -nostdlib \
    -Wl,-force_load,"$static_lib" \
    -Wl,-exported_symbols_list,"$exports" -o "$work/$target.o"
  libtool -static -o "$out_root/slices/$target.a" "$work/$target.o"
  libs+=("$out_root/slices/$target.a")
  # The library: that object, the native libraries it needs, and -dead_strip.
  clang -target "$arch-apple-macos$MACOSX_DEPLOYMENT_TARGET" -dynamiclib -dead_strip \
    -install_name "@rpath/$dylib_name" -compatibility_version 1 -current_version 1 \
    -Wl,-exported_symbols_list,"$exports" -Wl,-headerpad_max_install_names \
    "$work/$target.o" "${native_libs[@]}" -o "$out_root/slices/$target.dylib"
  dylibs+=("$out_root/slices/$target.dylib")
done
if ((${#dylibs[@]} == 1)); then
  rm -f "$lib" "$out_root/macos/$lib_name"
  cp -c "${dylibs[0]}" "$lib" 2>/dev/null || cp -f "${dylibs[0]}" "$lib"
  cp -c "${libs[0]}" "$out_root/macos/$lib_name" 2>/dev/null || cp -f "${libs[0]}" "$out_root/macos/$lib_name"
else
  lipo -create "${dylibs[@]}" -output "$lib"
  lipo -create "${libs[@]}" -output "$out_root/macos/$lib_name"
fi
# The symbol names go into the dSYM (a crash report's Rust frames symbolicate
# from it), then out of the library, as strip-release-bundle.sh strips the app's
# own code. The strip drops the linker's ad hoc signature, and an arm64 Mach-O
# without one does not load, so it is signed ad hoc again; the release signer
# (scripts/sign-cmux-bundle.sh) signs it with the app's identity.
rm -rf "$dsym"
dsymutil "$lib" -o "$dsym"
strip -x "$lib"
codesign --force --sign - --timestamp=none "$lib"
rm -rf "$xcframework"
xcodebuild -create-xcframework -library "$lib" -headers "$headers" -debug-symbols "$dsym" \
  -output "$xcframework" >/dev/null
stamp_tmp="${xcframework_stamp_file}.tmp.$$.${RANDOM:-0}"
printf '%s\n' "$xcframework_stamp" > "$stamp_tmp" && mv -f "$stamp_tmp" "$xcframework_stamp_file"
if [[ "${CMUX_APP_FFI_NO_PRISM_CACHE:-0}" != 1 && -f "$prism_hydrate" ]] && command -v python3 >/dev/null 2>&1; then
  python3 -I "$prism_hydrate" publish --artifact app-ffi --repo "$repo_root" --src "$out_root" --json >/dev/null 2>&1 || true
fi
printf 'built %s\n' "$xcframework"
