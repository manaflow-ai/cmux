#!/usr/bin/env bash
# build-app-ffi.sh with CMUX_APP_FFI_PERSIST_TARGET=1 caches rustc's
# `note: native-static-libs:` beside the persistent staticlib instead of
# unconditionally touching src/lib.rs (which forced a ~100 s fat-LTO relink on
# unchanged warm reruns). Verify:
#   1. First build extracts and caches native-static-libs without touching lib.rs.
#   2. Warm unchanged rebuild hits the sidecar cache without touching lib.rs or
#      triggering a cargo relink.
#   3. Missing sidecar, Cargo.lock, Cargo.toml, build.rs, profile/LTO, features,
#      rustc version, or removing the staticlib invalidates the cache and
#      cleanly re-extracts native-static-libs.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd -P)"
real_script="$root/scripts/cmux-next/build-app-ffi.sh"
real_cache_helper="$root/scripts/ci/fleet-rust-cache.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
mtime_ns() {
  python3 -I -c 'import os, sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$1"
}

# Build a minimal isolated repo copy with the real build-app-ffi.sh and
# fleet-rust-cache.sh so tests never mutate the real checkout.
repo="$work/repo"
mkdir -p "$repo/scripts/cmux-next" "$repo/scripts/ci" \
  "$repo/cmux-tui/crates/cmux-app-ffi/src"
cp "$real_script" "$repo/scripts/cmux-next/build-app-ffi.sh"
cp "$real_cache_helper" "$repo/scripts/ci/fleet-rust-cache.sh"
chmod 755 "$repo/scripts/cmux-next/build-app-ffi.sh"

# Create dummy headers for every entry in --list-headers so the test never
# drifts when new FFI modules are added to build-app-ffi.sh.
idx=0
while IFS= read -r entry; do
  header="${entry%%:*}"
  rel="${header#"$root"/}"
  mkdir -p "$repo/$(dirname "$rel")"
  printf 'void cmux_dummy_export_%d(void);\n' "$idx" > "$repo/$rel"
  idx=$((idx + 1))
done < <(bash "$real_script" --list-headers)

printf '[package]\nname = "cmux-app-ffi"\nversion = "0.1.0"\n' > "$repo/cmux-tui/crates/cmux-app-ffi/Cargo.toml"
printf '# lock v1\n' > "$repo/cmux-tui/crates/cmux-app-ffi/Cargo.lock"
printf 'pub extern "C" fn cmux_dummy_export() {}\n' > "$repo/cmux-tui/crates/cmux-app-ffi/src/lib.rs"
printf '[toolchain]\nchannel = "1.91.0"\n' > "$repo/cmux-tui/rust-toolchain.toml"

# Put stub toolchain/linker binaries on PATH so the test runs hermetically on
# both Linux and macOS without invoking real rustc/clang/xcodebuild.
bin="$work/bin"
mkdir -p "$bin"

cat > "$bin/rustup" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "show" && "${2:-}" == "active-toolchain" ]]; then
  echo "1.91.0-aarch64-apple-darwin (override)"
  exit 0
fi
if [[ "${1:-}" == "target" && "${2:-}" == "list" ]]; then
  printf 'aarch64-apple-darwin\nx86_64-apple-darwin\n'
  exit 0
fi
exit 0
STUB

cat > "$bin/rustc" <<'STUB'
#!/usr/bin/env bash
ver="${FAKE_RUSTC_VER:-1.91.0}"
printf 'rustc %s\nrelease: %s\nhost: aarch64-apple-darwin\n' "$ver" "$ver"
STUB

# Stub cargo: rebuilds (and emits `note: native-static-libs:`) ONLY when the
# staticlib is absent or src/lib.rs is newer than the recorded build stamp.
# This intentionally ignores Cargo.lock/Cargo.toml/build.rs/LTO/features/rustc
# so the test proves build-app-ffi.sh's own cache key catches every one of them.
cat > "$bin/cargo" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
target=""
features=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --target) target="$2"; shift 2 ;;
    --features) features="$2"; shift 2 ;;
    *) shift ;;
  esac
done
out_dir="$CARGO_TARGET_DIR/$target/release"
lib="$out_dir/libcmux_app_ffi.a"
stamp="$out_dir/.fake-cargo-stamp"
mkdir -p "$out_dir"
need_build=0
if [[ ! -f "$lib" || ! -f "$stamp" ]]; then
  need_build=1
elif python3 -I -c 'import os, sys; sys.exit(0 if os.stat(sys.argv[1]).st_mtime_ns > os.stat(sys.argv[2]).st_mtime_ns else 1)' "$PWD/src/lib.rs" "$stamp"; then
  need_build=1
fi
if ((need_build)); then
  printf 'REBUILD target=%s features=%s lto=%s\n' "$target" "$features" "${CARGO_PROFILE_RELEASE_LTO:-}" >> "$FAKE_CARGO_LOG"
  printf 'staticlib %s %s\n' "${FAKE_STATICLIB_GEN:-1}" "$features" > "$lib"
  touch "$stamp"
  printf 'note: native-static-libs: %s\n' "$FAKE_NATIVE_LIBS"
else
  printf 'FRESH target=%s features=%s lto=%s\n' "$target" "$features" "${CARGO_PROFILE_RELEASE_LTO:-}" >> "$FAKE_CARGO_LOG"
  printf '    Finished `release` profile [optimized] target(s) in 0.01s\n'
fi
STUB

cat > "$bin/clang" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
out=""
is_dylib=0
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[$i]}" in
    -o) out="${args[$((i + 1))]}" ;;
    -dynamiclib) is_dylib=1 ;;
  esac
done
if ((is_dylib)); then
  printf '%s\n' "$*" >> "$FAKE_CLANG_DYLIB_LOG"
fi
mkdir -p "$(dirname "$out")"
printf 'clang-out\n' > "$out"
STUB

cat > "$bin/libtool" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "-o" ]]; then out="$2"; shift 2; else shift; fi
done
mkdir -p "$(dirname "$out")"
printf 'archive\n' > "$out"
STUB

cat > "$bin/dsymutil" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "-o" ]]; then out="$2"; shift 2; else shift; fi
done
mkdir -p "$out"
STUB

cat > "$bin/lipo" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "-output" ]]; then out="$2"; shift 2; else shift; fi
done
mkdir -p "$(dirname "$out")"
printf 'lipo-out\n' > "$out"
STUB

cat > "$bin/strip" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB

cat > "$bin/codesign" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB

cat > "$bin/xcodebuild" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ -n "${FAKE_XCODEBUILD_LOG:-}" ]]; then
  printf '%s\n' "$*" >> "$FAKE_XCODEBUILD_LOG"
fi
if [[ "${FAKE_FAIL_XCODEBUILD:-0}" == "1" ]]; then
  exit 1
fi
out=""
lib=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -output) out="$2"; shift 2 ;;
    -library) lib="$2"; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "$out/macos-arm64"
printf '<plist/>\n' > "$out/Info.plist"
cp "$lib" "$out/macos-arm64/$(basename "$lib")"
STUB

chmod 755 "$bin"/*

cache_root="$work/rust-targets"
out_root="$work/out"
cargo_log="$work/cargo.log"
clang_log="$work/clang.log"
lib_rs="$repo/cmux-tui/crates/cmux-app-ffi/src/lib.rs"

# Keep lib.rs clearly in the past so any touch() strictly advances mtime_ns.
set_old_lib_rs() {
  touch -t 202501010000.00 "$lib_rs"
}

xcodebuild_log="$work/xcodebuild.log"
run_build() {
  : > "$cargo_log"
  : > "$clang_log"
  : > "$xcodebuild_log"
  env \
    PATH="$bin:/usr/local/bin:/usr/bin:/bin" \
    CMUX_APP_FFI_ARCHS=arm64 \
    CMUX_APP_FFI_OUT="$out_root" \
    CMUX_APP_FFI_PERSIST_TARGET=1 \
    CMUX_FLEET_RUST_TARGET_ROOT="$cache_root" \
    CMUX_FLEET_RUST_TARGET_SLOTS=1 \
    FAKE_CARGO_LOG="$cargo_log" \
    FAKE_CLANG_DYLIB_LOG="$clang_log" \
    FAKE_XCODEBUILD_LOG="$xcodebuild_log" \
    "$@" \
    bash "$repo/scripts/cmux-next/build-app-ffi.sh" >"$work/run.out" 2>"$work/run.err" || {
      cat "$work/run.err" >&2
      fail "build-app-ffi.sh exited non-zero"
    }
}

target_dir="$cache_root/cmux-app-ffi/1.91.0-aarch64-apple-darwin-1.91.0-aarch64-apple-darwin/aarch64-apple-darwin"
static_lib="$target_dir/aarch64-apple-darwin/release/libcmux_app_ffi.a"
sidecar="$target_dir/aarch64-apple-darwin/release/libcmux_app_ffi.a.native-static-libs.cache"

# 1. First cold persistent build: extracts and caches native-static-libs without touching lib.rs.
set_old_lib_rs
m0="$(mtime_ns "$lib_rs")"
run_build FAKE_NATIVE_LIBS="-liconv -framework CoreFoundation -lSystem -lc -lm"
[[ "$(mtime_ns "$lib_rs")" == "$m0" ]] || fail "first build unexpectedly touched src/lib.rs"
[[ -f "$sidecar" ]] || fail "first build did not write sidecar cache at $sidecar"
grep -qx "REBUILD target=aarch64-apple-darwin features= lto=fat" "$cargo_log" || fail "first build did not rebuild: $(cat "$cargo_log")"
grep -q -- "-liconv -framework CoreFoundation" "$clang_log" || fail "first build clang missing native libs: $(cat "$clang_log")"
if grep -q -- "-lSystem" "$clang_log"; then fail "first build clang did not filter -lSystem"; fi

# 2a. Warm unchanged rebuild into same out_root: hits both native-static-libs sidecar AND xcframework stamp,
# skipping clang/dsymutil/xcodebuild completely while preserving Info.plist mtime.
plist_mtime0="$(mtime_ns "$out_root/CCmuxAppFFI.xcframework/Info.plist")"
run_build FAKE_NATIVE_LIBS="-lSHOULD_NOT_BE_CALLED"
[[ "$(mtime_ns "$lib_rs")" == "$m0" ]] || fail "warm unchanged rebuild touched src/lib.rs"
[[ "$(wc -l < "$cargo_log" | tr -d ' ')" == "1" ]] || fail "warm unchanged rebuild invoked cargo more than once: $(cat "$cargo_log")"
grep -qx "FRESH target=aarch64-apple-darwin features= lto=fat" "$cargo_log" || fail "warm unchanged rebuild did not stay fresh: $(cat "$cargo_log")"
grep -q "reused cached native-static-libs" "$work/run.err" || fail "warm rebuild did not report cache reuse: $(cat "$work/run.err")"
grep -q "reused $out_root/CCmuxAppFFI.xcframework" "$work/run.err" || fail "warm rebuild did not reuse xcframework: $(cat "$work/run.err")"
[[ ! -s "$clang_log" ]] || fail "warm unchanged rebuild unexpectedly ran clang: $(cat "$clang_log")"
[[ ! -s "$xcodebuild_log" ]] || fail "warm unchanged rebuild unexpectedly ran xcodebuild: $(cat "$xcodebuild_log")"
[[ "$(mtime_ns "$out_root/CCmuxAppFFI.xcframework/Info.plist")" == "$plist_mtime0" ]] || fail "warm unchanged rebuild touched xcframework Info.plist"

# 2b. Warm rebuild into a fresh out_root (same persistent target): hits sidecar cache and passes cached libs to clang.
run_build CMUX_APP_FFI_OUT="$work/out-fresh" FAKE_NATIVE_LIBS="-lSHOULD_NOT_BE_CALLED"
[[ "$(mtime_ns "$lib_rs")" == "$m0" ]] || fail "fresh out_root warm rebuild touched src/lib.rs"
grep -q -- "-liconv -framework CoreFoundation" "$clang_log" || fail "warm rebuild clang missing cached libs: $(cat "$clang_log")"
[[ -s "$xcodebuild_log" ]] || fail "fresh out_root did not run xcodebuild"

# 2c. Missing inner dylib or missing macos/libcmux_app_ffi.a invalidates xcframework stamp and rebuilds.
rm -f "$out_root/CCmuxAppFFI.xcframework/macos-arm64/libcmux_app_ffi.dylib"
run_build FAKE_NATIVE_LIBS="-lSHOULD_NOT_BE_CALLED"
[[ -s "$xcodebuild_log" ]] || fail "missing inner dylib did not trigger xcframework rebuild"
rm -f "$out_root/macos/libcmux_app_ffi.a"
run_build FAKE_NATIVE_LIBS="-lSHOULD_NOT_BE_CALLED"
[[ -s "$xcodebuild_log" ]] || fail "missing macos/libcmux_app_ffi.a did not trigger xcframework rebuild"

# 2d. Header change invalidates xcframework stamp and rebuilds even when cargo is fresh.
first_hdr="$(bash "$repo/scripts/cmux-next/build-app-ffi.sh" --list-headers | head -n 1)"
printf '/* header edit */\n' >> "$repo/$first_hdr"
run_build FAKE_NATIVE_LIBS="-lSHOULD_NOT_BE_CALLED"
[[ -s "$clang_log" && -s "$xcodebuild_log" ]] || fail "header change did not invalidate xcframework stamp"

# 2e. Failed xcodebuild clears xcframework stamp so subsequent run rebuilds cleanly.
rm -f "$out_root/macos/libcmux_app_ffi.a"
if env PATH="$bin:/usr/local/bin:/usr/bin:/bin" CMUX_APP_FFI_ARCHS=arm64 CMUX_APP_FFI_OUT="$out_root" \
    CMUX_APP_FFI_PERSIST_TARGET=1 CMUX_FLEET_RUST_TARGET_ROOT="$cache_root" CMUX_FLEET_RUST_TARGET_SLOTS=1 \
    FAKE_CARGO_LOG="$cargo_log" FAKE_CLANG_DYLIB_LOG="$clang_log" FAKE_XCODEBUILD_LOG="$xcodebuild_log" \
    FAKE_FAIL_XCODEBUILD=1 FAKE_NATIVE_LIBS="-lSHOULD_NOT_BE_CALLED" \
    bash "$repo/scripts/cmux-next/build-app-ffi.sh" >/dev/null 2>&1; then
  fail "expected xcodebuild failure to exit non-zero"
fi
[[ ! -f "$out_root/CCmuxAppFFI.xcframework.stamp" ]] || fail "failed xcodebuild left stale xcframework stamp"
run_build FAKE_NATIVE_LIBS="-lSHOULD_NOT_BE_CALLED"
[[ -s "$xcodebuild_log" ]] || fail "recovery run after failed xcodebuild did not rebuild xcframework"

# 3. Missing sidecar falls back cleanly: touches lib.rs, re-extracts, re-caches.
rm -f "$sidecar"
set_old_lib_rs
m1="$(mtime_ns "$lib_rs")"
run_build FAKE_NATIVE_LIBS="-liconv -framework Security -lSystem"
[[ "$(mtime_ns "$lib_rs")" -gt "$m1" ]] || fail "missing sidecar did not touch src/lib.rs to re-extract"
[[ -f "$sidecar" ]] || fail "missing sidecar fallback did not re-create sidecar"
grep -q "^REBUILD " "$cargo_log" || fail "missing sidecar fallback did not rebuild: $(cat "$cargo_log")"
grep -q -- "-liconv -framework Security" "$clang_log" || fail "missing sidecar clang missing refreshed libs: $(cat "$clang_log")"

# 4. Changing Cargo.lock invalidates cache and re-extracts.
set_old_lib_rs
m2="$(mtime_ns "$lib_rs")"
printf '# lock v2\n' > "$repo/cmux-tui/crates/cmux-app-ffi/Cargo.lock"
run_build FAKE_NATIVE_LIBS="-liconv -lz -lSystem"
[[ "$(mtime_ns "$lib_rs")" -gt "$m2" ]] || fail "Cargo.lock change did not invalidate cache"
grep -q -- "-liconv -lz" "$clang_log" || fail "Cargo.lock change did not use updated libs: $(cat "$clang_log")"

# 5. Changing Cargo.toml invalidates cache and re-extracts.
set_old_lib_rs
m3="$(mtime_ns "$lib_rs")"
printf '# toml change\n' >> "$repo/cmux-tui/crates/cmux-app-ffi/Cargo.toml"
run_build FAKE_NATIVE_LIBS="-liconv -lbz2 -lSystem"
[[ "$(mtime_ns "$lib_rs")" -gt "$m3" ]] || fail "Cargo.toml change did not invalidate cache"
grep -q -- "-liconv -lbz2" "$clang_log" || fail "Cargo.toml change did not use updated libs: $(cat "$clang_log")"

# 6. Adding/changing build.rs invalidates cache and re-extracts.
set_old_lib_rs
m4="$(mtime_ns "$lib_rs")"
printf 'fn main() {}\n' > "$repo/cmux-tui/crates/cmux-app-ffi/build.rs"
run_build FAKE_NATIVE_LIBS="-liconv -framework Metal -lSystem"
[[ "$(mtime_ns "$lib_rs")" -gt "$m4" ]] || fail "adding build.rs did not invalidate cache"
grep -q -- "-liconv -framework Metal" "$clang_log" || fail "build.rs change did not use updated libs: $(cat "$clang_log")"

# 7. Changing profile (CMUX_APP_FFI_LTO=off) invalidates cache and re-extracts.
set_old_lib_rs
m5="$(mtime_ns "$lib_rs")"
run_build CMUX_APP_FFI_LTO=off FAKE_NATIVE_LIBS="-liconv -framework QuartzCore -lSystem"
[[ "$(mtime_ns "$lib_rs")" -gt "$m5" ]] || fail "CMUX_APP_FFI_LTO=off change did not invalidate cache"
grep -q -- "-liconv -framework QuartzCore" "$clang_log" || fail "LTO change did not use updated libs: $(cat "$clang_log")"
grep -q "lto=off" "$cargo_log" || fail "LTO change not passed to cargo: $(cat "$cargo_log")"

# 8. Changing features (CMUX_APP_FFI_FEATURES) invalidates cache and re-extracts.
set_old_lib_rs
m6="$(mtime_ns "$lib_rs")"
run_build CMUX_APP_FFI_FEATURES=extra FAKE_NATIVE_LIBS="-liconv -framework AppKit -lSystem"
[[ "$(mtime_ns "$lib_rs")" -gt "$m6" ]] || fail "CMUX_APP_FFI_FEATURES change did not invalidate cache"
grep -q "features=extra" "$cargo_log" || fail "features not forwarded to cargo: $(cat "$cargo_log")"
grep -q -- "-liconv -framework AppKit" "$clang_log" || fail "features change did not use updated libs: $(cat "$clang_log")"

# 9. Changing rustc version invalidates cache and re-extracts.
set_old_lib_rs
m7="$(mtime_ns "$lib_rs")"
# Keep target_dir path stable by matching release in fleet_rust_target_dir while changing full rustc -Vv output.
cat > "$bin/rustc" <<'STUB'
#!/usr/bin/env bash
printf 'rustc 1.91.0 (commit-new)\nrelease: 1.91.0\nhost: aarch64-apple-darwin\n'
STUB
chmod 755 "$bin/rustc"
run_build CMUX_APP_FFI_FEATURES=extra FAKE_NATIVE_LIBS="-liconv -framework IOKit -lSystem"
[[ "$(mtime_ns "$lib_rs")" -gt "$m7" ]] || fail "rustc version change did not invalidate cache"
grep -q -- "-liconv -framework IOKit" "$clang_log" || fail "rustc change did not use updated libs: $(cat "$clang_log")"

# 10. Removing the staticlib while keeping the sidecar forces rebuild and refreshes cache.
rm -f "$static_lib"
[[ -f "$sidecar" ]] || fail "expected sidecar to still exist before staticlib-removal check"
set_old_lib_rs
run_build CMUX_APP_FFI_FEATURES=extra FAKE_STATICLIB_GEN=2 FAKE_NATIVE_LIBS="-liconv -framework CoreGraphics -lSystem"
grep -q "^REBUILD " "$cargo_log" || fail "removing staticlib did not trigger rebuild: $(cat "$cargo_log")"
grep -q -- "-liconv -framework CoreGraphics" "$clang_log" || fail "removing staticlib did not use refreshed libs: $(cat "$clang_log")"

# Confirm a subsequent warm run hits the refreshed cache cleanly.
m8="$(mtime_ns "$lib_rs")"
run_build CMUX_APP_FFI_FEATURES=extra FAKE_NATIVE_LIBS="-lSHOULD_NOT_BE_CALLED"
[[ "$(mtime_ns "$lib_rs")" == "$m8" ]] || fail "post-refresh warm rebuild touched src/lib.rs"
grep -qx "FRESH target=aarch64-apple-darwin features=extra lto=fat" "$cargo_log" || fail "post-refresh warm rebuild did not stay fresh: $(cat "$cargo_log")"
grep -q -- "-liconv -framework CoreGraphics" "$clang_log" || fail "post-refresh warm rebuild missing cached libs: $(cat "$clang_log")"

# 11. Replacing the staticlib bytes without updating the sidecar invalidates cache.
set_old_lib_rs
m9="$(mtime_ns "$lib_rs")"
printf 'mutated-staticlib\n' > "$static_lib"
run_build CMUX_APP_FFI_FEATURES=extra FAKE_STATICLIB_GEN=3 FAKE_NATIVE_LIBS="-liconv -framework CoreText -lSystem"
[[ "$(mtime_ns "$lib_rs")" -gt "$m9" ]] || fail "mutating staticlib bytes did not invalidate cache"
grep -q -- "-liconv -framework CoreText" "$clang_log" || fail "mutating staticlib did not use refreshed libs: $(cat "$clang_log")"

echo "build-app-ffi-native-static-libs-cache.test.sh: ok"
