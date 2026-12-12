#!/usr/bin/env bash
# base-autofix-propose.sh: a repair the branch will not take directly waits in one pull request; a newer repair
# replaces its head and reuses the open pull request; the same repair again changes nothing. Real git, stub gh.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../base-autofix-propose.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GITHUB_REPOSITORY=o/r

mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_STUB_LOG"
case "$1 $2" in
  "pr list") [[ -f "$GH_STUB_OPEN" ]] && cat "$GH_STUB_OPEN" || true ;;
  "pr create")
    if [[ -n "${GH_STUB_NO_LABEL:-}" && " $* " == *" --label "* ]]; then echo "could not add label" >&2; exit 1; fi
    echo 7 > "$GH_STUB_OPEN"; echo "https://github.com/o/r/pull/7" ;;
esac
STUB
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" GH_STUB_LOG="$tmp/gh.log" GH_STUB_OPEN="$tmp/open"

git init -q --bare "$tmp/remote.git"
git init -q "$tmp/w" && cd "$tmp/w"
git remote add origin "$tmp/remote.git"
echo a > f; git add f; git commit -q -m base; base="$(git rev-parse HEAD)"
git push -q origin HEAD:refs/heads/feat-cmux-next

repair() { echo "$1" > f; git commit -qam "chore(next): base autofix at x"; }
run() { bash "$script" "$tmp/remote.git" feat-cmux-next "$base"; }

# 1. No change: no branch, no pull request.
out="$(run)"; grep -q "changes nothing" < <(printf '%s\n' "$out") || fail "nothing: $out"
[[ -z "$(git ls-remote "$tmp/remote.git" refs/heads/base-autofix-repair)" ]] || fail "branch made for nothing"

# 2. A repair: pushed on top of the base, one pull request opened.
repair b; out="$(run)"
grep -qx "proposed=7" < <(printf '%s\n' "$out") || fail "pr: $out"
[[ "$(git ls-remote "$tmp/remote.git" refs/heads/base-autofix-repair | cut -f1)" == "$(git rev-parse HEAD)" ]] || fail "head not pushed"
[[ "$(git rev-parse HEAD^)" == "$base" ]] || fail "not on the base"
[[ "$(grep -c '^pr create' "$tmp/gh.log")" == 1 ]] || fail "created != 1"
# The land queue and reviewers see it as base autofix, and its text says it still needs a human review.
grep '^pr create' "$tmp/gh.log" | grep -q -- "--label base-autofix" || fail "not labelled base-autofix: $(cat "$tmp/gh.log")"
grep '^pr create' "$tmp/gh.log" | grep -q -- "--title base autofix: " || fail "title does not say base autofix: $(cat "$tmp/gh.log")"
grep -q "needs a human review" "$tmp/gh.log" || fail "the body does not say it needs a human review"

# 3. The same repair made again (new commit, same change): the head stays, no second pull request.
head1="$(git rev-parse HEAD)"; git reset -q --hard "$base"; repair b
out="$(run)"; grep -q "already waits" < <(printf '%s\n' "$out") || fail "same: $out"
[[ "$(git ls-remote "$tmp/remote.git" refs/heads/base-autofix-repair | cut -f1)" == "$head1" ]] || fail "head replaced for the same repair"

# 4. A different repair replaces the head and reuses the open pull request.
git reset -q --hard "$base"; repair c
out="$(run)"; grep -qx "proposed=7" < <(printf '%s\n' "$out") || fail "reuse: $out"
[[ "$(git ls-remote "$tmp/remote.git" refs/heads/base-autofix-repair | cut -f1)" == "$(git rev-parse HEAD)" ]] || fail "head not replaced"
[[ "$(grep -c '^pr create' "$tmp/gh.log")" == 1 ]] || fail "second pull request opened"
# The label goes on through the REST issues API (#80845), not `gh pr edit --add-label`.
grep -q '^api -X POST repos/[^ ]*/issues/7/labels -f labels\[\]=base-autofix' "$tmp/gh.log" \
  || fail "the reused pull request is not labelled: $(cat "$tmp/gh.log")"

# 5. The label cannot be set (missing label, no grant): the pull request still opens, unlabelled.
rm -f "$GH_STUB_OPEN"; : > "$GH_STUB_LOG"
git reset -q --hard "$base"; repair d
out="$(GH_STUB_NO_LABEL=1 run)"; grep -qx "proposed=7" < <(printf '%s\n' "$out") || fail "no label lost the pull request: $out"
[[ "$(grep -c '^pr create' "$tmp/gh.log")" == 2 ]] || fail "no retry without the label: $(cat "$tmp/gh.log")"

# 6. A new proposal branch is compared with main's workflow files, which the contents-only push App cannot pass
#    ("Unable to determine if workflow can be created or updated due to timeout; `workflows` scope may be
#    required", runs 48967888928 and 48970924789, 2026-12-12): the branch pushes take SOURCES_TOKEN (cmux-bot,
#    which holds workflows), as base-autofix-land.sh's sources branch does; TOKEN still serves when it is unset.
real_git="$(command -v git)"
cat > "$tmp/bin/git" <<STUB
#!/usr/bin/env bash
[[ "\$1" == push || "\$1" == ls-remote ]] && printf '%s %s\\n' "\$1" "\${GIT_CONFIG_VALUE_0:-none}" >> "$tmp/git-auth.log"
exec "$real_git" "\$@"
STUB
chmod +x "$tmp/bin/git"
auth_of() { printf 'AUTHORIZATION: basic %s' "$(printf 'x-access-token:%s' "$1" | base64 | tr -d '\n')"; }
git reset -q --hard "$base"; repair e; : > "$tmp/git-auth.log"
out="$(TOKEN=push-app SOURCES_TOKEN=cmux-bot PR_TOKEN=pr run)"; grep -qx "proposed=7" < <(printf '%s\n' "$out") || fail "sources token: $out"
grep -q '^push ' "$tmp/git-auth.log" || fail "no branch push seen"
if grep '^push ' "$tmp/git-auth.log" | grep -vqF "push $(auth_of cmux-bot)"; then
  fail "a proposal branch push did not carry SOURCES_TOKEN: $(cat "$tmp/git-auth.log")"
fi
git reset -q --hard "$base"; repair f; : > "$tmp/git-auth.log"
out="$(TOKEN=push-app PR_TOKEN=pr run)"; grep -qx "proposed=7" < <(printf '%s\n' "$out") || fail "push token: $out"
if grep '^push ' "$tmp/git-auth.log" | grep -vqF "push $(auth_of push-app)"; then
  fail "with no SOURCES_TOKEN the push did not carry TOKEN: $(cat "$tmp/git-auth.log")"
fi

# 7. The decision in the workflow: push=refused proposes instead of repairing nothing. The Linux repair jobs
#    still run into it; only the jobs that push straight to the branch (Mac exports, graph, pin) stay skipped.
workflow="$here/../../../.github/workflows/cmux-next-base-autofix.yml"
job_if() { awk -v j="  $1:" '$0 == j {f=1; next} f && /^  [a-z0-9-]+:$/ {exit} f && /\$\{\{/ {print; exit}' "$workflow"; }
for j in autofix webviews-fmt clippy-fix cargo-repairs; do
  c="$(job_if "$j")"; [[ -n "$c" ]] || fail "no if: for job $j"
  [[ "$c" != *"push != 'refused'"* ]] || fail "$j is still skipped when the push is refused"
done
for j in action-areas target-graph ghosttykit-checksum; do
  [[ "$(job_if "$j")" == *"push != 'refused'"* ]] || fail "$j pushes directly but runs when the push is refused"
done
# shellcheck disable=SC2016 # the workflow's own text
grep -qF 'if [[ "$PUSH_REFUSED" == refused ]]; then' "$workflow" || fail "the push step does not branch on push=refused"
grep -qF 'scripts/cmux-next/base-autofix-propose.sh "$remote" feat-cmux-next "$HEAD_SHA"' "$workflow" \
  || fail "a refused push does not propose the repair"
echo ok
