#!/usr/bin/env bash
# Builds the CEF glue for cmux-next from the pinned artifact:
#   libcef_dll_wrapper.a      CEF's C++ wrapper (from the artifact's libcef_dll/,
#                             cached separately so shim-only edits reuse it)
#   libcmux_cef_shim.dylib    Packages/macOS/CmuxNext/CEFShim (C ABI for Swift)
#   cmux-cef-helper           the subprocess binary for the helper apps
#   cmux-rb-host-helper       the subprocess binary for the remote browser
#                             host's helper apps (embed-remote-browser-host.sh)
#   cmux-chromium-host        Chromium's browser process as an app of its own
#                             (prototype, plans/cmux-next/cef-helper-app-DESIGN.md;
#                             embed-cef.sh bundles it in Debug builds only)
#
# Usage: build-cef-shim.sh <cef_dir> <cache_dir>
# Prints the output directory on stdout (progress goes to stderr); exits
# non-zero on compile errors. The output is content-addressed,
# <cache_dir>/<artifact>-<key>, where the key hashes the artifact, the shim
# header (the ABI identity) and sources, this script, clang and the target:
# bytes and repository-relative names only, never a checkout path, so a later
# checkout (each build step has its own directory) reuses the entry.
# A finished directory is never changed or deleted, so worktrees and
# concurrent builds that share the cache cannot disturb each other: a build
# writes to a private temporary directory and renames it into place; when
# another build got there first, that result is used.
set -euo pipefail

CEF_DIR="${1:?usage: build-cef-shim.sh <cef_dir> <cache_dir>}"
CACHE_DIR="${2:?usage: build-cef-shim.sh <cef_dir> <cache_dir>}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SHIM_DIR="$REPO_ROOT/Packages/macOS/CmuxNext/CEFShim"
# The public header lives in the Swift target (it is also a SwiftPM resource
# there). Its SHA-256 is the ABI identity on both sides; see the header.
SHIM_HEADER_DIR="$REPO_ROOT/Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/Shim"
SHIM_HEADER="$SHIM_HEADER_DIR/cmux_cef_shim.h"
ARCH="${CMUX_CEF_ARCH:-arm64}"
MIN_OS="${CMUX_CEF_MIN_OS:-14.0}"

CXX="$(xcrun --sdk macosx --find clang++)"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
CXX_VERSION="$("$CXX" --version | head -n 1)"

# -Oz + -DNDEBUG (matching CEF Release CMake): libcef_dll_wrapper is C/C++ ABI
# glue linked into libcmux_cef_shim.dylib and copied into 10 helper apps; -Oz
# cuts code size across all 11 binaries and -DNDEBUG strips wrapper DCHECKs and
# absolute build-host __FILE__ paths from __cstring.
wrapper_common=(
  -arch "$ARCH" -mmacosx-version-min="$MIN_OS" -Oz -DNDEBUG
  -std=c++20 -fno-exceptions -fno-rtti -fno-strict-aliasing -fstack-protector -funwind-tables
  -fvisibility=hidden -fvisibility-inlines-hidden -fobjc-call-cxx-cdtors
  -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS
  -Wno-deprecated-declarations -Wno-undefined-var-template -Werror=unguarded-availability-new
)
common=(
  "${wrapper_common[@]}"
  -isysroot "$SDK"
  -I"$CEF_DIR"
)

# Compute ABI_ID, wrapper_key, and key in one python3 -I call instead of ~18
# cat/find/sort/xargs/6x Perl shasum/4x awk forks on every warm build.
read -r ABI_ID wrapper_key key < <(
  python3 -I - "$CEF_DIR" "$SDK" "$SHIM_DIR" "$SHIM_HEADER" "${BASH_SOURCE[0]}" "$CXX_VERSION" "$ARCH" "$MIN_OS" "${wrapper_common[@]}" <<'PY'
import hashlib
import os
import sys

cef_dir, sdk, shim_dir, shim_header, script_path, cxx_version, arch, min_os = sys.argv[1:9]
wrapper_common = sys.argv[9:]


def sha_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


abi_id = sha_file(shim_header)


artifact_path = os.path.join(cef_dir, "CMUX-ARTIFACT.json")
if not os.path.isfile(artifact_path):
    artifact_path = os.path.join(cef_dir, "archive.json")
with open(artifact_path, "rb") as f:
    artifact_bytes = f.read()

sdk_json = os.path.join(sdk, "SDKSettings.json")
sdk_plist = os.path.join(sdk, "SDKSettings.plist")
if os.path.isfile(sdk_json):
    sdk_digest = sha_file(sdk_json)
elif os.path.isfile(sdk_plist):
    sdk_digest = sha_file(sdk_plist)
else:
    sdk_digest = "sdk-none"

wh = hashlib.sha256()
wh.update(artifact_bytes)
wh.update(b"wrapper-v1\n")
for flag in wrapper_common:
    wh.update((flag + "\n").encode("utf-8", "surrogateescape"))
wh.update(f"{cxx_version}\n{sdk_digest}\n{arch} {min_os}\n".encode("utf-8", "surrogateescape"))
wrapper_key = wh.hexdigest()

shim_files = []
stack = [("", shim_dir)]
while stack:
    rel_dir, abs_dir = stack.pop()
    with os.scandir(abs_dir) as it:
        for entry in it:
            rel = f"{rel_dir}/{entry.name}" if rel_dir else entry.name
            if entry.is_dir(follow_symlinks=False):
                stack.append((rel, entry.path))
            elif entry.is_file(follow_symlinks=False) and (entry.name.endswith(".h") or entry.name.endswith(".mm")):
                shim_files.append((f"./{rel}", entry.path))
shim_files.sort()

kh = hashlib.sha256()
kh.update(artifact_bytes)
for rel_dot, full_path in shim_files:
    kh.update(f"{sha_file(full_path)}  {rel_dot}\n".encode("utf-8", "surrogateescape"))
kh.update(f"abi {abi_id}\n{sha_file(script_path)}  -\n{cxx_version}\n{arch} {min_os}\n".encode("utf-8", "surrogateescape"))
build_key = kh.hexdigest()

print(f"{abi_id} {wrapper_key} {build_key}")
PY
)
CEF_BASENAME="${CEF_DIR%/}"
CEF_BASENAME="${CEF_BASENAME##*/}"
WRAPPER_DIR="$CACHE_DIR/wrapper-${CEF_BASENAME}-${wrapper_key:0:16}"
WRAPPER_LIB="$WRAPPER_DIR/libcef_dll_wrapper.a"
wrapper_complete() {
  [[ -f "$1/.wrapper-key" && "$(<"$1/.wrapper-key")" == "$wrapper_key" && -f "$1/libcef_dll_wrapper.a" ]]
}
FINAL_DIR="$CACHE_DIR/${CEF_BASENAME}-${key:0:16}"
complete() { [[ -f "$1/.build-key" && "$(<"$1/.build-key")" == "$key" && -f "$1/libcmux_cef_shim.dylib" && -x "$1/cmux-cef-helper" && -x "$1/cmux-rb-host-helper" && -x "$1/cmux-chromium-host" ]]; }
# A use refreshes the entry's mtime, so the week-old pruning below (here and
# in other builds) removes only entries no build used for a week.
touch -c "$FINAL_DIR" "$WRAPPER_DIR" 2>/dev/null || true
if complete "$FINAL_DIR"; then
  echo "$FINAL_DIR"
  exit 0
fi

mkdir -p "$CACHE_DIR"
OUT_DIR=""
WRAPPER_OUT=""
cleanup() {
  [[ -n "${OUT_DIR:-}" ]] && rm -rf "$OUT_DIR"
  [[ -n "${WRAPPER_OUT:-}" ]] && rm -rf "$WRAPPER_OUT"
  return 0
}
trap cleanup EXIT

jobs="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
export CXX CEF_DIR

# Wrapper: every translation unit under libcef_dll, as its CMake target does.
# Cached separately by CEF artifact, toolchain, arch, and flags so edits to
# CEFShim sources or cmux_cef_shim.h reuse libcef_dll_wrapper.a without
# recompiling CEF's C++ wrapper from scratch.
# The flags reach each compile as one argument per array element, never as one
# string split again by the shell: CEF_DIR may live under
# "/Library/Application Support", and a split -I path broke every compile
# (tests/build-cef-shim-paths.test.sh).
if ! wrapper_complete "$WRAPPER_DIR"; then
  WRAPPER_OUT="$(mktemp -d "$CACHE_DIR/.building-wrapper.XXXXXX")"
  echo "==> building CEF wrapper into $WRAPPER_DIR" >&2
  mkdir -p "$WRAPPER_OUT/obj/wrapper"
  export WRAPPER_OUT
  (cd "$CEF_DIR/libcef_dll" && find . -type f \( -name '*.cc' -o -name '*.mm' \) -print0) |
    xargs -0 -P "$jobs" -I{} sh -c '
      src="$1"
      shift
      obj="$WRAPPER_OUT/obj/wrapper/$(printf "%s" "$src" | sed "s#^\./##; s#/#_#g").o"
      "$CXX" "$@" -DWRAPPING_CEF_SHARED -c "$CEF_DIR/libcef_dll/$src" -o "$obj"
    ' _ {} "${common[@]}" || { echo "error: CEF wrapper compile failed" >&2; exit 1; }
  libtool -static -no_warning_for_no_symbols -o "$WRAPPER_OUT/libcef_dll_wrapper.a" "$WRAPPER_OUT"/obj/wrapper/*.o
  rm -rf "$WRAPPER_OUT/obj"
  printf '%s' "$wrapper_key" > "$WRAPPER_OUT/.wrapper-key"
  if ! /usr/bin/python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$WRAPPER_OUT" "$WRAPPER_DIR" 2>/dev/null; then
    wrapper_complete "$WRAPPER_DIR" || { echo "error: $WRAPPER_DIR exists but is incomplete" >&2; exit 1; }
    rm -rf "$WRAPPER_OUT"
  fi
  WRAPPER_OUT=""
else
  echo "==> reusing cached CEF wrapper $WRAPPER_DIR" >&2
fi

OUT_DIR="$(mktemp -d "$CACHE_DIR/.building.XXXXXX")"
echo "==> building CEF shim into $FINAL_DIR" >&2
mkdir -p "$OUT_DIR/obj/shim"
export OUT_DIR SHIM_DIR SHIM_HEADER_DIR ABI_ID

(cd "$SHIM_DIR/src" && find . -maxdepth 1 -type f -name '*.mm' -print0 | LC_ALL=C sort -z) |
  xargs -0 -P "$jobs" -I{} sh -c '
    src="$1"
    shift
    base="${src#./}"
    "$CXX" "$@" -I"$SHIM_DIR" -I"$SHIM_HEADER_DIR" -DCMUX_CEF_SHIM_ABI_ID="\"$ABI_ID\"" \
      -c "$SHIM_DIR/src/$base" -o "$OUT_DIR/obj/shim/$base.o"
  ' _ {} "${common[@]}" || { echo "error: CEF shim compile failed" >&2; exit 1; }

# CEFShimLibrary.swift resolves only cmux_shim_* symbols via dlsym. Restricting
# exports to _cmux_shim_* + -dead_strip lets ld drop unreferenced CEF wrapper
# objects and ~240 unused _cef_* dynamic-loader thunks from libcmux_cef_shim.dylib.
link_pids=()
"$CXX" -arch "$ARCH" -isysroot "$SDK" -mmacosx-version-min="$MIN_OS" -dynamiclib \
  -Wl,-dead_strip -Wl,-exported_symbol,_cmux_shim_* \
  -install_name "@rpath/libcmux_cef_shim.dylib" \
  -o "$OUT_DIR/libcmux_cef_shim.dylib" \
  "$OUT_DIR/obj/shim/shim_process.mm.o" "$OUT_DIR/obj/shim/shim_client.mm.o" "$OUT_DIR/obj/shim/shim_browser.mm.o" \
  "$OUT_DIR/obj/shim/shim_site.mm.o" "$OUT_DIR/obj/shim/shim_devtools.mm.o" \
  "$OUT_DIR/obj/shim/shim_windows.mm.o" "$OUT_DIR/obj/shim/shim_proxy.mm.o" \
  "$OUT_DIR/obj/shim/shim_extensions_ui.mm.o" "$OUT_DIR/obj/shim/shim_webstore.mm.o" \
  "$OUT_DIR/obj/shim/shim_cookie_import.mm.o" "$OUT_DIR/obj/shim/shim_browsing_data.mm.o" \
  "$OUT_DIR/obj/shim/shim_password_import.mm.o" "$OUT_DIR/obj/shim/shim_passkeys.mm.o" \
  "$OUT_DIR/obj/shim/shim_password_core.mm.o" "$OUT_DIR/obj/shim/shim_history_actor.mm.o" \
  "$OUT_DIR/obj/shim/shim_devtools_protocol.mm.o" "$OUT_DIR/obj/shim/shim_prefs.mm.o" \
  "$OUT_DIR/obj/shim/shim_page_scheme.mm.o" "$OUT_DIR/obj/shim/shim_downloads.mm.o" \
  "$OUT_DIR/obj/shim/shim_background.mm.o" "$OUT_DIR/obj/shim/shim_bookmarks.mm.o" \
  "$OUT_DIR/obj/shim/shim_permissions.mm.o" "$OUT_DIR/obj/shim/shim_helper_host.mm.o" \
  "$OUT_DIR/obj/shim/shim_file_dialog.mm.o" "$OUT_DIR/obj/shim/shim_in_tree.mm.o" \
  "$OUT_DIR/obj/shim/shim_js_dialog.mm.o" \
  "$OUT_DIR/obj/shim/shim_capture.mm.o" "$OUT_DIR/obj/shim/capture_client.mm.o" \
  "$OUT_DIR/obj/shim/shim_location.mm.o" "$OUT_DIR/obj/shim/location_sessions.mm.o" \
  "$WRAPPER_LIB" -framework AppKit -framework Cocoa -framework IOSurface -lobjc -lz &
link_pids+=("$!")

# The helpers are copied into five helper apps each. -dead_strip (as CEF's own
# CMake links every target) keeps only the wrapper code each one reaches. The
# sandbox is not in these binaries: CefScopedSandboxContext (cef_sandbox_mac.h)
# loads Libraries/libcef_sandbox.dylib first thing in main, before the framework.
link_exe() {
  local out="$1" main="$2"
  shift 2
  "$CXX" -arch "$ARCH" -isysroot "$SDK" -mmacosx-version-min="$MIN_OS" -Wl,-dead_strip -Wl,-no_exported_symbols \
    -o "$OUT_DIR/$out" "$OUT_DIR/obj/shim/$main.o" \
    "$WRAPPER_LIB" -framework AppKit -framework Cocoa -framework IOSurface "$@"
}
link_exe cmux-cef-helper helper_main.mm &
link_pids+=("$!")
link_exe cmux-rb-host-helper rb_host_helper_main.mm &
link_pids+=("$!")
link_exe cmux-chromium-host browser_host_main.mm -framework QuartzCore &
link_pids+=("$!")

link_status=0
for pid in "${link_pids[@]}"; do
  wait "$pid" || link_status=1
done
(( link_status == 0 )) || { echo "error: CEF shim link failed" >&2; exit 1; }

rm -rf "$OUT_DIR/obj"
printf '%s' "$key" > "$OUT_DIR/.build-key"
# Atomic publish: rename(2) fails when the target already exists (another
# build published the same key meanwhile, from the same inputs); keep that.
if ! /usr/bin/python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$OUT_DIR" "$FINAL_DIR" 2>/dev/null; then
  complete "$FINAL_DIR" || { echo "error: $FINAL_DIR exists but is incomplete" >&2; exit 1; }
  rm -rf "$OUT_DIR"
fi
OUT_DIR=""
# Entries of older inputs: drop those unused for a week (and stale
# temporary directories of crashed builds).
find "$CACHE_DIR" -mindepth 1 -maxdepth 1 -type d -mtime +7 ! -path "$FINAL_DIR" ! -path "$WRAPPER_DIR" -exec rm -rf {} + 2>/dev/null || true
echo "==> CEF shim ready (abi ${ABI_ID:0:12})" >&2
{
  _mtmp="$(mktemp -d)"
  for _f in libcmux_cef_shim.dylib cmux-cef-helper cmux-rb-host-helper cmux-chromium-host; do
    cp "$FINAL_DIR/$_f" "$_mtmp/$_f"
    strip -x "$_mtmp/$_f"
    printf "MEASURE %s raw=%s stripped=%s exports=%s\n" "$_f" "$(stat -f %z "$FINAL_DIR/$_f")" "$(stat -f %z "$_mtmp/$_f")" "$(nm -gU "$_mtmp/$_f" 2>/dev/null | wc -l | tr -d " ")"
  done
  size "$_mtmp/libcmux_cef_shim.dylib" "$_mtmp/cmux-cef-helper" "$_mtmp/cmux-rb-host-helper" "$_mtmp/cmux-chromium-host"
  rm -rf "$_mtmp"
} >&2 || true
echo "$FINAL_DIR"
