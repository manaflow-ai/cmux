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
  "pr create") echo 7 > "$GH_STUB_OPEN"; echo "https://github.com/o/r/pull/7" ;;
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
out="$(run)"; grep -q "changes nothing" <<<"$out" || fail "nothing: $out"
[[ -z "$(git ls-remote "$tmp/remote.git" refs/heads/base-autofix-repair)" ]] || fail "branch made for nothing"

# 2. A repair: pushed on top of the base, one pull request opened.
repair b; out="$(run)"
grep -qx "proposed=7" <<<"$out" || fail "pr: $out"
[[ "$(git ls-remote "$tmp/remote.git" refs/heads/base-autofix-repair | cut -f1)" == "$(git rev-parse HEAD)" ]] || fail "head not pushed"
[[ "$(git rev-parse HEAD^)" == "$base" ]] || fail "not on the base"
[[ "$(grep -c '^pr create' "$tmp/gh.log")" == 1 ]] || fail "created != 1"

# 3. The same repair made again (new commit, same change): the head stays, no second pull request.
head1="$(git rev-parse HEAD)"; git reset -q --hard "$base"; repair b
out="$(run)"; grep -q "already waits" <<<"$out" || fail "same: $out"
[[ "$(git ls-remote "$tmp/remote.git" refs/heads/base-autofix-repair | cut -f1)" == "$head1" ]] || fail "head replaced for the same repair"

# 4. A different repair replaces the head and reuses the open pull request.
git reset -q --hard "$base"; repair c
out="$(run)"; grep -qx "proposed=7" <<<"$out" || fail "reuse: $out"
[[ "$(git ls-remote "$tmp/remote.git" refs/heads/base-autofix-repair | cut -f1)" == "$(git rev-parse HEAD)" ]] || fail "head not replaced"
[[ "$(grep -c '^pr create' "$tmp/gh.log")" == 1 ]] || fail "second pull request opened"
echo ok
