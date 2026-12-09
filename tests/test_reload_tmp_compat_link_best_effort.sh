#!/usr/bin/env bash
# Regression test: reload.sh points /tmp/cmux-<tag> at the build's DerivedData. On a Mac shared by several
# accounts that link can be another account's (sticky /tmp), and `rm -rf` of it failed the whole reload after a
# successful build (scale-fixture step 3bfccc5e on a fleet host, 2026-12-03). The link is best effort now.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RELOAD="$ROOT_DIR/scripts/reload.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }

# Run the real function, not a copy of it.
functions="$(awk '
  /^link_tmp_compat_derived_data\(\) \{$/ { on = 1 }
  on { print }
  on && /^\}$/ { on = 0 }
' "$RELOAD")"
[[ "$functions" == *"link_tmp_compat_derived_data()"* ]] || fail "could not find link_tmp_compat_derived_data in reload.sh"
eval "$functions"

TMP_DIR="$(mktemp -d)"
trap 'chmod -R u+w "$TMP_DIR" 2>/dev/null; rm -rf "$TMP_DIR"' EXIT
mkdir -p "$TMP_DIR/derived-a" "$TMP_DIR/derived-b" "$TMP_DIR/tmp"

# The usual case: a fresh link, then a stale one replaced.
link_tmp_compat_derived_data "$TMP_DIR/derived-a" "$TMP_DIR/tmp/cmux-probe"
[[ "$(readlink "$TMP_DIR/tmp/cmux-probe")" == "$TMP_DIR/derived-a" ]] || fail "the link was not made"
link_tmp_compat_derived_data "$TMP_DIR/derived-b" "$TMP_DIR/tmp/cmux-probe"
[[ "$(readlink "$TMP_DIR/tmp/cmux-probe")" == "$TMP_DIR/derived-b" ]] || fail "a stale link was not replaced"
echo "PASS: the link is made and a stale one replaced"

# A link this account cannot remove (a directory it may not write, as another account's link in a sticky /tmp).
chmod a-w "$TMP_DIR/tmp"
if rm -f "$TMP_DIR/tmp/cmux-probe" 2>/dev/null; then
  echo "SKIP: this account can remove anything (root); the refusal is not reproducible here"
  exit 0
fi
set +e
output="$(link_tmp_compat_derived_data "$TMP_DIR/derived-a" "$TMP_DIR/tmp/cmux-probe" 2>&1)"
status=$?
set -e
[[ "$status" -eq 0 ]] || fail "a link another account owns failed the reload (exit $status)"
[[ "$output" == *"could not point"* ]] || fail "no warning for the link left as is: $output"
[[ "$(readlink "$TMP_DIR/tmp/cmux-probe")" == "$TMP_DIR/derived-b" ]] || fail "the other account's link changed"
echo "PASS: a link this account cannot replace warns and does not fail the reload"
