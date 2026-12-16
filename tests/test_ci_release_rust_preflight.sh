#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW="$ROOT/.github/workflows/release.yml"
fail() { echo "FAIL: $*" >&2; exit 1; }

step="$(awk '/- name: Install build deps$/{seen=1; next} seen && /^      - name:/{exit} seen{print}' "$WORKFLOW")"
grep -Fq '. scripts/lib/rust-targets.sh' <<<"$step" || fail "release does not source retrying Rust helpers"
grep -Fq 'ensure_rust_toolchain "$CMUX_TUI_RUST_TOOLCHAIN"' <<<"$step" || fail "release does not preflight pinned toolchain"
grep -Fq 'ensure_rust_targets --toolchain "$CMUX_TUI_RUST_TOOLCHAIN" aarch64-apple-darwin x86_64-apple-darwin' <<<"$step" || fail "release does not preflight both Darwin targets"

install_line=$(grep -n 'ensure_rust_toolchain "$CMUX_TUI_RUST_TOOLCHAIN"' "$WORKFLOW" | cut -d: -f1)
notice_line=$(grep -n 'Start generating third-party notices' "$WORKFLOW" | cut -d: -f1)
(( install_line < notice_line )) || fail "toolchain preflight moved after notice generation"
echo "release Rust preflight is serial and precedes notices fan-out"
