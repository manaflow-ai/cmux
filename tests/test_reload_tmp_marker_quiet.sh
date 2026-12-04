#!/usr/bin/env bash
# reload.sh's /tmp markers (/tmp/cmux-last-*) are one file per Mac, owned by the account that wrote one first. A build
# as another account (a CI step user) may not replace it: write_tmp_marker skips that write without printing
# "Permission denied" (pair-e2e, 2026-12-03/04), and still writes a marker it may write. Runs reload.sh's own write_tmp_marker. Linux and macOS. Run: ./tests/test_reload_tmp_marker_quiet.sh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
TMP_DIR="$(mktemp -d)"
trap 'chmod -R u+w "$TMP_DIR" 2>/dev/null; rm -rf "$TMP_DIR"' EXIT

eval "$(sed -n '/^write_tmp_marker() {$/,/^}$/p' "$ROOT_DIR/scripts/reload.sh")"
declare -F write_tmp_marker >/dev/null || fail "reload.sh has no write_tmp_marker"
# Every /tmp marker write goes through it.
if grep -nE '>[[:space:]]*/tmp/cmux-last-' "$ROOT_DIR/scripts/reload.sh"; then
  fail "reload.sh writes a /tmp/cmux-last-* marker with a bare redirect"
fi

write_tmp_marker "$TMP_DIR/writable" "/tmp/cmux-debug-a.log"
[[ "$(cat "$TMP_DIR/writable")" == "/tmp/cmux-debug-a.log" ]] || fail "a writable marker was not written"

printf 'owner\n' > "$TMP_DIR/other-owner"
chmod 444 "$TMP_DIR/other-owner"
if [[ "$(id -u)" != 0 ]]; then
  out="$(write_tmp_marker "$TMP_DIR/other-owner" "/tmp/cmux-debug-b.log" 2>&1)" || fail "an unwritable marker failed the build"
  [[ -z "$out" ]] || fail "an unwritable marker printed: $out"
  [[ "$(cat "$TMP_DIR/other-owner")" == "owner" ]] || fail "the other account's marker changed"
fi

echo "PASS: reload.sh writes /tmp markers it may write and skips the rest quietly"
