#!/usr/bin/env bash
# Compiles the passkey-configuration cache (CEFShim/src/passkey_config_cache.h, no CEF needed) and
# runs its cases with real threads: a probe that never returns costs a read one bounded wait at most.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/passkey-config-cache.XXXXXX")"
trap 'rm -rf "$work"' EXIT
# shellcheck source=lib/cxx.sh
source "$root/scripts/cmux-next/lib/cxx.sh"
"${cxx[@]}" -std=c++17 -Wall -Werror -O2 -pthread \
  -o "$work/test" "$root/Packages/macOS/CmuxNext/CEFShim/tests/passkey_config_cache_test.cpp"
"$work/test"
