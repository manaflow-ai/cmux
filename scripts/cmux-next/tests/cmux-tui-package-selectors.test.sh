#!/usr/bin/env bash
# Regression guard for historical cmux-tui probe commits whose workspace predates one of the current crates.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
workflow="$ROOT/.github/workflows/cmux-tui-spec.yml"
judge="$ROOT/.github/workflows/cmux-next-post-merge.yml"
fail() { echo "FAIL: $*" >&2; exit 1; }

grep -q 'cargo metadata --locked --no-deps --format-version 1' "$workflow" \
  || fail "acpmux tests do not inspect the checked-out workspace"
grep -q 'workspace_packages\["\$package"\]=1' "$workflow" \
  || fail "workspace package names are not retained"
grep -q 'omitted_packages+=("\$package")' "$workflow" \
  || fail "missing -p selectors are not reported"
grep -Fq "container: \${{ '' }}" "$judge" \
  || fail "post-merge judge has no explicit host-native container declaration"

# The filtering loop must cover every package selector before the derived pkgs array is built.  This catches a
# future edit that adds a new -p entry below the guard and reintroduces the historical-probe failure.
metadata_line=$(grep -n 'cargo metadata --locked --no-deps --format-version 1' "$workflow" | head -1 | cut -d: -f1)
pkgs_line=$(grep -n '^          pkgs=() targets=()' "$workflow" | head -1 | cut -d: -f1)
(( metadata_line < pkgs_line )) || fail "package filtering runs after pkgs are derived"

echo "cmux-tui package selector regression: PASS"
