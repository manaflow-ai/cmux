#!/usr/bin/env bash
# Rebuilds the bare `#N` ranking's Rust (cmux-tui crate cmux-reference-rank) as the wasm the chips
# load (src/agent-session/acpmux/chips/reference_rank.wasm, committed like transcript_view.wasm).
# Run after changing the crate; needs `rustup target add wasm32-unknown-unknown`.
set -euo pipefail
webviews="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
tui="$webviews/../cmux-tui"
target="${CARGO_TARGET_DIR:-$tui/target}"
CARGO_PROFILE_RELEASE_STRIP=true CARGO_TARGET_DIR="$target" \
  cargo build --manifest-path "$tui/Cargo.toml" --release -p cmux-reference-rank --lib --target wasm32-unknown-unknown
cp "$target/wasm32-unknown-unknown/release/cmux_reference_rank.wasm" \
  "$webviews/src/agent-session/acpmux/chips/reference_rank.wasm"
