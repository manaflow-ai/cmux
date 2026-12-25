#!/usr/bin/env bash
# Build the sidebar resolver xcframework on a fleet build host.
set -euo pipefail
REPAIR_URL="https://github.com/manaflow-ai/cmuxterm-hq/blob/main/REPAIR.md"
repair_on_error() { echo "error: layout reducer FFI build failed; see $REPAIR_URL (sidebar layout reducer)" >&2; }
trap repair_on_error ERR

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
crate_dir="$repo_root/cmux-tui/crates/cmux-layout-reducer-ffi"
out_root="${CMUX_LAYOUT_REDUCER_FFI_OUT:-$repo_root/cmux-tui/target/cmux-layout-reducer-ffi}"
case "$out_root" in ""|"/") echo "error: CMUX_LAYOUT_REDUCER_FFI_OUT must name a directory; repair via REPAIR.md" >&2; exit 2;; esac
for tool in cargo rustup xcodebuild clang libtool lipo; do
  command -v "$tool" >/dev/null || { echo "error: $tool is required; repair via REPAIR.md" >&2; exit 1; }
done

archs="${CMUX_LAYOUT_REDUCER_FFI_ARCHS:-$(uname -m)}"
targets=(); libs=()
mkdir -p "$out_root/cargo" "$out_root/slices" "$out_root/macos"
for arch in ${archs//,/ }; do
  case "$arch" in
    arm64|aarch64) targets+=(aarch64-apple-darwin) ;;
    x86_64) targets+=(x86_64-apple-darwin) ;;
    *) echo "error: unsupported architecture $arch; repair via REPAIR.md" >&2; exit 2 ;;
  esac
done
installed="$(rustup target list --installed)"
for target in "${targets[@]}"; do
  grep -Fxq "$target" < <(printf '%s\n' "$installed") || { echo "error: Rust target $target is not installed; repair via REPAIR.md" >&2; exit 1; }
done
export CARGO_TARGET_DIR="$out_root/cargo"
# Machine code only: Apple's ld and nm (Xcode's LLVM) cannot read bitcode
# from a newer rustc ("Unknown attribute kind"), so a bitcode archive builds
# green and fails to link. Same rule as the cmux-terminal-client xcframework.
export CARGO_PROFILE_RELEASE_LTO="${CARGO_PROFILE_RELEASE_LTO:-off}"
export RUSTFLAGS="${RUSTFLAGS:+$RUSTFLAGS }-C embed-bitcode=no"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"


if [[ -f "$repo_root/scripts/cmux-next/lib/rust-cache-env.sh" ]]; then
  # shellcheck source=lib/rust-cache-env.sh
  source "$repo_root/scripts/cmux-next/lib/rust-cache-env.sh"
  cmux_next_rust_cache_env
fi

for target in "${targets[@]}"; do
  (cd "$crate_dir" && cargo build --locked --release --target "$target")
done

xcframework="$out_root/CCmuxLayoutReducerFFI.xcframework"
stamp_file="$out_root/CCmuxLayoutReducerFFI.xcframework.stamp"
# Single-process stamp + xcframework check: replaces 4x shasum+awk + find|grep forks
# on every warm build with one python3 -I call (byte-identical stamp).
lr_status="$(
  python3 -I - "$MACOSX_DEPLOYMENT_TARGET" "${BASH_SOURCE[0]}" "$crate_dir/include/cmux_layout_reducer_ffi.h" \
    "$out_root" "$xcframework" "$stamp_file" "${targets[@]}" <<'PY'
import hashlib
import os
import sys

deploy, script_path, header_path, out_root, xcfw, stamp_file = sys.argv[1:7]
targets = sys.argv[7:]


def sha_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


parts = [
    f"v1|deploy={deploy}|targets={' '.join(targets)}",
    f"script={sha_file(script_path)}",
    f"header={sha_file(header_path)}",
]
for t in targets:
    lib = os.path.join(out_root, "cargo", t, "release", "libcmux_layout_reducer_ffi.a")
    parts.append(f"{t}={sha_file(lib)}")
stamp = "|".join(parts)

hit = False
if os.path.isfile(os.path.join(xcfw, "Info.plist")) and os.path.isfile(stamp_file):
    try:
        cached = open(stamp_file, "r", encoding="utf-8", errors="replace").read().strip()
    except OSError:
        cached = ""
    if cached == stamp:
        for _, _, filenames in os.walk(xcfw):
            if "libcmux_layout_reducer_ffi.a" in filenames:
                hit = True
                break
print(f"{'HIT' if hit else 'MISS'} {stamp}")
PY
)"
if [[ "$lr_status" == HIT\ * ]]; then
  printf 'built %s\n' "$xcframework"
  exit 0
fi
stamp="${lr_status#MISS }"

rm -f "$stamp_file"
for target in "${targets[@]}"; do
  lib="$out_root/cargo/$target/release/libcmux_layout_reducer_ffi.a"
  arch="${target%%-*}"; [[ "$arch" == aarch64 ]] && arch=arm64
  obj="$out_root/slices/$target.o"; out="$out_root/slices/$target.a"
  exports="$out_root/slices/$target.exports"
  # Every C function the header declares (cmux_layout_reducer_*, cmux_sidebar_*, cmux_focus_* and the rest), as
  # build-app-ffi.sh exports them: a prefix list left the typed calls out of this artifact.
  grep -oE '\bcmux_[a-z0-9_]+\(' "$crate_dir/include/cmux_layout_reducer_ffi.h" | tr -d '(' | sort -u | sed 's/^/_/' > "$exports"
  clang -target "$arch-apple-macos$MACOSX_DEPLOYMENT_TARGET" -r -nostdlib -Wl,-force_load,"$lib" -Wl,-exported_symbols_list,"$exports" -o "$obj"
  libtool -static -o "$out" "$obj"; libs+=("$out")
done
if ((${#libs[@]} == 1)); then
  rm -f "$out_root/macos/libcmux_layout_reducer_ffi.a" && { cp -c "${libs[0]}" "$out_root/macos/libcmux_layout_reducer_ffi.a" 2>/dev/null || cp "${libs[0]}" "$out_root/macos/libcmux_layout_reducer_ffi.a"; }
else
  lipo -create "${libs[@]}" -output "$out_root/macos/libcmux_layout_reducer_ffi.a"
fi
headers="$out_root/headers/CCmuxLayoutReducerFFI"
mkdir -p "$headers"
cp "$crate_dir/include/cmux_layout_reducer_ffi.h" "$headers/"
cat > "$headers/module.modulemap" <<'EOF'
module CCmuxLayoutReducerFFI {
    header "cmux_layout_reducer_ffi.h"
    export *
}
EOF
rm -rf "$xcframework"
xcodebuild -create-xcframework \
  -library "$out_root/macos/libcmux_layout_reducer_ffi.a" \
  -headers "$out_root/headers" \
  -output "$xcframework" >/dev/null
printf '%s\n' "$stamp" > "$stamp_file.tmp.$$" && mv "$stamp_file.tmp.$$" "$stamp_file"
printf 'built %s\n' "$xcframework"
