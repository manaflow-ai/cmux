#!/usr/bin/env bash
# Fail a pull request only on a red its own change adds: new_red_only.sh NAME -- CMD [ARG...]
#
# Runs CMD in the merge commit's tree (the working directory). When it fails, runs the same CMD again in a
# worktree of the merge commit's first parent (the base), with the base's own copy of every script it calls. Red
# on the base too: the red is the base's, already fixed forward there (the base tier runs these checks on every
# feat-cmux-next tip), so this warns and passes. Green on the base: the change made it red, and this fails.
# A base that cannot be checked out (no HEAD^1, a shallow clone without it) fails as the change's red.
#
# Why: the cmux-next.yml `checks` job runs these guards only on feat-cmux-next tips, so a pull request that broke
# one merged green and the tip went red (base tier run 46080642938, 2026-11-27: 9 red checks, each from a change
# whose own run never ran the guard). ci/steps.toml runs them on the pull request through this wrapper.
set -uo pipefail
name="${1:?usage: new_red_only.sh NAME -- CMD [ARG...]}"
shift
[[ "${1:-}" == "--" ]] && shift
(( $# > 0 )) || { echo "usage: new_red_only.sh NAME -- CMD [ARG...]" >&2; exit 2; }

# NEW_RED_ONLY_LINES (an extended regex, optional): the output lines that name one red each. A base red on the same
# check no longer excuses the change whole: the change fails when its output has a matching line (read up to its
# second colon, so a count changing is not a new line) the base's output lacks. Why: the base had 3 to 6 UI text
# budget reds at the parent of each of five PRs that each added one more (c7374503966e, 2ec030cb2a94, a20c15dcae36,
# 9c65bc3ae7fe, 458bd5974a65); the whole-check exit read "red on the base too" and passed all five.
out="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/new-red-only-out.XXXXXX")"
trap 'rm -f "$out" "${base_out:-}"' EXIT
"$@" 2>&1 | tee "$out"
rc=${PIPESTATUS[0]}
(( rc == 0 )) && exit 0

base="$(git rev-parse -q --verify 'HEAD^1^{commit}' 2>/dev/null || true)"
if [[ -z "$base" ]]; then
  echo "::error title=$name::red (exit $rc), and no base commit (HEAD^1) to tell whether the base is red too"
  exit "$rc"
fi
tree="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/new-red-only.XXXXXX")"
cleanup() { git worktree remove --force "$tree" >/dev/null 2>&1 || true; rm -f "$out" "${base_out:-}"; }
trap cleanup EXIT
if ! git worktree add --detach "$tree" "$base" >/dev/null 2>&1; then
  echo "::error title=$name::red (exit $rc); the base $base could not be checked out to compare"
  exit "$rc"
fi
echo "--- $name is red here (exit $rc); the same check on the base ${base:0:12}:"
# The base run reads what the head run read: a changed-files guard (tests/guard_delta.py) takes its paths from the
# base's diff to this head, so a change to a rule file scans the whole tree on both sides. Without it the base run
# saw no diff, scanned nothing and passed, and every red the base had read as this change's own.
head="$(git rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null || true)"
base_out="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/new-red-only-base.XXXXXX")"
( cd "$tree" && CMUX_GUARDS_HEAD_SHA="$head" "$@" ) 2>&1 | tee "$base_out"
base_rc=${PIPESTATUS[0]}
if (( base_rc != 0 )) && [[ -n "${NEW_RED_ONLY_LINES:-}" ]]; then
  reds() { grep -E -- "$NEW_RED_ONLY_LINES" "$1" | cut -d: -f1,2 | sort -u; }
  added="$(comm -23 <(reds "$out") <(reds "$base_out"))"
  if [[ -n "$added" ]]; then
    echo "::error title=$name::the base ${base:0:12} is red on this check, and this change adds reds the base lacks:"
    echo "$added"
    exit "$rc"
  fi
fi
if (( base_rc != 0 )); then
  echo "::warning title=$name (red on the base too)::the base ${base:0:12} is red on this check already (exit $base_rc); its fix lands on feat-cmux-next, not in this pull request. Compare the two outputs above for a red this change adds."
  exit 0
fi
echo "::error title=$name::this change turns the check red: the base ${base:0:12} passes it, the merge fails (exit $rc); see the first output above"
exit "$rc"
