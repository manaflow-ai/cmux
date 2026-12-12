#!/usr/bin/env bash
# base-autofix-propose.sh pushes the proposal branch with SOURCES_TOKEN (cmux-bot, which holds workflows) when the
# caller has one, and with TOKEN otherwise. The push App's TOKEN has no workflows permission, so GitHub refused
# every push that made base-autofix-repair at a feat-cmux-next commit ("Unable to determine if workflow can be
# created or updated due to timeout; `workflows` scope may be required"): base autofix runs 48989111545 and
# 48991046388, 2026-12-12, all 3 attempts each. Real git behind a wrapper that records each push's credentials.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../base-autofix-propose.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GITHUB_REPOSITORY=o/r

real_git="$(command -v git)"
mkdir -p "$tmp/bin"
cat > "$tmp/bin/git" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == push ]]; then printf '%s\n' "\${GIT_CONFIG_VALUE_0:-none}" >> "$tmp/push-auth.log"; fi
exec "$real_git" "\$@"
STUB
cat > "$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "pr list") ;;
  "pr create") echo "https://github.com/o/r/pull/7" ;;
esac
STUB
chmod +x "$tmp/bin/git" "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

git init -q --bare "$tmp/remote.git"
git init -q "$tmp/w" && cd "$tmp/w"
echo a > f; git add f; git commit -q -m base; base="$(git rev-parse HEAD)"
"$real_git" push -q "$tmp/remote.git" HEAD:refs/heads/feat-cmux-next
echo b > f; git commit -qam "chore(next): base autofix at x"

auth() { printf 'AUTHORIZATION: basic %s' "$(printf 'x-access-token:%s' "$1" | base64 | tr -d '\n')"; }

# 1. With SOURCES_TOKEN: every push to the proposal branch carries it, never the push App's TOKEN.
: > "$tmp/push-auth.log"
out="$(TOKEN=push-app SOURCES_TOKEN=bot-with-workflows PR_TOKEN=pr bash "$script" "$tmp/remote.git" feat-cmux-next "$base")" \
  || fail "propose failed: $out"
[[ -s "$tmp/push-auth.log" ]] || fail "no push made: $out"
while IFS= read -r line; do
  [[ "$line" == "$(auth bot-with-workflows)" ]] || fail "a proposal push did not use SOURCES_TOKEN (got: ${line:0:40}...)"
done < "$tmp/push-auth.log"
[[ "$("$real_git" ls-remote "$tmp/remote.git" refs/heads/base-autofix-repair | cut -f1)" == "$(git rev-parse HEAD)" ]] \
  || fail "repair not on base-autofix-repair"

# 2. Without SOURCES_TOKEN (no cmux-bot grant): TOKEN, as before.
"$real_git" push -q "$tmp/remote.git" :refs/heads/base-autofix-repair
: > "$tmp/push-auth.log"
out="$(TOKEN=push-app PR_TOKEN=pr bash "$script" "$tmp/remote.git" feat-cmux-next "$base")" || fail "propose failed: $out"
while IFS= read -r line; do
  [[ "$line" == "$(auth push-app)" ]] || fail "without SOURCES_TOKEN a push did not use TOKEN (got: ${line:0:40}...)"
done < "$tmp/push-auth.log"
echo ok
