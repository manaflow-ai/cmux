#!/usr/bin/env bash
# scripts/ci/prune-cmux-scheme-derived-data.sh: the cmux scheme's DerivedData is bounded per host.
# Five runners' folders: own (old), one being written now, three idle of different ages. Only the newest idle
# one is kept beside own and the active one.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
root="$TMP/cmux-scheme"
for r in own active idle-new idle-mid idle-old; do mkdir -p "$root/$r/Build"; echo x > "$root/$r/Build/f"; done
old() { touch -t "$2" "$root/$1/Build/f" "$root/$1/Build" "$root/$1"; }
old own 202001010000
old idle-new 202301010000
old idle-mid 202201010000
old idle-old 202101010000
# "active" keeps today's mtimes: a build writing it now
out=$(bash "$ROOT/scripts/ci/prune-cmux-scheme-derived-data.sh" "$root" "$root/own")
[[ -d "$root/own" ]] || fail "own runner's DerivedData removed"
[[ -d "$root/active" ]] || fail "a DerivedData a build is writing was removed"
[[ -d "$root/idle-new" ]] || fail "the newest idle DerivedData was removed"
[[ ! -e "$root/idle-mid" ]] || fail "idle-mid kept: the cache grows one copy per runner"
[[ ! -e "$root/idle-old" ]] || fail "idle-old kept: the cache grows one copy per runner"
[[ $(printf '%s\n' "$out" | grep -c removed) == 2 ]] || fail "expected two removal lines, got: $out"
# a missing root is not an error
bash "$ROOT/scripts/ci/prune-cmux-scheme-derived-data.sh" "$TMP/none" "$TMP/none/own" || fail "missing root failed"
echo "ok: prune-cmux-scheme-derived-data (5 cases)"
