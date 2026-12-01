#!/usr/bin/env bash
# Builds cmux-home-rules-call (cmux-tui/crates/cmux-home-rules/src/bin) and prints its path.
# CmuxHomeCore's HomeChatRules asks it in `swift test` when no app installed a caller
# (plans/cmux-next/mobile-rust-core.md, slice 2). Callers export CMUX_HOME_RULES_CALL to the path.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
export PATH="$PATH:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin"
command -v cargo >/dev/null 2>&1 || { echo "home-rules-call.sh: no cargo on PATH" >&2; exit 1; }
target="${CARGO_TARGET_DIR:-$root/cmux-tui/target}"
cargo build --quiet --locked --manifest-path "$root/cmux-tui/Cargo.toml" -p cmux-home-rules --bin cmux-home-rules-call >&2
echo "$target/debug/cmux-home-rules-call"
