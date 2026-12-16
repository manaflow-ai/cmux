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
cd "$rust_dir"

host_profile="$([ "$profile" = release ] && printf release || printf debug)"
cargo build --locked --profile "$profile" -p cmux-mobile-ffi --lib
cargo run --locked --profile "$profile" -p cmux-mobile-ffi --features bindgen --bin uniffi-bindgen -- \
  generate --library "target/$host_profile/libcmux_mobile_ffi.$([[ "$OSTYPE" == darwin* ]] && printf dylib || printf so)" \
  --language kotlin --no-format --out-dir "$out/kotlin"

cargo ndk -t arm64-v8a -t x86_64 --platform 24 -o "$out/jni" \
  build --locked --release -p cmux-mobile-ffi --lib

echo "Kotlin bindings: $out/kotlin"
echo "JNI libraries:   $out/jni"
echo "Gradle command:   (cd $android_dir && ./gradlew :app:assembleDebug -PcmuxFfiKotlinDir=$out/kotlin -PcmuxFfiJniLibsDir=$out/jni)"

