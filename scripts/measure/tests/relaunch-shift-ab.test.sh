#!/usr/bin/env bash
# relaunch-shift-ab.sh: its plan refuses an unknown argument, a missing --merge and a bad branch name, and keeps the
# bench's arguments for both arms; its after arm is the before commit with each branch merged in (a branch already in
# it merges as a no-op) and the harness checkout's files copied over it, and its before arm has no branch. A stand-in
# repo, no app build.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../cmux-next/tests/lib/git-fixture.sh"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
git_fixture_trap_exit 'rm -rf "$tmp"'
fail() { echo "relaunch-shift-ab: $*" >&2; exit 1; }

# shellcheck source=scripts/measure/relaunch-shift-ab.sh
source "$here/relaunch-shift-ab.sh"
plan="$(ab_plan --merge=lane/a,lane/b --rounds=3 --frames)" || fail "a good plan was refused"
grep -qx "merge=lane/a lane/b" < <(printf '%s\n' "$plan") || fail "merge list: $plan"
grep -qx "bench=--rounds=3 --frames" < <(printf '%s\n' "$plan") || fail "bench args: $plan"
grep -qx "before=" < <(printf '%s\n' "$plan") || fail "before default: $plan"
grep -qx "before=abc123" < <(printf '%s\n' "$(ab_plan --before=abc123 --merge=x)") || fail "--before not kept"
if ab_plan --rounds=3 2>/dev/null; then fail "no --merge was accepted"; fi
if ab_plan --merge=x --bogus 2>/dev/null; then fail "an unknown argument was accepted"; fi
if ab_plan '--merge=a;rm' 2>/dev/null; then fail "a bad branch name was accepted"; fi

repo="$tmp/repo"
mkdir -p "$repo/scripts/measure" "$repo/scripts/cmux-next"
git_fixture_init "$repo"
git -C "$repo" config user.email t@example.com
git -C "$repo" config user.name t
echo old >"$repo/scripts/measure/relaunch-shift.sh"
echo base >"$repo/app.txt"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
base="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" checkout -q -b side
echo a >"$repo/a.txt"
git -C "$repo" add -A
git -C "$repo" commit -q -m a
git -C "$repo" update-ref refs/ab/lane/a HEAD
git -C "$repo" checkout -q --detach "$base"
git -C "$repo" update-ref refs/ab/lane/merged "$base"  # already in before: a no-op merge
echo new >"$repo/scripts/measure/relaunch-shift.sh"   # the harness checkout's copy differs from the commit's
echo rj >"$repo/scripts/cmux-next/rj_new.py"

after="$(ab_make_tree "$repo" "$tmp/after" "$base" lane/a lane/merged)" || fail "after tree not made"
[[ -f "$after/a.txt" ]] || fail "lane/a was not merged into the after arm"
[[ "$(cat "$after/app.txt")" == base ]] || fail "after arm lost the before commit"
[[ "$(cat "$after/scripts/measure/relaunch-shift.sh")" == new ]] || fail "the harness was not copied over the after arm"
[[ -f "$after/scripts/cmux-next/rj_new.py" ]] || fail "the rj_ modules were not copied"
before="$(ab_make_tree "$repo" "$tmp/before" "$base")" || fail "before tree not made"
[[ ! -f "$before/a.txt" ]] || fail "the before arm has the after branch"
[[ "$(cat "$before/scripts/measure/relaunch-shift.sh")" == new ]] || fail "the harness was not copied over the before arm"

# A branch that conflicts fails the after arm instead of measuring a half-merged tree.
git -C "$repo" checkout -q -b clash "$base"
echo clash >"$repo/app.txt"
git -C "$repo" commit -q -am clash
git -C "$repo" update-ref refs/ab/lane/clash HEAD
git -C "$repo" checkout -q --detach "$base"
git -C "$repo" checkout -q -b other "$base"
echo other >"$repo/app.txt"
git -C "$repo" commit -q -am other
git -C "$repo" update-ref refs/ab/lane/other HEAD
git -C "$repo" checkout -q --detach "$base"
if ab_make_tree "$repo" "$tmp/conflict" "$base" lane/clash lane/other >/dev/null 2>&1; then fail "a conflicting merge was measured"; fi
# A long fetch keeps the step log alive: the heartbeat prints while the command runs, and the command's status returns.
beats="$(AB_HEARTBEAT_S=1 ab_heartbeat "slow" bash -c 'sleep 2.5; exit 3' 2>&1)" && fail "heartbeat lost the command's status"
grep -q "slow: still running" < <(printf '%s\n' "$beats") || fail "no heartbeat while the command ran: $beats"
AB_HEARTBEAT_S=1 ab_heartbeat "fast" true || fail "heartbeat failed a passing command"
# Ending the heartbeat never runs the caller's EXIT trap: with a TERM right after the start it did in about 1 of 17.
for ((i = 0; i < 200; i++)); do
  ab_heartbeat "fast" true
  [[ -d "$tmp" ]] || fail "the heartbeat's end removed the caller's folder (try $((i + 1)))"
done

# The branch fetches are bounded to a window before BEFORE's commit date (a shallow fleet source fetched whole history).
since="$(cd "$repo" && AB_SINCE_DAYS=7 ab_since "$base")" || fail "ab_since failed"
[[ "$since" == "@$(( $(git -C "$repo" log -1 --format=%ct "$base") - 7 * 86400 ))" ]] || fail "ab_since: $since"
if (cd "$repo" && ab_since 0000000000000000000000000000000000000000) >/dev/null 2>&1; then fail "ab_since accepted a missing commit"; fi
echo "relaunch-shift-ab: ok"
