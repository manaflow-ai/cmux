set -u
bash scripts/ci/init-submodule.sh ghostty-next 2>&1 | tail -2
if ! command -v zig >/dev/null; then
  zd="$RUNNER_TEMP/zig-0.17.0"; mkdir -p "$zd"
  curl -fsSL https://ziglang.org/download/0.17.0/zig-x86_64-linux-0.17.0.tar.xz | tar -xJ -C "$zd" --strip-components=1 || { pip install --user -q ziglang==0.17.0 && printf '#!/bin/sh\nexec python3 -m ziglang "$@"\n' > "$zd/zig" && chmod +x "$zd/zig"; }
  export PATH="$zd:$PATH"
fi
./scripts/ci/fetch-ghostty-zig-packages.sh ghostty-next 2>&1 | tail -3
cd cmux-tui
echo "== tools"; rustc -V; cargo -V; which zig cargo-zigbuild; zig version 2>&1; rustup target list --installed 2>&1 | head
grep -n "zig" ../.github/workflows/cmux-tui-build-package.yml | grep -i -E "version|setup-zig" | head -5
t=x86_64-unknown-linux-musl
rustup target add $t >/dev/null 2>&1
command -v cargo-zigbuild >/dev/null || cargo install --locked cargo-zigbuild@0.20.0 >/dev/null 2>&1
feat="$(../scripts/ci/acpmux-build-features.sh crates/acpmux-standalone/Cargo.toml $t acpmux-standalone)"
echo "features: $feat"
export CMUX_TUI_BUILD_COMMIT=9b1bdf2ac13a$(git -C .. rev-parse HEAD | cut -c13-) CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_INCREMENTAL=false CARGO_PROFILE_RELEASE_DEBUG=0 CARGO_PROFILE_RELEASE_STRIP=none
echo "commit $CMUX_TUI_BUILD_COMMIT"
time cargo zigbuild --config profile.release.package.cmux-tui.codegen-units=16 --config profile.release.package.cmux-tui-core.codegen-units=16 --config profile.release.package.acpmux.codegen-units=8 --release --locked --target $t -p acpmux-standalone --bin acpmux-standalone $feat 2>&1 | tail -5
td="$(cargo metadata --format-version 1 --no-deps 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["target_directory"])')"
echo "target_directory: $td"
b="$td/$t/release/acpmux-standalone"
[ -f "$b" ] || b="$(find "$td" .. "$HOME" -path "*$t/release/acpmux-standalone" -type f 2>/dev/null | head -1)"
echo "binary: $b"
ls -la $b; readelf -S --wide $b | grep -E " \.text| \.rodata| \.symtab"
cp $b "$FAST_CHECKS_OUT/acpmux-syms"; nm -n -C --defined-only $b > "$FAST_CHECKS_OUT/nm.txt"; gzip -1 "$FAST_CHECKS_OUT/acpmux-syms"; ls -la "$FAST_CHECKS_OUT"
