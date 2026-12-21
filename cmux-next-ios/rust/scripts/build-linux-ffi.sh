#!/usr/bin/env bash
# RFD 0051 route 2: build the Linux static library of cmux-mobile-link-ffi, generate its uniffi C
# header, and run CmuxMobileLinkFFILinuxTests, which call Rust through the checked-in Swift binding
# (CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift) with no Apple framework.
#
# It also checks that bindgen on this library reproduces the checked-in Swift, so the Linux receipt
# is for the same binding the app ships.
#
# Needs cargo (rust-toolchain.toml's pin) and Swift 6.2 on Linux. Environment: PROFILE (default
# dev; release for an optimized library), SKIP_TEST=1 builds and checks without running Swift.
set -euo pipefail

rust_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ios_dir="$(cd "$rust_dir/.." && pwd)"
kit_dir="$ios_dir/CmuxMobileKit"
module_dir="$kit_dir/Sources/CmuxMobileLinkFFIFFILinux"
profile="${PROFILE:-dev}"
case "$profile" in
  dev) out=debug ;;
  *) out="$profile" ;;
esac
target_dir="${CARGO_TARGET_DIR:-$rust_dir/target}"

if [ "$(uname -s)" != Linux ]; then
  echo "build-linux-ffi.sh: Linux only (Apple platforms use build-xcframework.sh)" >&2
  exit 2
fi

cd "$rust_dir"
cargo build --profile "$profile" -p cmux-mobile-link-ffi --lib
lib_out="$target_dir/$out"

gen="$(mktemp -d)"
lib_only="$(mktemp -d)"
swift_log="$(mktemp)"
trap 'rm -rf -- "$gen" "$lib_only" "$swift_log"' EXIT
cargo run --profile "$profile" -p cmux-mobile-link-ffi --features bindgen --bin uniffi-bindgen -- \
  generate --library "$lib_out/libcmux_mobile_link_ffi.so" --language swift --out-dir "$gen"

if ! cmp -s "$gen/CmuxMobileLinkFFI.swift" "$kit_dir/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift"; then
  echo "build-linux-ffi.sh: the checked-in CmuxMobileLinkFFI.swift differs from this library's binding:" >&2
  diff -u "$kit_dir/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift" "$gen/CmuxMobileLinkFFI.swift" | head -40 >&2 || true
  exit 1
fi
# The Swift half needs the kit's Linux system-library module and its CmuxMobileLinkFFILinuxTests
# target. #73277 put the kit back to 2026-11-22, before both, and every push after it failed on the
# copy below into a module dir that was not there (run 47065781964). Without them the library build
# and the binding check above are the whole receipt; the Swift run comes back with the route.
if [ ! -d "$module_dir" ] || ! grep -q CmuxMobileLinkFFILinuxTests "$kit_dir/Package.swift"; then
  echo "build-linux-ffi.sh: library built and binding checked; the kit has no Linux FFI module or CmuxMobileLinkFFILinuxTests, so no Swift run"
  exit 0
fi
if ! cmp -s "$gen/CmuxMobileLinkFFIFFI.h" "$module_dir/CmuxMobileLinkFFIFFI.h" 2>/dev/null; then
  cp "$gen/CmuxMobileLinkFFIFFI.h" "$module_dir/CmuxMobileLinkFFIFFI.h"
fi
# Only the archive in the search path: the linker must not pick the shared object.
cp "$lib_out/libcmux_mobile_link_ffi.a" "$lib_only/"

if [ "${SKIP_TEST:-}" = 1 ]; then
  echo "build-linux-ffi.sh: header and library built; tests skipped"
  exit 0
fi

# SwiftPM bakes the absolute checkout path into .build/<triple>/debug/ModuleCache,
# *.pch, debug.yaml, and build.db. Restoring a .build archive onto another checkout
# path (e.g. a different elastic runner slot) fails Clang with:
#   "PCH was compiled with module cache path .../w8/..., but the path is currently .../w19/..."
# Similarly, a regenerated C header or upgraded Swift toolchain invalidates cached PCMs.
# Purge only path/header/toolchain-bound outputs when any of those changed, keeping
# checkouts, repositories, artifacts, and workspace-state.json warm.
sanitize_swiftpm_build_dir() {
  local build_dir="$kit_dir/.build"
  local want_path header_sha swift_ver want_key recorded_key="" has_outputs=0 entry
  want_path="$(cd "$kit_dir" && pwd -P)/.build"
  if command -v sha256sum >/dev/null 2>&1; then
    header_sha="$(sha256sum "$module_dir/CmuxMobileLinkFFIFFI.h" | awk '{print $1}')"
  else
    header_sha="$(shasum -a 256 "$module_dir/CmuxMobileLinkFFIFFI.h" | awk '{print $1}')"
  fi
  swift_ver="$(swift --version 2>&1 | head -n 1 || true)"
  want_key="$want_path|$header_sha|$swift_ver"
  if [ -d "$build_dir" ] && [ ! -L "$build_dir" ]; then
    [ ! -f "$build_dir/.cmux-build-path" ] || recorded_key="$(cat "$build_dir/.cmux-build-path")"
    for entry in "$build_dir"/* "$build_dir"/.[!.]*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      case "${entry##*/}" in
        artifacts|checkouts|repositories|workspace-state.json|Package.resolved|app-ffi-linux|.cmux-build-path) ;;
        *) has_outputs=1; break ;;
      esac
    done
    if [ "$has_outputs" -eq 1 ] && [ "$recorded_key" != "$want_key" ]; then
      echo "build-linux-ffi.sh: SwiftPM .build state changed (relocated checkout, header, or toolchain); purging path-bound outputs while keeping checkouts/repositories/artifacts"
      for entry in "$build_dir"/* "$build_dir"/.[!.]*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        case "${entry##*/}" in
          artifacts|checkouts|repositories|workspace-state.json|Package.resolved|app-ffi-linux) ;;
          *) rm -rf -- "$entry" ;;
        esac
      done
    fi
  fi
  mkdir -p "$build_dir"
  printf '%s\n' "$want_key" > "$build_dir/.cmux-build-path"
}

sanitize_swiftpm_build_dir
export CMUX_SWIFTPM_TARGET_LINUX=1 CMUX_MOBILE_LINK_FFI_LINUX=1

# R2-restored SwiftPM .build caches from another elastic runner path embed the producer's absolute
# ModuleCache path inside Clang PCH/PCM files ("PCH was compiled with module cache path ..., missing
# required module 'SwiftShims'"). Drop stale ModuleCache/PCH/PCM when the checkout path changed,
# and fall back to a clean .build retry if Swift still reports a relocated module cache error.
stamp="$kit_dir/.build/.cmux-kit-dir"
if [ -d "$kit_dir/.build" ] && [ "$(cat "$stamp" 2>/dev/null || true)" != "$kit_dir" ]; then
  rm -rf "$kit_dir/.build"/*/debug/ModuleCache "$kit_dir/.build"/*/release/ModuleCache
  find "$kit_dir/.build" -type f \( -name '*.pch' -o -name '*.pcm' \) -delete 2>/dev/null || true
fi

run_swift_test() {
  swift test --package-path "$kit_dir" --filter CmuxMobileLinkFFILinuxTests -Xlinker -L"$lib_only"
}

if ! run_swift_test 2>&1 | tee "$swift_log"; then
  if grep -qE "PCH was compiled with module cache path|missing required module 'SwiftShims'" "$swift_log"; then
    echo "build-linux-ffi.sh: relocated SwiftPM cache failed on stale PCH/ModuleCache; cleaning .build and retrying once" >&2
    rm -rf "$kit_dir/.build"
    run_swift_test
  else
    exit 1
  fi
fi

mkdir -p "$kit_dir/.build"
printf '%s\n' "$kit_dir" > "$stamp"
