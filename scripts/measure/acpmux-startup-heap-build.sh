#!/usr/bin/env bash
# Build a symbolized acpmux daemon binary for a startup heap profile, on the fleet's Linux pool:
#   cmux-ci test --route fleet --setup rust --artifact DIR -- bash scripts/measure/acpmux-startup-heap-build.sh
# The shipped Linux package is stripped, so `acpmux daemon heap-dump` names every frame "?". This
# builds the same program (acpmux-standalone, musl with mimalloc when the target is installed, else
# gnu) with line tables and no strip, and writes it xz-packed to $FAST_CHECKS_OUT. Run it on a
# copy of a daemon home with ACPMUX_HEAP_SAMPLE_BYTES set (sampling from start), then
# `acpmux daemon heap-dump --top 20`. LTO is off for build time: allocation sites do not change.
set -euo pipefail
cd "$(dirname "$0")/../../cmux-tui"
out=${FAST_CHECKS_OUT:?FAST_CHECKS_OUT (cmux-ci sets it)}
target=x86_64-unknown-linux-musl
if ! rustup target list --installed 2>/dev/null | grep -qx "$target"; then
  rustup target add "$target" >/dev/null 2>&1 || target=x86_64-unknown-linux-gnu
fi
if [ "$target" = x86_64-unknown-linux-musl ] && ! command -v musl-gcc >/dev/null 2>&1; then
  # mimalloc's C build needs a musl C compiler; without one, gnu keeps glibc's malloc.
  target=x86_64-unknown-linux-gnu
fi
export CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 \
  CARGO_PROFILE_RELEASE_DEBUG=line-tables-only CARGO_PROFILE_RELEASE_STRIP=none
cargo --version
echo "target=$target"
# Not --locked: a fleet worker's cargo may refresh the lock's git sources, which moves no allocation site.
# shellcheck disable=SC2046 # the features script prints whole cargo flags
cargo build --release --target "$target" -p acpmux-standalone --bin acpmux-standalone \
  $(../scripts/ci/acpmux-build-features.sh crates/acpmux-standalone/Cargo.toml "$target" acpmux-standalone)
# A fleet worker sets its own target dir (CARGO_TARGET_DIR or config), so ask cargo where it is.
tdir=$(cargo metadata --format-version 1 --no-deps | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')
bin=$tdir/$target/release/acpmux-standalone
"$bin" --version
xz -T0 -3 -c "$bin" > "$out/acpmux-symbolized-$target.xz"
echo "target=$target commit=$(git rev-parse HEAD 2>/dev/null || echo unknown)" > "$out/acpmux-symbolized.txt"
ls -la "$out"
