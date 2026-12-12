#!/usr/bin/env bash
# cargo-test-macos.sh refuses a bad argument before it builds anything.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
s="$here/scripts/measure/cargo-test-macos.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }
st=0; bash "$s" >/dev/null 2>&1 || st=$?; [[ $st == 2 ]] || fail "no package: status $st, want 2"
st=0; bash "$s" package=x ref=abc >/dev/null 2>&1 || st=$?; [[ $st == 2 ]] || fail "short ref: status $st, want 2"
st=0; bash "$s" bogus=1 >/dev/null 2>&1 || st=$?; [[ $st == 2 ]] || fail "unknown arg: status $st, want 2"
echo PASS
