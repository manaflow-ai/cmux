#!/usr/bin/env bash
# measure_out_dir never hands a measure script an empty output folder: with no OUT it falls back to a new temp folder
# and says so; with an unusable OUT it fails. No measure script takes OUT through ${1:?} inside a $(...), which
# without set -e left out empty and sent every result to / (swift-rebuild-delta.sh, 2026-12-08).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
cd "$here"
# shellcheck source=scripts/measure/out-dir.sh
source scripts/measure/out-dir.sh

got="$(measure_out_dir t.sh "$tmp/a/b")"
[[ "$got" == "$(cd "$tmp/a/b" && pwd)" ]] || fail "OUT given: got '$got'"

got="$(TMPDIR="$tmp" measure_out_dir t.sh "" 2>"$tmp/err")"
[[ -n "$got" && -d "$got" && "$got" != / ]] || fail "no OUT: got '$got'"
grep -q 'no OUT argument' "$tmp/err" || fail "no OUT: no message: $(cat "$tmp/err")"

touch "$tmp/file"
status=0
measure_out_dir t.sh "$tmp/file/x" >/dev/null 2>"$tmp/err2" || status=$?
[[ "$status" == 2 ]] || fail "unusable OUT: status $status, want 2"
grep -q 'cannot use OUT' "$tmp/err2" || fail "unusable OUT: no message"

bare="$(grep -nE '\$\([^)]*\$\{1:\?' scripts/measure/*.sh | grep -v '^scripts/measure/out-dir.sh:' || true)"
[[ -z "$bare" ]] || fail "OUT taken through \${1:?} inside \$(...), empty without set -e: $bare"
echo PASS
