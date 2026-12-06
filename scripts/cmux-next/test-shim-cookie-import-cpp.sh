#!/usr/bin/env bash
# Standalone C++ unit test for CHIPS partitioned cookie import fail-closed routing (CMUX-2536).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/test.cc" <<'EOF'
#include <cassert>
#include <iostream>
#include "cookie_import_routing.h"

int main() {
  using namespace cmux_shim;

  // Unpartitioned cookies always use standard SetCookie (with or without API 44, HTTP or HTTPS).
  assert(DecideCookieImportRoute("", false, false) == CookieImportRoute::kStandard);
  assert(DecideCookieImportRoute("", true, true) == CookieImportRoute::kStandard);

  // Partitioned secure cookie with API 44 routes strictly to cmux_set_partitioned_cookie.
  assert(DecideCookieImportRoute("https://top.example.com", true, true) == CookieImportRoute::kPartitioned);

  // FAIL CLOSED: Partitioned cookie on CEF < 44 MUST be rejected, never silently unpartitioned.
  assert(DecideCookieImportRoute("https://top.example.com", false, true) == CookieImportRoute::kRejectFailClosed);

  // FAIL CLOSED: Non-secure partitioned cookie violates CHIPS and MUST be rejected.
  assert(DecideCookieImportRoute("https://top.example.com", true, false) == CookieImportRoute::kRejectFailClosed);

  std::cout << "cookie_import_routing_test: ok\n";
  return 0;
}
EOF

clang++ -std=c++20 -Wall -Wextra -Werror \
  -I "$ROOT/Packages/macOS/CmuxNext/CEFShim/src" \
  "$TMP/test.cc" -o "$TMP/test"
"$TMP/test"
