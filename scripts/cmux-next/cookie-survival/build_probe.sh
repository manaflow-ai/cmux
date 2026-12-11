#!/usr/bin/env bash
# Builds cookie-probe (cookie_probe.mm) against one CEF engine: CEF's C++ wrapper from the engine's libcef_dll
# (as build-cef-shim.sh does) and the probe, linked into one executable that is also its own helper.
#   build_probe.sh <cef_dir> <cache_dir>    prints the directory holding cookie-probe
# Content-addressed on the engine's artifact record, this script and the probe source, so a run reuses it.
set -euo pipefail
CEF_DIR="${1:?usage: build_probe.sh <cef_dir> <cache_dir>}"
CACHE_DIR="${2:?usage: build_probe.sh <cef_dir> <cache_dir>}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCH="${CMUX_CEF_ARCH:-arm64}"
CXX="$(xcrun --sdk macosx --find clang++)"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
key="$({ cat "$CEF_DIR/CMUX-ARTIFACT.json" 2>/dev/null || cat "$CEF_DIR/archive.json"; shasum -a 256 < "${BASH_SOURCE[0]}"; shasum -a 256 < "$HERE/cookie_probe.mm"; "$CXX" --version | head -n 1; echo "$ARCH"; } | shasum -a 256 | cut -c1-16)"
FINAL="$CACHE_DIR/$(basename "$CEF_DIR")-$key"
if [[ -x "$FINAL/cookie-probe" ]]; then echo "$FINAL"; exit 0; fi
mkdir -p "$CACHE_DIR"
OUT="$(mktemp -d "$CACHE_DIR/.building.XXXXXX")"
trap 'rm -rf "$OUT"' EXIT
common=(-arch "$ARCH" -isysroot "$SDK" -mmacosx-version-min=14.0 -O1 -std=c++20 -fno-exceptions -fno-rtti
  -fno-strict-aliasing -funwind-tables -fobjc-call-cxx-cdtors -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS
  -I"$CEF_DIR" -Wno-deprecated-declarations -Wno-undefined-var-template)
export CXX CEF_DIR OUT COMMON_FLAGS="${common[*]}"
mkdir -p "$OUT/obj"
echo "==> cookie-probe: CEF wrapper for $(basename "$CEF_DIR")" >&2
(cd "$CEF_DIR/libcef_dll" && find . -type f \( -name '*.cc' -o -name '*.mm' \) -print0) |
  xargs -0 -P "$(sysctl -n hw.ncpu)" -I{} sh -c '
    obj="$OUT/obj/$(printf "%s" "$1" | sed "s#^\./##; s#/#_#g").o"
    "$CXX" $COMMON_FLAGS -DWRAPPING_CEF_SHARED -c "$CEF_DIR/libcef_dll/$1" -o "$obj"' _ {}
libtool -static -no_warning_for_no_symbols -o "$OUT/libcef_dll_wrapper.a" "$OUT"/obj/*.o
"$CXX" "${common[@]}" -c "$HERE/cookie_probe.mm" -o "$OUT/cookie_probe.o"
"$CXX" -arch "$ARCH" -isysroot "$SDK" -mmacosx-version-min=14.0 -Wl,-dead_strip -o "$OUT/cookie-probe" \
  "$OUT/cookie_probe.o" "$OUT/libcef_dll_wrapper.a" -framework AppKit -framework Cocoa
rm -rf "$OUT/obj" "$OUT/libcef_dll_wrapper.a" "$OUT/cookie_probe.o"
/usr/bin/python3 -c 'import os,sys; os.rename(sys.argv[1], sys.argv[2])' "$OUT" "$FINAL" 2>/dev/null || [[ -x "$FINAL/cookie-probe" ]]
echo "$FINAL"
