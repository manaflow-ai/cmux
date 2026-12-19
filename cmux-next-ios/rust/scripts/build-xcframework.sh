#!/usr/bin/env bash
# Builds CmuxMobileLinkFFI.xcframework (aarch64-apple-ios, aarch64-apple-ios-sim) and the
# generated Swift bindings for cmux-mobile-link-ffi.
#
#   build-xcframework.sh [--simulator-only]
#
# --simulator-only: the aarch64-apple-ios-sim slice alone, for a consumer that only runs the iOS
# simulator (scripts/ci/ios_link_ffi.sh --simulator-only: the ios fast verdict's Mac fallback). It
# skips two of the four release builds, the device slice and the separate host library (run
# 46454351608, which hit the job's 40 min limit: device 7m03s, simulator 5m30s, host library 4m57s,
# bindgen binary 3m38s). The two left then compile what those shared, so it saves about 8 of the
# 21 min, not their sum. The bindings come from the simulator slice's own static library: uniffi's
# library mode reads the same metadata from it as from the host dylib (byte-identical bindings,
# checked on two builds), and the uniffi-bindgen binary below compiles the host library once
# anyway. That framework is not the one its input key names: its Info.plist lists the simulator
# library alone (a device or archive build stops on it), and it holds a `simulator-only` file,
# which scripts/ci/ios_link_ffi.sh and scripts/ci/ios_ffi_cache.py refuse as a full copy.
#
# Outputs (paths relative to cmux-next-ios/):
#   CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework   static framework `CmuxMobileLinkFFIFFI` per slice
#   CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift     generated Swift (module CmuxMobileLinkFFI)
#
# Package.swift wiring:
#   .binaryTarget(name: "CmuxMobileLinkFFIFFI", path: "Frameworks/CmuxMobileLinkFFI.xcframework"),
#   .target(name: "CmuxMobileLinkFFI", dependencies: ["CmuxMobileLinkFFIFFI"], path: "Sources/CmuxMobileLinkFFI",
#           linkerSettings: [.linkedFramework("Security"), .linkedFramework("SystemConfiguration"),
#                            .linkedFramework("CFNetwork")]),
#
# Environment: JOBS (default 6), IPHONEOS_DEPLOYMENT_TARGET (default 17.0), CARGO_TARGET_DIR
# (default rust/target; the CI step passes a warm per-worker dir, scripts/ci/ios_ffi_cache.py build),
# DEVELOPER_DIR (default: the xcode-pins.txt Xcode for this macOS, else the selected Xcode, else
# /Applications/Xcode.app; the command line tools have no iOS SDK). SKIP_VERIFY=1 skips the
# Swift typecheck and simulator link check.
set -euo pipefail

rust_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cmux_mobile_dir="$(cd "$rust_dir/.." && pwd)"
# --- xcode default (tests/test_ios_ffi_xcode_default.py runs this block) ---
# With no DEVELOPER_DIR: the Xcode scripts/ci/xcode-pins.txt names for this Mac's macOS, as
# cmux-next-ios-sim.sh picks it, then the selected Xcode (xcode-select -p, unless it is the
# command line tools), then /Applications/Xcode.app. 2026-12-03: the fleet's Macs carry
# Xcode_27.2.app, and /Applications/Xcode.app is gone on some (ultra2: "xcrun: error: missing
# DEVELOPER_DIR path") and an older Xcode on others (the AWS Macs' 26.x), which an FFI build must
# not use beside a 27.2 app build.
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  xcode_apps="${xcode_apps:-/Applications}"
  pins="$cmux_mobile_dir/../scripts/ci/xcode-pins.txt"
  major="$(sw_vers -productVersion 2>/dev/null | cut -d. -f1)" || major=""
  pin="$( [[ -f "$pins" && -n "$major" ]] && awk -v m="$major" '$1 == m { print $2 }' "$pins" )" || pin=""
  selected="$(xcode-select -p 2>/dev/null)" || selected=""
  if [[ -n "$pin" && -d "$xcode_apps/Xcode_$pin.app/Contents/Developer" ]]; then
    DEVELOPER_DIR="$xcode_apps/Xcode_$pin.app/Contents/Developer"
  elif [[ -n "$selected" && "$selected" == *.app/Contents/Developer && -d "$selected" ]]; then
    DEVELOPER_DIR="$selected"
  else
    DEVELOPER_DIR="$xcode_apps/Xcode.app/Contents/Developer"
  fi
fi
export DEVELOPER_DIR
# --- end xcode default ---
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}"
# A stalled registry read is retried, not fatal: cargo's defaults (3 tries, a 30 s low-speed window)
# lost the iOS reliability matrix's nightly when a CI Mac's link to index.crates.io crawled under
# 10 B/s for two minutes (run 47297936974, `cargo fetch --locked`: "failed to download from
# https://index.crates.io/to/ki/tokio"). The same values the workflows' cargo steps set; a caller's own wins.
export CARGO_NET_RETRY="${CARGO_NET_RETRY:-10}"
export CARGO_HTTP_TIMEOUT="${CARGO_HTTP_TIMEOUT:-120}"
# Thin LTO would leave LLVM bitcode that Apple's ld may not read.
export CARGO_PROFILE_RELEASE_LTO=off
jobs="${JOBS:-6}"
target_dir="${CARGO_TARGET_DIR:-$rust_dir/target}"
name=CmuxMobileLinkFFIFFI
lib=libcmux_mobile_link_ffi.a
simulator_only=0
for arg in "$@"; do
  case "$arg" in
    --simulator-only) simulator_only=1 ;;
    *) echo "usage: build-xcframework.sh [--simulator-only]" >&2; exit 2 ;;
  esac
done
targets=(aarch64-apple-ios aarch64-apple-ios-sim)
if [[ "$simulator_only" == 1 ]]; then
  targets=(aarch64-apple-ios-sim)
fi

# --- cargo on PATH (tests/test_ios_ffi_cargo_path.py runs this block) ---
# A Mac whose PATH has rustup but not its proxies (Homebrew's rustup keeps them in its keg, and
# ~/.cargo/bin may be off PATH) died "cargo: command not found" (exit 127, 2026-12-14). Take the
# first directory holding a cargo proxy.
if ! command -v cargo >/dev/null 2>&1; then
  rustup_bin="$(command -v rustup 2>/dev/null)" || rustup_bin=""
  [[ -z "$rustup_bin" ]] || rustup_bin="$(dirname "$(readlink -f "$rustup_bin")")" || rustup_bin=""
  for dir in "${CARGO_HOME:-$HOME/.cargo}/bin" "$HOME/.cargo/bin" "$rustup_bin"; do
    if [[ -n "$dir" && -x "$dir/cargo" ]]; then
      export PATH="$dir:$PATH"
      break
    fi
  done
  command -v cargo >/dev/null 2>&1 || {
    echo "build-xcframework.sh: no cargo on PATH, in ${CARGO_HOME:-$HOME/.cargo}/bin or beside rustup; install rustup (https://rustup.rs)" >&2
    exit 127
  }
fi
# --- end cargo on PATH ---

cd "$rust_dir"
installed="$(rustup target list --installed)"
for target in "${targets[@]}"; do
  grep -qx "$target" <<<"$installed" || rustup target add "$target"
done

# webrtc-util depends on nix 0.26, whose Apple system-control socket code
# names libc items (sockaddr_ctl, AF_SYS_CONTROL, SYSPROTO_*) that current libc
# no longer exports for iOS. For the iOS builds only, patch nix with a copy
# that defines them itself (the Darwin values). The checked-in Cargo.lock is
# restored afterwards; host builds and tests use stock nix. A run killed before
# that restore (a CI step timeout) leaves the patched lock: put it back first.
bash "$rust_dir/scripts/restore-ios-patch-lock.sh"
# An owned CI Mac's cargo goes out through one pinned egress forward (~/.cargo/config.toml [http] proxy), and those
# forwards drop: the pin moves only after two 5-minute misses, and a running cargo keeps the proxy it started with,
# so retries alone fail. The matrix nightly lost its phone cells twice on 2026-12-04 that way (runs 47297936974 and
# 47326891246, each a few seconds from the re-pin). Use the pinned forward if it reaches index.crates.io, else the
# first one of ~/.config/github-egress/forwards that does; never direct. No forwards file (a laptop, a hosted
# runner) or a caller's CARGO_HTTP_PROXY: nothing changes.
picked_crates_proxy=0
pick_crates_proxy() {
  local forwards="${GITHUB_EGRESS_FORWARDS:-$HOME/.config/github-egress/forwards}" pinned p
  [[ "$picked_crates_proxy" == 1 ]] && unset CARGO_HTTP_PROXY && picked_crates_proxy=0
  [[ -z "${CARGO_HTTP_PROXY:-}" && -f "$forwards" ]] || return 0
  pinned="$(awk '/^\[/{s=($0=="[http]")} s && /^[ \t]*proxy[ \t]*=/{sub(/^[^=]*=[ \t]*/,""); sub(/[ \t]*#.*$/,""); gsub(/"/,""); print; exit}' \
    "${CARGO_HOME:-$HOME/.cargo}/config.toml" 2>/dev/null)" || pinned=""
  for p in $pinned $(cat "$forwards"); do
    if curl -fsS -o /dev/null -m 15 -x "$p" https://index.crates.io/config.json 2>/dev/null; then
      if [[ "$p" != "$pinned" ]]; then
        echo "cargo: ${pinned:-no pinned proxy} does not reach index.crates.io; fetching through $p" >&2
        export CARGO_HTTP_PROXY="$p"
        picked_crates_proxy=1
      fi
      return 0
    fi
  done
  echo "warning: no egress forward reached index.crates.io; cargo keeps ${pinned:-its own proxy}" >&2
}
pick_crates_proxy
# A forward can still drop mid-fetch: pick again and fetch once more (what was downloaded stays).
if ! cargo fetch --locked; then
  pick_crates_proxy
  cargo fetch --locked
fi
cargo_home="${CARGO_HOME:-$HOME/.cargo}"
# No builder path in the library: panic and log locations name the crates
# registry and this checkout by fixed prefixes, so the same source gives the same
# bytes on every build host and the app's update does not change with the
# runner's home or work folder. Encoded flags keep a path with spaces whole.
repo_root="$(cd "$cmux_mobile_dir/.." && pwd)"
rustflags=()
[[ -z "${CARGO_ENCODED_RUSTFLAGS:-}" ]] || IFS=$'\x1f' read -ra rustflags <<<"$CARGO_ENCODED_RUSTFLAGS"
[[ -n "${CARGO_ENCODED_RUSTFLAGS:-}" || -z "${RUSTFLAGS:-}" ]] || read -ra rustflags <<<"$RUSTFLAGS"
rustflags+=("--remap-path-prefix=$cargo_home=/cargo" "--remap-path-prefix=$repo_root=/cmux")
CARGO_ENCODED_RUSTFLAGS="$(IFS=$'\x1f'; printf '%s' "${rustflags[*]}")"
export CARGO_ENCODED_RUSTFLAGS
unset RUSTFLAGS
# The same for the C that crates compile through cc (ring's __FILE__ strings).
# cc splits CFLAGS on whitespace, so a path with a space (a fleet worker's
# "Application Support" work folder) is left unmapped rather than breaking clang.
for map in "$cargo_home=/cargo" "$repo_root=/cmux"; do
  [[ "$map" =~ [[:space:]] ]] || CFLAGS="${CFLAGS:+$CFLAGS }-ffile-prefix-map=$map"
done
export CFLAGS
nix_src="$(ls -d "$cargo_home"/registry/src/*/nix-0.26.4 2>/dev/null | head -1)"
[[ -d "$nix_src" ]] || { echo "error: nix-0.26.4 source not found under $cargo_home/registry/src" >&2; exit 1; }
# The patched copy lives in the target dir at a fixed path, and an identical copy is kept as it is:
# a path dependency is fingerprinted by its files' mtimes, so rewriting it would rebuild nix and
# every crate above it (webrtc-*) in a warm target dir.
patched="$target_dir/ios-patches/nix-0.26.4"
staged="$patched.new"
rm -rf "$staged"
mkdir -p "$(dirname "$patched")"
cp -R "$nix_src" "$staged"
chmod -R u+w "$staged"
sed -i '' -e 's/libc::sockaddr_ctl/crate::darwin_ctl::sockaddr_ctl/g' \
  -e 's/libc::AF_SYS_CONTROL/crate::darwin_ctl::AF_SYS_CONTROL/g' "$staged/src/sys/socket/addr.rs"
sed -i '' -e 's/libc::SYSPROTO_EVENT/crate::darwin_ctl::SYSPROTO_EVENT/g' \
  -e 's/libc::SYSPROTO_CONTROL/crate::darwin_ctl::SYSPROTO_CONTROL/g' "$staged/src/sys/socket/mod.rs"
# A path dependency is linted like workspace code; nix denies `unused`, which
# newer rustc reports on code nix never meant to keep.
sed -i '' -e 's/^#!\[deny(unused)\]/#![allow(warnings)]/' "$staged/src/lib.rs"
cat >> "$staged/src/lib.rs" <<'RUST'

/// cmux-next-ios patch: Darwin's system-control socket items, which libc no
/// longer exports for iOS (`<sys/kern_control.h>`, `<sys/sys_domain.h>`).
#[cfg(any(target_os = "ios", target_os = "macos"))]
#[allow(non_camel_case_types, missing_docs)]
pub mod darwin_ctl {
    pub const AF_SYS_CONTROL: libc::c_int = 2;
    pub const SYSPROTO_EVENT: libc::c_int = 1;
    pub const SYSPROTO_CONTROL: libc::c_int = 2;
    #[repr(C)]
    #[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
    pub struct sockaddr_ctl {
        pub sc_len: libc::c_uchar,
        pub sc_family: libc::c_uchar,
        pub ss_sysaddr: u16,
        pub sc_id: u32,
        pub sc_unit: u32,
        pub sc_reserved: [u32; 5],
    }
}
RUST
if [[ -d "$patched" ]] && diff -rq "$staged" "$patched" >/dev/null 2>&1; then
  rm -rf "$staged"
else
  rm -rf "$patched"
  mv "$staged" "$patched"
fi
# The saved lock lives in this checkout's own target/ (not the shared CARGO_TARGET_DIR) and
# exists only while the lock is patched; restore-ios-patch-lock.sh reads a leftover one as a
# killed run's.
lock_orig="$rust_dir/target/ios-patches/Cargo.lock.orig"
mkdir -p "$(dirname "$lock_orig")"
cp Cargo.lock "$lock_orig"
restore_lock() { cp "$lock_orig" "$rust_dir/Cargo.lock"; rm -f "$lock_orig"; }
trap restore_lock EXIT
# An untrapped signal ends bash without its EXIT trap: exit through it instead.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
ios_patch=(--config "patch.crates-io.nix.path=\"$patched\"")

# Each build gets the SDK of its own target from the selected Xcode. An SDKROOT
# from the runner's environment wins over rustc's own xcrun lookup, so a Mac whose
# runner exports the Command Line Tools macOS SDK linked iOS cdylibs (boringtun)
# against MacOSX27.2.sdk/usr/lib/libiconv.2.tbd and failed: "building for 'iOS',
# but linking in dylib ... built for 'macOS'" (run 46144645271).
sdk_for() {
  case "$1" in
    *-apple-ios-sim) env -u SDKROOT xcrun --sdk iphonesimulator --show-sdk-path ;;
    *-apple-ios) env -u SDKROOT xcrun --sdk iphoneos --show-sdk-path ;;
    *) env -u SDKROOT xcrun --sdk macosx --show-sdk-path ;;
  esac
}
for target in "${targets[@]}"; do
  sdk="$(sdk_for "$target")"
  [[ -d "$sdk" ]] || { echo "error: xcrun named no SDK for $target under DEVELOPER_DIR=$DEVELOPER_DIR (got '$sdk')" >&2; exit 1; }
  SDKROOT="$sdk" cargo build --release -j "$jobs" -p cmux-mobile-link-ffi --lib --target "$target" "${ios_patch[@]}"
  exported="$(nm -g "$target_dir/$target/release/$lib" 2>/dev/null | grep -c ' T _uniffi_cmux_mobile_link_ffi_' || true)"
  echo "$target: $exported exported uniffi symbols"
  [[ "$exported" -gt 0 ]] || { echo "error: $lib for $target exports no uniffi symbols" >&2; exit 1; }
done

restore_lock
trap - EXIT HUP INT TERM

# Bindings come from the host library (uniffi library mode). A simulator-only build reads the
# simulator slice's static library instead (see --simulator-only above): no host library build.
if [[ "$simulator_only" == 1 ]]; then
  bindgen_library="$target_dir/aarch64-apple-ios-sim/release/$lib"
else
  SDKROOT="$(sdk_for host)" cargo build --release -j "$jobs" -p cmux-mobile-link-ffi --lib
  bindgen_library="$target_dir/release/libcmux_mobile_link_ffi.dylib"
fi
gen="$(mktemp -d)"
trap 'rm -rf "$gen"' EXIT
SDKROOT="$(sdk_for host)" cargo run --release -j "$jobs" -p cmux-mobile-link-ffi --features bindgen --bin uniffi-bindgen -- \
  generate --library "$bindgen_library" --language swift --out-dir "$gen"

sources="$cmux_mobile_dir/CmuxMobileKit/Sources/CmuxMobileLinkFFI"
mkdir -p "$sources"
cp "$gen/CmuxMobileLinkFFI.swift" "$sources/CmuxMobileLinkFFI.swift"

version="$(sed -n 's/^version = "\(.*\)"$/\1/p' crates/cmux-mobile-link-ffi/Cargo.toml | head -1)"
frameworks="$cmux_mobile_dir/CmuxMobileKit/Frameworks"
xcf="$frameworks/CmuxMobileLinkFFI.xcframework"
rm -rf "$xcf"
mkdir -p "$xcf"
entries=""
add_slice() {
  local slice="$1" supported="$2" variant="$3" target="$4"
  local fw="$xcf/$slice/$name.framework"
  mkdir -p "$fw/Headers" "$fw/Modules"
  cp "$target_dir/$target/release/$lib" "$fw/$name"
  cp "$gen/$name.h" "$fw/Headers/"
  printf 'framework module %s {\n    umbrella header "%s.h"\n    export *\n    module * { export * }\n}\n' \
    "$name" "$name" > "$fw/Modules/module.modulemap"
  cat > "$fw/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>$name</string>
  <key>CFBundleIdentifier</key><string>dev.cmux.mobile.$name</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$supported</string></array>
  <key>MinimumOSVersion</key><string>$IPHONEOS_DEPLOYMENT_TARGET</string>
</dict></plist>
PLIST
  plutil -lint "$fw/Info.plist" >/dev/null
  local variant_key=""
  [[ -z "$variant" ]] || variant_key="<key>SupportedPlatformVariant</key><string>$variant</string>"
  entries+="<dict><key>BinaryPath</key><string>$name.framework/$name</string><key>LibraryIdentifier</key><string>$slice</string><key>LibraryPath</key><string>$name.framework</string><key>SupportedArchitectures</key><array><string>arm64</string></array><key>SupportedPlatform</key><string>ios</string>$variant_key</dict>"
}
if [[ "$simulator_only" != 1 ]]; then
  add_slice ios-arm64 iPhoneOS "" aarch64-apple-ios
fi
add_slice ios-arm64-simulator iPhoneSimulator simulator aarch64-apple-ios-sim
cat > "$xcf/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>AvailableLibraries</key><array>$entries</array>
  <key>CFBundlePackageType</key><string>XFWK</string>
  <key>XCFrameworkFormatVersion</key><string>1.0</string>
</dict></plist>
PLIST
plutil -lint "$xcf/Info.plist" >/dev/null
if [[ "$simulator_only" == 1 ]]; then
  echo "ios-arm64-simulator only (build-xcframework.sh --simulator-only): not the full framework; never save or reuse it as one" \
    > "$xcf/simulator-only"
fi

if [[ "${SKIP_VERIFY:-0}" != 1 ]]; then
  # Typecheck the bindings against the simulator slice and link a program
  # that calls into the library, so missing system frameworks show up here.
  check="$(mktemp -d)"
  trap 'rm -rf "$gen" "$check"' EXIT
  cat > "$check/main.swift" <<'SWIFT'
print("cmux-mobile-link-ffi \(cmuxMobileVersion())")
SWIFT
  xcrun --sdk iphonesimulator swiftc -target "arm64-apple-ios${IPHONEOS_DEPLOYMENT_TARGET}-simulator" \
    -F "$xcf/ios-arm64-simulator" -framework "$name" -framework Security -framework SystemConfiguration -framework CFNetwork \
    -module-name CmuxMobileLinkFFICheck "$sources/CmuxMobileLinkFFI.swift" "$check/main.swift" -o "$check/cmux-mobile-link-ffi-check"
  echo "verified: bindings typecheck and link for the iOS simulator"
fi

echo "xcframework: $xcf"
echo "swift:       $sources/CmuxMobileLinkFFI.swift"
du -sh "$xcf"/*/ | sed 's/^/  /'
