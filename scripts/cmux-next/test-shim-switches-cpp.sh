#!/usr/bin/env bash
# Compiles the shim's feature-list switch merge
# (CEFShim/src/command_line_switches.h, no CEF needed) and runs its cases.
# Small: one clang++ call.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/shim-switches.XXXXXX")"
trap 'rm -rf "$work"' EXIT
# shellcheck source=lib/cxx.sh
source "$root/scripts/cmux-next/lib/cxx.sh"
"${cxx[@]}" -std=c++17 -Wall -Werror -O1 \
  -o "$work/test" "$root/Packages/macOS/CmuxNext/CEFShim/tests/command_line_switches_test.cpp"
"$work/test"
# Keep the self-contained remote-browser-host switch-filter headers identical to CEFShim's.
for hdr in command_line_apply.h command_line_switches.h; do
  diff -u "$root/Packages/macOS/CmuxNext/CEFShim/src/$hdr" \
    "$root/cmux-tui/crates/cmux-remote-browser-host/csrc/$hdr" >&2 || {
    echo "FAIL: cmux-remote-browser-host/csrc/$hdr drifted from CEFShim/src/$hdr" >&2
    exit 1
  }
done
