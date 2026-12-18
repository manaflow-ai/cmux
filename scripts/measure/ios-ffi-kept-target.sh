#!/usr/bin/env bash
# Seconds for the INTERNAL archive's CmuxMobileLinkFFI cargo build (cmux-mobile-link-ffi --release --lib, as
# cmux-next-ios/rust/scripts/build-xcframework.sh runs it per target) on an R2 seed miss: once from an empty target
# dir (before: hosted-fallback fleet Macs kept the target under RUNNER_TEMP), then from a second, fresh copy of the
# commit at another path (newer mtimes, as testflight-build.sh's per-run work dir is) on the same kept target (after:
# CMUX_MOBILE_RUST_TARGET under $HOME), then once more after touching the FFI crates' sources. The host target stands
# in for the two iOS targets (same crates and profile; on Linux there is no iOS SDK).
#   cmux-ci test --setup rust --timeout 2400 -- bash scripts/measure/ios-ffi-kept-target.sh
set -euo pipefail
src=$(git rev-parse --show-toplevel)
w=$(mktemp -d)
t="$w/kept-target"
mkdir -p "$w/a" "$w/b"
cp -R "$src/cmux-next-ios" "$src/cmux-tui" "$src/vendor" "$w/a/" 2>/dev/null || cp -R "$src/." "$w/a/"
cp -R "$w/a/." "$w/b/"
rm -rf "$w/a/cmux-next-ios/rust/target" "$w/b/cmux-next-ios/rust/target"
build() {
  local s=$SECONDS
  (cd "$1/cmux-next-ios/rust" && CARGO_TARGET_DIR="$t" cargo build --release -j "${JOBS:-8}" -p cmux-mobile-link-ffi --lib -q)
  echo "BENCH $2: $((SECONDS - s)) s"
}
build "$w/a" "cold (empty target)"
build "$w/b" "kept target, fresh checkout at a new path"
find "$w/b/cmux-next-ios/rust/crates" -name '*.rs' -exec touch {} +
build "$w/b" "kept target, FFI crate sources touched"
echo "BENCH target size: $(du -sh "$t" | cut -f1)"
