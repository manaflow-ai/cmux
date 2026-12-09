#!/usr/bin/env bash
# Compiles the shim's frame identifier parse (CEFShim/src/frame_identifier.h,
# no CEF needed) and runs its cases. Small: one clang++ call.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/shim-frame-identifier.XXXXXX")"
trap 'rm -rf "$work"' EXIT
# shellcheck source=lib/cxx.sh
source "$root/scripts/cmux-next/lib/cxx.sh"
"${cxx[@]}" -std=c++17 -Wall -Werror -O2 \
  -o "$work/test" "$root/Packages/macOS/CmuxNext/CEFShim/tests/frame_identifier_test.cpp"
"$work/test"
