#!/usr/bin/env bash
# Build the one Rust FFI crate consumed by both cmux-next iOS and Android.
# This is the local equivalent of the android job in
# .github/workflows/cmux-mobile-ffi.yml. It intentionally refuses to invent a
# second Android implementation when cargo-ndk or the Android NDK is absent.
set -euo pipefail

android_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
repo="$(cd "$android_dir/.." && pwd)"
rust_dir="$repo/cmux-tui"
out="${CMUX_ANDROID_FFI_OUT:-$android_dir/.generated/ffi}"
profile="${PROFILE:-release}"

command -v cargo >/dev/null || { echo "cargo is required" >&2; exit 2; }
command -v cargo-ndk >/dev/null || {
  echo "cargo-ndk is required. Install the pinned version from cmux-mobile-ffi.yml" >&2
  exit 2
}

mkdir -p "$out/kotlin" "$out/jni"
out="$(cd "$out" && pwd)"
cd "$rust_dir"

host_profile="$profile"
if [[ "$profile" == dev ]]; then host_profile=debug; fi
host_dir="${CARGO_TARGET_DIR:-target}/$host_profile"
cargo build --locked --profile "$profile" -p cmux-mobile-ffi --lib
cargo run --locked --profile "$profile" -p cmux-mobile-ffi --features bindgen --bin uniffi-bindgen -- \
  generate --library "$host_dir/libcmux_mobile_ffi.$([[ "$OSTYPE" == darwin* ]] && printf dylib || printf so)" \
  --language kotlin --no-format --out-dir "$out/kotlin"

# NDK r27 defaults to 4 KiB segments. Apply this only to Android, never the host.
RUSTFLAGS="${RUSTFLAGS-} -C link-arg=-Wl,-z,max-page-size=16384" \
  cargo ndk -t arm64-v8a -t x86_64 --platform 24 -o "$out/jni" \
    build --locked --release -p cmux-mobile-ffi --lib

tools=("${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME}"/toolchains/llvm/prebuilt/*/bin)
for abi in arm64-v8a x86_64; do
  lib="$out/jni/$abi/libcmux_mobile_ffi.so"
  loads="$("${tools[0]}/llvm-readelf" -lW "$lib" | awk '$1 == "LOAD" {print $NF}')"
  while read -r align; do
    if [[ ! "$align" =~ ^0x[[:xdigit:]]+$ ]] || (( align < 16384 )); then
      echo "$lib needs 16 KiB ELF alignment, got ${align:-no LOAD segments}" >&2
      exit 1
    fi
  done <<< "$loads"
done

echo "Kotlin bindings: $out/kotlin"
echo "JNI libraries:   $out/jni"
echo "Build the link library with scripts/build-link-ffi.sh before running ./gradlew :app:assembleDebug."
