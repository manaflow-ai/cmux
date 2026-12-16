#!/usr/bin/env bash
# Pre-compilation release toolchain preflight (Rust, Go, Node, Zig, notarytool/stapler,
# resident create-dmg kit, and optional resident Ghostty CLI helper).
# Defaults to warn mode during rollout so missing tools fall back cleanly to setup steps;
# set CMUX_RELEASE_PREFLIGHT_MODE=enforce once every release Mac carries the baked pack.
set -euo pipefail

mode="${CMUX_RELEASE_PREFLIGHT_MODE:-warn}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
helper_py="$script_dir/resident_release_helpers.py"
if [[ ! -f "$helper_py" ]]; then
  echo "::warning title=Release toolchain preflight::resident_release_helpers.py not found; continuing with fallback installs"
  exit 0
fi

rust_tc="${CMUX_TUI_RUST_TOOLCHAIN:-}"
if [[ -z "$rust_tc" && -f cmux-tui/rust-toolchain.toml ]]; then
  rust_tc="$(awk -F '"' '/^[[:space:]]*channel[[:space:]]*=/{print $2; exit}' cmux-tui/rust-toolchain.toml)"
fi
go_ver="${CMUX_GO_VERSION:-}"
if [[ -z "$go_ver" && -f daemon/remote/go.mod ]]; then
  go_ver="$(awk '$1 == "toolchain" {print $2; exit}' daemon/remote/go.mod)"
fi
node_ver="${CMUX_NODE_VERSION:-}"
if [[ -z "$node_ver" && -f .node-version-22 ]]; then
  node_ver="$(tr -d '[:space:]' < .node-version-22)"
fi
zig_ver="${ZIG_REQUIRED:-}"
if [[ -z "$zig_ver" && -x scripts/ghostty-zig-version.sh ]]; then
  zig_ver="$(bash scripts/ghostty-zig-version.sh 2>/dev/null || true)"
fi
dmg_ver="${CREATE_DMG_VERSION:-8.0.0}"

args=(
  preflight
  --mode "$mode"
  --rust-toolchain "$rust_tc"
  --go-version "$go_ver"
  --node-version "$node_ver"
  --zig-version "$zig_ver"
  --create-dmg-version "$dmg_ver"
)
if [[ -n "${CMUX_GHOSTTY_INPUT_DIGEST:-}" ]]; then
  args+=(--ghostty-input-digest "$CMUX_GHOSTTY_INPUT_DIGEST")
fi

report="$(python3 -I "$helper_py" "${args[@]}")" || rc=$?
rc="${rc:-0}"
echo "Release toolchain preflight ($mode): $report"
if [[ "$rc" != 0 ]]; then
  echo "::error title=Release toolchain preflight::missing pinned release tools ($report)" >&2
  exit "$rc"
fi
