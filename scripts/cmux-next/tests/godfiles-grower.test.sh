#!/usr/bin/env bash
# check-no-godfiles.sh's "grown past it by" names the oldest commit of the run of
# commits, newest first, in which a Rust file is over its limit. The history comes
# from one git log for every file and the blob counts from one git cat-file stream,
# so this pins the counts (wc -l and grep -c semantics, a last line without a newline,
# fn lines) and the walk (merges, files touched together) against a fixture repo.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/git-fixture.sh"
ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/cmux-godfiles-grower.XXXXXX")"
git_fixture_trap_exit 'rm -rf "$tmp"'
fail() { echo "FAIL: $*" >&2; exit 1; }

repo="$tmp/repo"; src="$repo/cmux-tui/crates/fixture/src"
mkdir -p "$repo/Packages/macOS/CmuxNext" "$src"
git -C "$repo" init -q -b main
git -C "$repo" config user.email test@example.invalid
git -C "$repo" config user.name test
lines() { local i; for (( i = 0; i < $1; i++ )); do echo "// $i"; done; }
fns() { local i; for (( i = 0; i < $1; i++ )); do echo "pub(crate) async fn f$i() {}"; done; }
commit() { git -C "$repo" add -A; git -C "$repo" commit -qm "$1"; }
touch "$repo/Packages/macOS/CmuxNext/.keep"

# a.rs: under, over (c-a1), more over (c-a2): c-a1 grew it.
lines 900 > "$src/a.rs"; commit base
lines 1100 > "$src/a.rs"; lines 10 > "$src/b.rs"; commit c-a1
lines 1150 > "$src/a.rs"; commit c-a2
# b.rs: 1000 lines plus one with no newline: wc -l says 1000, under; then 61 fns (c-b1).
{ lines 1000; printf 'tail'; } > "$src/b.rs"; commit c-b0
{ fns 61; printf 'tail'; } > "$src/b.rs"; commit c-b1
# c.rs grows on a side branch (c-c1) merged into main.
git -C "$repo" checkout -q -b side
lines 1300 > "$src/c.rs"; commit c-c1
git -C "$repo" checkout -q main
echo x > "$repo/other.txt"; commit c-main
git -C "$repo" merge -q --no-ff -m merge-side side

GODFILES_WARN_SLACK=0 bash "$ROOT_DIR/scripts/cmux-next/check-no-godfiles.sh" --only rust "$repo/Packages/macOS/CmuxNext" > "$tmp/out" 2>&1 && fail "the fixture's files must fail"
want() { grep -q "$1.rs has .*grown past it by: [0-9a-f]* test [0-9-]*: $2\]" "$tmp/out" || { cat "$tmp/out"; fail "$1.rs must be grown past it by $2"; }; }
want a c-a1
want b c-b1
want c c-c1
grep -q 'b.rs has 61 lines, 61 fns' "$tmp/out" || { cat "$tmp/out"; fail "a last line without a newline is not a line"; }
GODFILES_NO_BLAME=1 GODFILES_WARN_SLACK=0 bash "$ROOT_DIR/scripts/cmux-next/check-no-godfiles.sh" --only rust "$repo/Packages/macOS/CmuxNext" > "$tmp/out" 2>&1 || true
grep -q 'grown past it by' "$tmp/out" && fail "GODFILES_NO_BLAME=1 must skip the attribution"

# A blobless clone gets the old blobs the walk reads in one fetch per file, not one
# lazy fetch (one pack) per blob: 1277 packs/h in one lane VM's cmux mirror.
for n in 1 2 3 4 5 6; do lines $(( 1150 + n )) > "$src/a.rs"; commit "c-a$(( n + 2 ))"; done
GODFILES_WARN_SLACK=0 bash "$ROOT_DIR/scripts/cmux-next/check-no-godfiles.sh" --only rust "$repo/Packages/macOS/CmuxNext" > "$tmp/full" 2>&1 || true
git -C "$repo" config uploadpack.allowFilter true
git -C "$repo" config uploadpack.allowAnySHA1InWant true
git clone -q --filter=blob:none "file://$repo" "$tmp/blobless"
packs() { find "$tmp/blobless/.git/objects/pack" -name '*.pack' | wc -l; }
before="$(packs)"
GODFILES_WARN_SLACK=0 bash "$ROOT_DIR/scripts/cmux-next/check-no-godfiles.sh" --only rust "$tmp/blobless/Packages/macOS/CmuxNext" > "$tmp/blobless.out" 2>&1 || true
after="$(packs)"; echo "blobless packs written: $(( after - before ))"
diff <(sed "s#$tmp/blobless#R#g" "$tmp/blobless.out") <(sed "s#$repo#R#g" "$tmp/full") > /dev/null ||
  { diff <(sed "s#$tmp/blobless#R#g" "$tmp/blobless.out") <(sed "s#$repo#R#g" "$tmp/full") || true; fail "a blobless clone must report what a full one does"; }
(( after - before <= 3 )) || fail "a blobless clone wrote $(( after - before )) packs for 3 files' history (one fetch per file: at most 3)"

# The script never feeds a here-string or here-document to itself. bash 5.1+ writes one into
# a pipe that the same process reads only after the write ends; under memory pressure macOS
# gives a new pipe a 512-byte buffer that does not grow while it holds data, so a longer
# document blocks forever. On 2026-12-02 safe-push and gate-run god-file steps hung 22 min to
# 3.1 h in `done <<<"$files"` (8 --file paths, 554 bytes; the stuck pipe held exactly 512),
# and this test hung twice the same way on the laptop. The kernel state cannot be forced, so
# the cause is pinned (no `<<` outside comments), then the rewritten paths run: a --file list
# over 512 bytes, --base, FAIL and a base NOTE.
script="$ROOT_DIR/scripts/cmux-next/check-no-godfiles.sh"
if hits="$(grep -nE '<<' "$script" | grep -vE '^[0-9]+:[[:space:]]*#')"; then
  printf '%s\n' "$hits" >&2
  fail "check-no-godfiles.sh feeds a here-string or here-document to itself (a pipe that can block forever on macOS); use printf ... | cmd or < <(printf ...)"
fi
# Physical path: the script names a Swift file by its path under the package root it was given,
# and git resolves symlinks (/tmp -> /private/tmp), so a symlinked root would rename every file.
srepo="$(cd "$tmp" && pwd -P)/swift"; spkg="$srepo/Packages/macOS/CmuxNext"; smod="$spkg/Sources/Fixture"
mkdir -p "$smod" "$srepo/scripts/cmux-next"
cp "$script" "$srepo/scripts/cmux-next/check-no-godfiles.sh"
: > "$srepo/scripts/cmux-next/godfile-baseline.tsv"
git -C "$srepo" init -q -b main
git -C "$srepo" config user.email test@example.invalid
git -C "$srepo" config user.name test
lines 450 > "$smod/Old.swift"; lines 10 > "$smod/New.swift"
git -C "$srepo" add -A; git -C "$srepo" commit -qm base
sbase="$(git -C "$srepo" rev-parse HEAD)"
lines 420 > "$smod/New.swift"; git -C "$srepo" add -A; git -C "$srepo" commit -qm grow
sargs=()
for (( i = 0; i < 40; i++ )); do sargs+=(--file "Packages/macOS/CmuxNext/Sources/Fixture/Absent$i.swift"); done
sargs+=(--file Packages/macOS/CmuxNext/Sources/Fixture/Old.swift --file Packages/macOS/CmuxNext/Sources/Fixture/New.swift)
rc=0
GODFILES_WARN_SLACK=0 bash "$srepo/scripts/cmux-next/check-no-godfiles.sh" --only swift --base "$sbase" "${sargs[@]}" "$spkg" > "$tmp/swift.out" 2>&1 || rc=$?
[[ "$rc" == 1 ]] || { cat "$tmp/swift.out"; fail "a Swift file grown past its limit must fail (exit $rc)"; }
grep -q 'god file: Sources/Fixture/New.swift has 420 lines (limit 400)' "$tmp/swift.out" || { cat "$tmp/swift.out"; fail "New.swift must be named"; }
grep -q 'Sources/Fixture/Old.swift has 450 lines (limit 400), over budget on the base too' "$tmp/swift.out" || { cat "$tmp/swift.out"; fail "Old.swift must be a base note"; }
grep -q 'god file: .*Old.swift' "$tmp/swift.out" && { cat "$tmp/swift.out"; fail "Old.swift did not grow and must not fail"; }

# Regression 1: relative package root with --file Swift test file (>600 lines must fail)
# and Swift source file (must not double-count across swift_files + type_dirs).
mkdir -p "$spkg/Tests/FixtureTests"
lines 620 > "$spkg/Tests/FixtureTests/BigTests.swift"
git -C "$srepo" add -A; git -C "$srepo" commit -qm "add big swift test"
rc=0
(cd "$srepo" && GODFILES_WARN_SLACK=0 bash scripts/cmux-next/check-no-godfiles.sh --only swift --file Packages/macOS/CmuxNext/Tests/FixtureTests/BigTests.swift Packages/macOS/CmuxNext) > "$tmp/rel.out" 2>&1 || rc=$?
[[ "$rc" == 1 ]] || { cat "$tmp/rel.out"; fail "relative package root + --file Swift test over 600 lines must fail (exit $rc)"; }
grep -q 'god file: Tests/FixtureTests/BigTests.swift has 620 lines (limit 600)' "$tmp/rel.out" || { cat "$tmp/rel.out"; fail "BigTests.swift must be reported with relative root"; }

# Regression 2: package root == repo root (pkg == "") with --file Swift test & source files + --base archive path.
rrepo="$(cd "$tmp" && pwd -P)/rootpkg"
mkdir -p "$rrepo/Sources/RootMod" "$rrepo/Tests/RootTests" "$rrepo/scripts/cmux-next"
cp "$script" "$rrepo/scripts/cmux-next/check-no-godfiles.sh"
: > "$rrepo/scripts/cmux-next/godfile-baseline.tsv"
git -C "$rrepo" init -q -b main
git -C "$rrepo" config user.email test@example.invalid
git -C "$rrepo" config user.name test
lines 500 > "$rrepo/Tests/RootTests/OkTests.swift"
lines 10 > "$rrepo/Tests/RootTests/GrownTests.swift"
git -C "$rrepo" add -A; git -C "$rrepo" commit -qm base
rbase="$(git -C "$rrepo" rev-parse HEAD)"
lines 620 > "$rrepo/Tests/RootTests/GrownTests.swift"
git -C "$rrepo" add -A; git -C "$rrepo" commit -qm grow-test
rc=0
GODFILES_WARN_SLACK=0 bash "$rrepo/scripts/cmux-next/check-no-godfiles.sh" --only swift --base "$rbase" \
  --file Tests/RootTests/OkTests.swift --file Tests/RootTests/GrownTests.swift "$rrepo" > "$tmp/rootpkg.out" 2>&1 || rc=$?
[[ "$rc" == 1 ]] || { cat "$tmp/rootpkg.out"; fail "pkg == empty + --file Swift test over 600 lines must fail (exit $rc)"; }
grep -q 'god file: Tests/RootTests/GrownTests.swift has 620 lines (limit 600)' "$tmp/rootpkg.out" || { cat "$tmp/rootpkg.out"; fail "GrownTests.swift must fail when pkg is empty"; }
grep -q 'OkTests.swift' "$tmp/rootpkg.out" && { cat "$tmp/rootpkg.out"; fail "OkTests.swift (500 lines) must get the 600-line test limit when pkg is empty"; }

# Regression 3: trailing slash on package root (e.g. Packages/macOS/CmuxNext/) must not
# leave a leading slash on $rel or silently skip swift-type checks.
tmod="$spkg/Sources/TrailMod"
mkdir -p "$tmod"
{ echo "struct TrailGiant {"; lines 350; echo "}"; } > "$tmod/TrailGiantA.swift"
{ echo "extension TrailGiant {"; lines 350; echo "}"; } > "$tmod/TrailGiantB.swift"
{ echo "extension TrailGiant {"; lines 350; echo "}"; } > "$tmod/TrailGiantC.swift"
git -C "$srepo" add -A; git -C "$srepo" commit -qm "add trailing-slash swift-type fixture"
rc=0
(cd "$srepo" && GODFILES_WARN_SLACK=0 bash scripts/cmux-next/check-no-godfiles.sh --only swift Packages/macOS/CmuxNext/) > "$tmp/trail.out" 2>&1 || rc=$?
[[ "$rc" == 1 ]] || { cat "$tmp/trail.out"; fail "trailing-slash root must fail on oversized swift-type (exit $rc)"; }
grep -q "god type: type TrailMod/TrailGiant spans " "$tmp/trail.out" || { cat "$tmp/trail.out"; fail "TrailMod/TrailGiant must be reported with trailing-slash root"; }

echo "godfiles grower: ok"
