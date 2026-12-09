#!/usr/bin/env bash
# The Testbox commits cmux-tui/target as one shared sticky disk, so the prune
# that runs before the commit must keep it bounded without removing the mount
# point itself: stale incremental dirs go first, then all incremental dirs,
# then whole profiles, oldest first.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
prune="$root/scripts/blacksmith-testbox-target-prune.sh"
test -x "$prune"
if ! find . -maxdepth 0 -printf '' >/dev/null 2>&1 || ! du --version >/dev/null 2>&1; then
  echo "SKIP: needs GNU find and du (the Testbox and CI run Linux)"
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
target="$work/target"
# Random bytes, not zeros: a runner whose filesystem compresses or stores zero
# blocks as holes (some hosted CI runners) reports a zero-filled file as ~0
# bytes to du, so the "over the bound" case was never over it.
# Bounds come from du itself, not from the bytes written: the nscloud runner
# (runs 47887866498, 47893715976) counted 200 KB of random data as 36 KB even
# after sync (compressed or deduplicated blocks), so a fixed 180000-byte bound
# was never crossed and the over-the-bound case never ran.
fill() { mkdir -p "$(dirname "$1")"; head -c "$2" /dev/urandom >"$1"; sync; }
log="$work/prune.log"
du_b() { du -sxB1 "$1" | cut -f1; }
fail() { echo "FAIL: $*" >&2; cat "$log" >&2 2>/dev/null || true; du -sxB1 "$target" >&2 2>/dev/null || true; exit 1; }

fill "$target/debug/deps/libdep.rlib" 100000
fill "$target/debug/incremental/fresh-abc/s-1/query.bin" 100000
fill "$target/debug/incremental/stale-def/s-1/query.bin" 100000
touch -d '10 days ago' "$target/debug/incremental/stale-def"
fill "$target/x86_64-pc-windows-gnu/debug/incremental/winstale-1/s/q.bin" 1000
touch -d '10 days ago' "$target/x86_64-pc-windows-gnu/debug/incremental/winstale-1"

# Under the bound: only stale incremental dirs go.
"$prune" "$target" 100000000 3 >>"$log"
[[ -d "$target/debug/incremental/fresh-abc" ]] || fail "a fresh incremental dir was removed"
[[ ! -e "$target/debug/incremental/stale-def" ]] || fail "a stale incremental dir survived"
[[ ! -e "$target/x86_64-pc-windows-gnu/debug/incremental/winstale-1" ]] || fail "a stale cross-target incremental dir survived"
[[ -f "$target/debug/deps/libdep.rlib" ]] || fail "dependency artifacts were removed"

# Over the bound: every incremental dir goes, dependency artifacts stay.
fresh_b="$(du_b "$target/debug/incremental/fresh-abc")"
total_b="$(du_b "$target")"
(( fresh_b > 0 )) || fail "du counts no blocks for a fresh incremental dir"
"$prune" "$target" "$(( total_b - fresh_b / 2 ))" 3 >>"$log"
[[ ! -e "$target/debug/incremental/fresh-abc" ]] || fail "incremental dirs survived over the bound"
[[ -f "$target/debug/deps/libdep.rlib" ]] || fail "dependency artifacts were removed before incremental dirs"

# Still over: the oldest top-level entry goes first; the dir itself stays.
fill "$target/release/big.bin" 300000
touch -d '5 days ago' "$target/release"
release_b="$(du_b "$target/release")"
total_b="$(du_b "$target")"
(( release_b > 0 )) || fail "du counts no blocks for the release profile"
"$prune" "$target" "$(( total_b - release_b / 2 ))" 3 >>"$log"
[[ ! -e "$target/release" ]] || fail "the oldest profile survived"
[[ -f "$target/debug/deps/libdep.rlib" ]] || fail "a newer profile was removed while an older one was enough"
"$prune" "$target" 1 3 >>"$log"
[[ -d "$target" ]] || fail "the target dir (a mount point) was removed"
# Filesystems such as tmpfs can leave empty profiles that use zero blocks.
remaining_artifact="$(find "$target" -mindepth 1 ! -type d -print -quit)"
[[ -z "$remaining_artifact" ]] || fail "a build artifact survived under a tiny bound: $remaining_artifact"

# An absent dir is not an error.
"$prune" "$work/absent" >/dev/null
echo "PASS: target prune keeps the warm disk bounded"
