#!/usr/bin/env bash
# Opens or updates the ONE pull request that records the base image's measured package fingerprint in
# images/cmux-vm/inputs.lock.json (cloud-vm-image-bake.yml, job relock-pr). Run from a checkout of this repository.
#
#   TOKEN=... RELOCK_KERNEL=... RELOCK_SHA=... RELOCK_COUNT=... images/cmux-vm/relock-pr.sh
#
# The lock change is written by `relock.ts apply`, the same withFingerprint that `bake.ts --update-lock` writes, so
# the PR diff is the whole change (dpkgListSha256, dpkgPackageCount, kernelRelease, recordedAt) and a person reads it.
# One fixed branch means one PR: a newer measurement replaces its head, never a second PR. Nothing here merges,
# approves or bypasses a rule. Prints `nothing <why>`, `pr-opened <url>` or `pr-updated <url>` as the last line.
# Env: RELOCK_BASE (feat-cmux-next), RELOCK_BRANCH (image-lock/base-fingerprint), RELOCK_RUN_URL, RELOCK_TS
# (path of relock.ts), RELOCK_NO_AUTH=1 (no token header: a test's local origin).
set -euo pipefail
base="${RELOCK_BASE:-feat-cmux-next}"
branch="${RELOCK_BRANCH:-image-lock/base-fingerprint}"
repo="${GITHUB_REPOSITORY:-manaflow-ai/cmux}"
lock=images/cmux-vm/inputs.lock.json
relock_ts="${RELOCK_TS:-$PWD/web/scripts/cmux-vm-image/relock.ts}"
kernel="${RELOCK_KERNEL:?RELOCK_KERNEL is required}" sha="${RELOCK_SHA:?RELOCK_SHA is required}" count="${RELOCK_COUNT:?RELOCK_COUNT is required}"
[[ "$sha" =~ ^[0-9a-f]{64}$ ]] || { echo "relock-pr: RELOCK_SHA is not 64 lowercase hex" >&2; exit 2; }
[[ "$count" =~ ^[0-9]+$ ]] || { echo "relock-pr: RELOCK_COUNT is not a number" >&2; exit 2; }
[[ "$kernel" =~ ^[A-Za-z0-9._+-]+$ ]] || { echo "relock-pr: RELOCK_KERNEL has unexpected characters" >&2; exit 2; }
out="${GITHUB_OUTPUT:-/dev/null}"
report() { echo "$1 $2"; echo "result=$1" >> "$out"; }
if [ -z "${RELOCK_NO_AUTH:-}" ]; then
  : "${TOKEN:?TOKEN is required}"
  export GIT_CONFIG_COUNT=1
  export GIT_CONFIG_KEY_0="http.${GITHUB_SERVER_URL:-https://github.com}/.extraheader"
  GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $(printf 'x-access-token:%s' "$TOKEN" | base64 -w0)"
  export GIT_CONFIG_VALUE_0
  export GH_TOKEN="$TOKEN"
fi
git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git fetch -q origin "refs/heads/${base}"
git checkout -q --detach FETCH_HEAD
git reset -q --hard FETCH_HEAD

open_pr() { gh pr list --repo "$repo" --base "$base" --head "$branch" --state open --json url --jq '.[0].url // empty' 2>/dev/null || true; }

# The tip already records it (the PR merged, or a person did it by hand): close our PR if one is still open.
if [ "$(jq -r .base.fingerprint.dpkgListSha256 "$lock")" = "$sha" ]; then
  url="$(open_pr)"
  if [ -n "$url" ]; then gh pr close "$url" --repo "$repo" --comment "${base} already records ${sha:0:12}; nothing left to bump." > /dev/null || true; fi
  report nothing "${base} already records ${sha}"
  exit 0
fi

# Another open PR (a hand one) already proposes this exact list: a second would only collide with it.
others="$(gh pr list --repo "$repo" --base "$base" --state open --limit 200 --json number,headRefName,files \
  --jq ".[] | select(.headRefName != \"$branch\") | select(any(.files[]?; .path == \"$lock\")) | .number" 2>/dev/null || true)"
for n in $others; do
  if gh pr diff "$n" --repo "$repo" 2>/dev/null | grep -qF "\"dpkgListSha256\": \"${sha}\""; then
    report nothing "#${n} already proposes ${sha}"
    exit 0
  fi
done

bun "$relock_ts" apply --kernel "$kernel" --sha "$sha" --count "$count" --lock "$PWD/$lock"
if git diff --quiet -- "$lock"; then report nothing "the lock is unchanged"; exit 0; fi

# Our branch already carries this list and its PR is open: leave it (a rebake is not a new proposal).
if git fetch -q origin "refs/heads/${branch}" 2>/dev/null; then
  if [ "$(git show "FETCH_HEAD:${lock}" | jq -r .base.fingerprint.dpkgListSha256)" = "$sha" ] && [ -n "$(open_pr)" ]; then
    report nothing "$(open_pr) already proposes ${sha}"
    exit 0
  fi
fi

old="$(git show "HEAD:${lock}" | jq -r '.base.fingerprint | "\(.dpkgListSha256) (\(.dpkgPackageCount) packages, kernel \(.kernelRelease))"')"
new="${sha} (${count} packages, kernel ${kernel})"
title="cmux-vm lock: record the base image's package fingerprint ${sha:0:8}"
git checkout -q -B "$branch"
git add "$lock"
git commit -q -m "$title

The cloud-vm-image bake measured the base image's package list on two boots and both read ${sha}; the lock
recorded ${old%% *}. Written by relock.ts apply (withFingerprint), as bake.ts --update-lock writes it."
diff_text="$(git diff HEAD~1 HEAD -- "$lock")"
if [ -n "${RELOCK_DRY_RUN:-}" ]; then echo "$diff_text"; report dry-run "$(git rev-parse HEAD)"; exit 0; fi
git push -q --force origin "HEAD:refs/heads/${branch}"
# GitHub refuses a body over 65536 characters: a longer diff is cut, the branch holds all of it.
if [ "${#diff_text}" -gt 60000 ]; then diff_text="${diff_text:0:60000}
... (cut at 60000 characters; the branch has the whole diff)"; fi
body="$(printf '%s\n' \
  "The Cloud VM image bake measured the base snapshot's package list on two separate boots, and both read the same list. It differs from the lock, so the bake would refuse it (\`base fingerprint differs from the lock\`). This PR records it, written the way \`bake.ts --update-lock\` writes the fingerprint, and the run that measured it baked with it, so the roll went on." \
  "" \
  "- lock: ${old}" \
  "- measured: ${new}" \
  "- run: ${RELOCK_RUN_URL:-unknown}" \
  "" \
  "Review the lock diff below. If the drift is not expected, close this PR: the next bake measures again and updates this same branch (there is only ever one such PR)." \
  "" \
  '```diff' "$diff_text" '```' \
  "" "## Changelog" "" "none")"
# The body goes through a file: as an argument, one over 128 KiB fails exec on Linux (E2BIG, exit 126).
body_file="$(mktemp)"
trap 'rm -f "$body_file"' EXIT
printf '%s\n' "$body" > "$body_file"
url="$(open_pr)"
if [ -n "$url" ]; then
  gh pr edit "$url" --repo "$repo" --title "$title" --body-file "$body_file" > /dev/null
  report pr-updated "$url"
else
  url="$(gh pr create --repo "$repo" --base "$base" --head "$branch" --title "$title" --body-file "$body_file" | grep -Eo 'https://[^ ]+/pull/[0-9]+' | tail -1)"
  [ -n "$url" ] || { echo "relock-pr: gh pr create answered no pull request URL" >&2; exit 1; }
  report pr-opened "$url"
fi
echo "pr=${url}" >> "$out"
