#!/usr/bin/env bash
# The compile gate's staging push (base-autofix-compile-gate.sh): GitHub refused every new
# autofix-compile/* branch with "workflow ... due to timeout" (runs 46113326457 and 46141599379,
# 2026-11-28), so the gate stages at refs/autofix-compile/<sha12> first, falls back to the branch, and
# tries both again when the remote refuses. The remote is a local bare repo whose pre-receive hook refuses
# the first N pushes, and every push to a ref matching $REFUSE_REF (a regex); gh is a stub that answers the
# dispatch and reports fleet/compile-check success.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/git-fixture.sh"  # turns off git's background maintenance in temp repos
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../base-autofix-compile-gate.sh"
tmp="$(mktemp -d)"
git_fixture_trap_exit 'rm -rf "$tmp"'
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$1" in api) echo success ;; esac
STUB
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" GITHUB_REPOSITORY=o/r COMPILE_GATE_TOKEN=t
export CMUX_BASE_AUTOFIX_COMPILE_PUSH_DELAY=0 CMUX_BASE_AUTOFIX_COMPILE_POLL=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
unset CMUX_BASE_AUTOFIX_COMPILE_PUSH_ATTEMPTS

git_fixture_init --bare "$tmp/remote.git"
cat > "$tmp/remote.git/hooks/pre-receive" <<'HOOK'
#!/usr/bin/env bash
while read -r _ _ ref; do
  if [[ -n "${REFUSE_REF:-}" && "$ref" =~ $REFUSE_REF ]]; then
    echo "Unable to determine if workflow can be created or updated due to timeout ($ref)" >&2
    exit 1
  fi
done
n=$(( $(cat "$REFUSALS_LEFT") ))
if (( n > 0 )); then
  echo $((n - 1)) > "$REFUSALS_LEFT"
  echo "Unable to determine if workflow can be created or updated due to timeout" >&2
  exit 1
fi
HOOK
chmod +x "$tmp/remote.git/hooks/pre-receive"
git_fixture_init "$tmp/work"
cd "$tmp/work"
git commit -q --allow-empty -m candidate
sha="$(git rev-parse HEAD)"
export REFUSALS_LEFT="$tmp/refusals"

staged() { git -C "$tmp/remote.git" for-each-ref --format='%(refname)' | grep autofix-compile || true; }

# GitHub's case: every branch push refused. The non-branch ref lands first time, and the gate removes it.
echo 0 > "$REFUSALS_LEFT"
out="$(REFUSE_REF='^refs/heads/' "$script" "$tmp/remote.git" "$sha" 2>&1)" || fail "a refused branch should not cost the verdict: $out"
grep -q "staged ${sha:0:12} at refs/autofix-compile/${sha:0:12}" < <(printf '%s\n' "$out") || fail "not staged at the non-branch ref: $out"
grep -q "compiled" < <(printf '%s\n' "$out") || fail "no verdict: $out"
grep -q refused < <(printf '%s\n' "$out") && fail "the first push should land: $out"
[[ -z "$(staged)" ]] || fail "the staging ref was left behind: $(staged)"

# A remote that refuses other refs: the branch is the fallback.
out="$(REFUSE_REF='^refs/autofix-compile/' "$script" "$tmp/remote.git" "$sha" 2>&1)" || fail "the branch fallback should give a verdict: $out"
grep -q "staged ${sha:0:12} at refs/heads/autofix-compile/${sha:0:12}" < <(printf '%s\n' "$out") || fail "not staged at the branch: $out"
grep -q "compiled" < <(printf '%s\n' "$out") || fail "no verdict after the fallback: $out"
[[ -z "$(staged)" ]] || fail "the staging branch was left behind: $(staged)"

# Two one-off refusals (both refs in round 1): round 2 lands and the gate reaches a verdict.
echo 2 > "$REFUSALS_LEFT"
out="$("$script" "$tmp/remote.git" "$sha" 2>&1)" || fail "one-off refusals should still give a verdict: $out"
grep -q 'refused (attempt 1 of 3)' < <(printf '%s\n' "$out") || fail "the retry was not reported: $out"
grep -q "staged ${sha:0:12} at refs/autofix-compile/" < <(printf '%s\n' "$out") || fail "round 2 should land the first ref: $out"
grep -q "compiled" < <(printf '%s\n' "$out") || fail "no verdict after the retry: $out"

# Refused on every attempt: no verdict (exit 2) after 3 rounds of both refs.
echo 9 > "$REFUSALS_LEFT"
set +e; out="$("$script" "$tmp/remote.git" "$sha" 2>&1)"; rc=$?; set -e
[[ "$rc" == 2 ]] || fail "always refused should exit 2, got $rc: $out"
grep -q '(3 attempts); no verdict' < <(printf '%s\n' "$out") || fail "missing the attempts count: $out"
[[ "$(cat "$REFUSALS_LEFT")" == 3 ]] || fail "expected exactly 6 push attempts, $(cat "$REFUSALS_LEFT") refusals left"

# GitHub's case from 2026-12-05: a new ref that brings a commit the remote lacks is refused, whatever its name
# (runs 47537462867, 47563267226, 47577107850). The gate makes the ref at the candidate's parent (already on the
# remote) and then moves it to the candidate, so no push both makes a ref and adds a commit. COMPILE_GATE_PUSH_TOKEN
# carries those pushes (a git wrapper records the credentials header each push is handed).
git init -q --bare "$tmp/remote2.git"
git push -q "$tmp/remote2.git" "$sha:refs/heads/base"  # the base tip, on the remote before the model hook
cat > "$tmp/remote2.git/hooks/pre-receive" <<'HOOK'
#!/usr/bin/env bash
while read -r old new ref; do
  if [[ "$old" =~ ^0+$ && ! "$new" =~ ^0+$ ]] && ! git merge-base --is-ancestor "$new" refs/heads/base 2>/dev/null; then
    echo "Unable to determine if workflow can be created or updated due to timeout ($ref)" >&2
    exit 1
  fi
done
HOOK
chmod +x "$tmp/remote2.git/hooks/pre-receive"
export SEEN_AUTH="$tmp/seen-auth"
: > "$SEEN_AUTH"
git commit -q --allow-empty -m repair
sha2="$(git rev-parse HEAD)"
: > "$SEEN_AUTH"
staged2() { git -C "$tmp/remote2.git" for-each-ref --format='%(refname)' | grep autofix-compile || true; }
mkdir -p "$tmp/gitwrap"
real_git="$(command -v git)"
cat > "$tmp/gitwrap/git" <<WRAP
#!/usr/bin/env bash
[[ "\$1" == push ]] && printf '%s\n' "\${GIT_CONFIG_VALUE_0:-none}" >> "$SEEN_AUTH"
exec "$real_git" "\$@"
WRAP
chmod +x "$tmp/gitwrap/git"
out="$(PATH="$tmp/gitwrap:$PATH" COMPILE_GATE_PUSH_TOKEN=bot "$script" "$tmp/remote2.git" "$sha2" 2>&1)" || fail "staging through the parent should give a verdict: $out"
grep -q "staged ${sha2:0:12} at refs/autofix-compile/${sha2:0:12}" < <(printf '%s\n' "$out") || fail "not staged at the non-branch ref: $out"
grep -q refused < <(printf '%s\n' "$out") && fail "the two-step staging should land the first time: $out"
[[ -z "$(staged2)" ]] || fail "the staging ref was left behind: $(staged2)"
bot_auth="AUTHORIZATION: basic $(printf 'x-access-token:%s' bot | base64 | tr -d '\n')"
[[ "$(sort -u "$SEEN_AUTH")" == "$bot_auth" ]] || fail "every staging push should carry COMPILE_GATE_PUSH_TOKEN: $(sort -u "$SEEN_AUTH")"

# The same candidate pushed in one step (what the gate did before) is refused on every attempt.
git -C "$tmp/remote2.git" update-ref -d "refs/autofix-compile/${sha2:0:12}" 2>/dev/null || true
if git push -q "$tmp/remote2.git" "$sha2:refs/autofix-compile/${sha2:0:12}" 2>/dev/null; then
  fail "the model remote should refuse a one-step push of a new commit to a new ref"
fi

# A refusal of the second step leaves no ref at the parent behind.
cat > "$tmp/remote2.git/hooks/pre-receive" <<'HOOK'
#!/usr/bin/env bash
while read -r old new ref; do
  [[ "$old" =~ ^0+$ || "$new" =~ ^0+$ ]] || { echo "refused the update of $ref" >&2; exit 1; }
done
HOOK
set +e; out="$("$script" "$tmp/remote2.git" "$sha2" 2>&1)"; rc=$?; set -e
[[ "$rc" == 2 ]] || fail "a refused second step on every attempt should exit 2, got $rc: $out"
[[ -z "$(staged2)" ]] || fail "a ref at the parent was left behind: $(staged2)"

echo "PASS base-autofix-compile-gate"
