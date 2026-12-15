#!/usr/bin/env bash
# A Debug reload must build with implicit modules: explicit module builds re-plan the
# module graph on every edit and made a one-file edit's rebuild about 24% slower.
# Release builds keep explicit modules, and CMUX_RELOAD_EXPLICIT_MODULES=1 keeps them on.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }

# Use the real function, not a copy.
eval "$(awk '/^reload_disables_explicit_modules\(\) \{/,/^}/' "$ROOT/scripts/reload.sh")"
declare -F reload_disables_explicit_modules >/dev/null \
  || fail "reload_disables_explicit_modules not found in reload.sh"

unset CMUX_RELOAD_EXPLICIT_MODULES
reload_disables_explicit_modules Debug || fail "a Debug reload must turn explicit modules off"
reload_disables_explicit_modules Release && fail "a Release build must keep explicit modules"
CMUX_RELOAD_EXPLICIT_MODULES=1 reload_disables_explicit_modules Debug \
  && fail "CMUX_RELOAD_EXPLICIT_MODULES=1 must keep explicit modules on"

# The build must take its decision from the function and pass both settings.
grep -Fq 'if reload_disables_explicit_modules "$BUILD_CONFIGURATION"; then' "$ROOT/scripts/reload.sh" \
  || fail "reload.sh does not decide explicit modules through reload_disables_explicit_modules"
grep -Fq 'XCODEBUILD_ARGS+=(SWIFT_ENABLE_EXPLICIT_MODULES=NO CLANG_ENABLE_EXPLICIT_MODULES=NO)' "$ROOT/scripts/reload.sh" \
  || fail "reload.sh does not pass both explicit-module settings"

echo "PASS: a Debug reload builds with implicit modules"
