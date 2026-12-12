#!/usr/bin/env bash
# Opens or updates the ONE pull request that records the base image's measured lock inputs in
# images/cmux-vm/inputs.lock.json (cloud-vm-image-bake.yml, job relock-pr). Run from a checkout of this repository.
#
#   TOKEN=... RELOCK_KERNEL=... RELOCK_SHA=... RELOCK_COUNT=... RELOCK_BASE_PACKAGES=... RELOCK_RUNTIMES=... images/cmux-vm/relock-pr.sh
#
# The lock change is written by `relock.ts apply`, the same formatter that `bake.ts --update-lock` writes, so the PR
# diff is the measured fingerprint, base package versions, runtime versions and recordedAt for a person to read.
# One fixed branch means one PR: a newer measurement adds a commit to it, never a second PR or a force-push. Nothing here merges,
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
base_packages="${RELOCK_BASE_PACKAGES:-}" runtimes="${RELOCK_RUNTIMES:-}"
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

# Apply the complete observation first. A matching fingerprint can still have stale package or runtime pins.
apply_args=(apply --kernel "$kernel" --sha "$sha" --count "$count" --lock "$PWD/$lock")
[ -z "$base_packages" ] || apply_args+=(--base-packages-json "$base_packages")
[ -z "$runtimes" ] || apply_args+=(--runtimes-json "$runtimes")
bun "$relock_ts" "${apply_args[@]}"
if git diff --quiet -- "$lock"; then
  url="$(open_pr)"
  if [ -n "$url" ]; then gh pr close "$url" --repo "$repo" --comment "${base} already records this base observation; nothing left to bump." > /dev/null || true; fi
  report nothing "the lock already records ${sha} and its closure inputs"
  exit 0
fi

# Another open PR (a hand one) already proposes this exact fingerprint: a second would only collide with it.
others="$(gh pr list --repo "$repo" --base "$base" --state open --limit 200 --json number,headRefName,files \
  --jq ".[] | select(.headRefName != \"$branch\") | select(any(.files[]?; .path == \"$lock\")) | .number" 2>/dev/null || true)"
for n in $others; do
  if gh pr diff "$n" --repo "$repo" 2>/dev/null | grep -qF "\"dpkgListSha256\": \"${sha}\""; then
    report nothing "#${n} already proposes ${sha}"
    exit 0
  fi
done

old="$(git show "HEAD:${lock}" | jq -r '.base.fingerprint | "\(.dpkgListSha256) (\(.dpkgPackageCount) packages, kernel \(.kernelRelease))"')"
new="${sha} (${count} packages, kernel ${kernel})"
title="cmux-vm lock: record the base image's measured inputs ${sha:0:8}"
target_lock_file="$(mktemp)"
trap 'rm -f "$target_lock_file"' EXIT
cp "$lock" "$target_lock_file"
branch_exists=0
if git fetch -q origin "refs/heads/${branch}" 2>/dev/null; then
  branch_exists=1
  if [ -n "$(open_pr)" ] && [ "$(git show "FETCH_HEAD:${lock}" | jq -S 'del(.base.fingerprint.recordedAt)')" = "$(jq -S 'del(.base.fingerprint.recordedAt)' "$target_lock_file")" ]; then
    report nothing "$(open_pr) already proposes this base observation"
    exit 0
  fi
fi
if [ "$branch_exists" -eq 1 ]; then git checkout -q -B "$branch" FETCH_HEAD; else git checkout -q -B "$branch" HEAD; fi
cp "$target_lock_file" "$lock"
git add "$lock"
git commit -q -m "$title

The cloud-vm-image bake measured the base image's lock inputs on two boots and both read the same observation. The
lock recorded ${old%% *}. Written by relock.ts apply, as bake.ts --update-lock writes its fingerprint block."
diff_text="$(git diff HEAD~1 HEAD -- "$lock")"
if [ -n "${RELOCK_DRY_RUN:-}" ]; then echo "$diff_text"; report dry-run "$(git rev-parse HEAD)"; exit 0; fi
git push -q origin "HEAD:refs/heads/${branch}"
# GitHub refuses a body over 65536 characters: a longer diff is cut, the branch holds all of it.
if [ "${#diff_text}" -gt 60000 ]; then diff_text="${diff_text:0:60000}
... (cut at 60000 characters; the branch has the whole diff)"; fi
body="$(printf '%s\n' \
  "The Cloud VM image bake measured the base snapshot's lock inputs on two separate boots, and both read the same observation. It differs from the lock, so the bake would refuse it (\`base does not match the lock\`). This PR records it, written the way \`bake.ts --update-lock\` writes its fingerprint block, and the run that measured it baked with it, so the roll went on." \
  "" \
  "- lock: ${old}" \
  "- measured: ${new}" \
  "- run: ${RELOCK_RUN_URL:-unknown}" \
  "" \
  "Review the lock diff below. If the drift is not expected, close this PR: the next bake measures again and adds a commit to this same branch (there is only ever one such PR)." \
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
