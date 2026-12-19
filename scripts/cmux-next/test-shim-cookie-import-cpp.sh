#!/usr/bin/env bash
# Compiles the shim's cookie import guards, no CEF needed, and runs their cases:
# the CHIPS routing guard (CEFShim/src/cookie_import_routing.h) and which
# imported cookies may replace a newer one cmux holds
# (CEFShim/src/cookie_import_freshness.h). Small: two clang++ calls.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/shim-cookie-import.XXXXXX")"
trap 'rm -rf "$work"' EXIT
# shellcheck source=lib/cxx.sh
source "$root/scripts/cmux-next/lib/cxx.sh"
"${cxx[@]}" -std=c++20 -Wall -Wextra -Werror -O1 \
  -o "$work/test" "$root/Packages/macOS/CmuxNext/CEFShim/tests/cookie_import_routing_test.cpp"
"$work/test"
"${cxx[@]}" -std=c++20 -Wall -Wextra -Werror -O1 \
  -o "$work/freshness" "$root/Packages/macOS/CmuxNext/CEFShim/tests/cookie_import_freshness_test.cpp"
"$work/freshness"
