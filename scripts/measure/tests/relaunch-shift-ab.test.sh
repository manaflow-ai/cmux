#!/usr/bin/env bash
# relaunch-shift-ab.sh: its plan refuses an unknown argument, a plan with no change and malformed items, and keeps the
# bench's arguments for both arms; a --change patch is the commit's own diff (from a shallow fetch: commit and parent);
# the after arm is the before commit with each patch applied in order, the harness checkout's files copied over it;
# the before arm has none; a patch that does not apply fails the arm. A stand-in repo, no app build, no network.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../cmux-next/tests/lib/git-fixture.sh"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
git_fixture_trap_exit 'rm -rf "$tmp"'
fail() { echo "relaunch-shift-ab: $*" >&2; exit 1; }

# shellcheck source=scripts/measure/relaunch-shift-ab.sh
source "$here/relaunch-shift-ab.sh"
sha_a=0123456789abcdef0123456789abcdef01234567
plan="$(ab_plan --before=abc1234 --change=$sha_a --pr=66862 --rounds=3 --frames)" || fail "a good plan was refused"
grep -qx "changes=change:$sha_a pr:66862" <<<"$plan" || fail "change list: $plan"
grep -qx "bench=--rounds=3 --frames" <<<"$plan" || fail "bench args: $plan"
grep -qx "before=abc1234" <<<"$plan" || fail "before: $plan"
if ab_plan --rounds=3 2>/dev/null; then fail "a plan with no change was accepted"; fi
if ab_plan --pr=1 --bogus 2>/dev/null; then fail "an unknown argument was accepted"; fi
if ab_plan '--change=abc;rm' 2>/dev/null; then fail "a bad commit was accepted"; fi
if ab_plan --pr=12a 2>/dev/null; then fail "a bad pull request was accepted"; fi
if ab_plan --pr=1 '--before=main;x' 2>/dev/null; then fail "a bad --before was accepted"; fi
if ab_plan --merge=lane/x 2>/dev/null; then fail "the removed --merge was accepted"; fi

repo="$tmp/repo"
mkdir -p "$repo/scripts/measure" "$repo/scripts/cmux-next"
git_fixture_init "$repo"
git -C "$repo" config user.email t@example.com
git -C "$repo" config user.name t
cp "$here/fetch-commit.sh" "$repo/scripts/measure/fetch-commit.sh"
echo old >"$repo/scripts/measure/relaunch-shift.sh"
printf 'one\ntwo\n' >"$repo/app.txt"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
base="$(git -C "$repo" rev-parse HEAD)"
printf 'one\ntwo\nthree\n' >"$repo/app.txt"
git -C "$repo" commit -q -am fix
fix="$(git -C "$repo" rev-parse HEAD)"
echo later >"$repo/later.txt"
git -C "$repo" add -A
git -C "$repo" commit -q -m later
echo new >"$repo/scripts/measure/relaunch-shift.sh"   # the harness checkout's copy differs from the commit's
echo rj >"$repo/scripts/cmux-next/rj_new.py"

ab_patch "$repo" "change:$fix" "$tmp/fix.diff" 2>/dev/null || fail "a change's patch was not made"
grep -q '^+three$' "$tmp/fix.diff" || fail "the change's patch is not its own diff"
if grep -q later "$tmp/fix.diff"; then fail "the change's patch carries a later commit"; fi
printf 'diff --git a/pr.txt b/pr.txt\nnew file mode 100644\n--- /dev/null\n+++ b/pr.txt\n@@ -0,0 +1 @@\n+pr\n' >"$tmp/pr.diff"

after="$(ab_make_tree "$repo" "$tmp/after" "$base" "$tmp/fix.diff" "$tmp/pr.diff" 2>/dev/null)" || fail "after tree not made"
[[ "$(tail -n 1 "$after/app.txt")" == three ]] || fail "the change was not applied to the after arm"
[[ -f "$after/pr.txt" ]] || fail "the pull request's diff was not applied after it"
[[ ! -f "$after/later.txt" ]] || fail "the after arm took a commit that is not one of its changes"
[[ "$(cat "$after/scripts/measure/relaunch-shift.sh")" == new ]] || fail "the harness was not copied over the after arm"
[[ -f "$after/scripts/cmux-next/rj_new.py" ]] || fail "the rj_ modules were not copied"
before="$(ab_make_tree "$repo" "$tmp/before" "$base" 2>/dev/null)" || fail "before tree not made"
[[ "$(tail -n 1 "$before/app.txt")" == two ]] || fail "the before arm has the change"
[[ "$(cat "$before/scripts/measure/relaunch-shift.sh")" == new ]] || fail "the harness was not copied over the before arm"

# A patch that does not apply fails the after arm instead of measuring a partial tree.
printf 'diff --git a/app.txt b/app.txt\n--- a/app.txt\n+++ b/app.txt\n@@ -1,2 +1,2 @@\n-nope\n+x\n two\n' >"$tmp/bad.diff"
if ab_make_tree "$repo" "$tmp/bad" "$base" "$tmp/bad.diff" >/dev/null 2>&1; then fail "a patch that does not apply was measured"; fi
echo "relaunch-shift-ab: ok"
