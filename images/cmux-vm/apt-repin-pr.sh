#!/usr/bin/env bash
# Opens or updates the ONE pull request that moves every Ubuntu pin in images/cmux-vm/inputs.lock.json to one
# snapshot's newest versions (.github/workflows/cloud-vm-apt-repin.yml, daily). Run from a checkout of this repository.
#
#   TOKEN=... images/cmux-vm/apt-repin-pr.sh
#
# Why: the base image takes Ubuntu's security updates and the lock's pins did not, so an exact-version dependency
# (libgfortran5 on gcc-14-base, 2026-12-12) broke the graduated closure until a person relocked it. The lock change
# is written by `apt-debs.ts --repin --snapshot`, which takes the pins and their .deb records from that one snapshot's
# index, then `apt-debs.ts --check` proves every pin resolves in it. A day where no pin moves changes nothing (the
# snapshot date alone is not worth a PR). One fixed branch means one PR: a newer day adds a commit, never a second PR or
# a force-push. Nothing here merges, approves or bypasses a rule. Prints `nothing <why>`, `pr-opened <url>`,
# `pr-updated <url>` or `dry-run <sha>` as the last line.
# Env: REPIN_SNAPSHOT (today, YYYYMMDDT000000Z), REPIN_BASE (feat-cmux-next), REPIN_BRANCH (image-lock/apt-repin),
# REPIN_RUN_URL, REPIN_APT_DEBS (path of apt-debs.ts), REPIN_NO_AUTH=1 (no token header: a test's local origin),
# REPIN_DRY_RUN=1 (commit locally, push nothing, call no GitHub API).
set -euo pipefail
base="${REPIN_BASE:-feat-cmux-next}"
branch="${REPIN_BRANCH:-image-lock/apt-repin}"
repo="${GITHUB_REPOSITORY:-manaflow-ai/cmux}"
lock=images/cmux-vm/inputs.lock.json
apt_debs="${REPIN_APT_DEBS:-$PWD/images/cmux-vm/apt-debs.ts}"
snapshot="${REPIN_SNAPSHOT:-$(date -u +%Y%m%dT000000Z)}"
[[ "$snapshot" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || { echo "apt-repin-pr: REPIN_SNAPSHOT is not YYYYMMDDTHHMMSSZ" >&2; exit 2; }
out="${GITHUB_OUTPUT:-/dev/null}"
report() { echo "$1 $2"; echo "result=$1" >> "$out"; }
if [ -z "${REPIN_NO_AUTH:-}" ]; then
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
base_sha="$(git rev-parse FETCH_HEAD)"
git checkout -q --detach "$base_sha"
git reset -q --hard "$base_sha"

open_pr() { gh pr list --repo "$repo" --base "$base" --head "$branch" --state open --json url --jq '.[0].url // empty' 2>/dev/null || true; }

old_snapshot="$(bun -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).apt.ubuntu.snapshot)' "$lock")"
moved_file="$(mktemp)"
target_lock_file="$(mktemp)"
repin_log="$(mktemp)"
trap 'rm -f "$moved_file" "$target_lock_file" "$repin_log"' EXIT
# A file, not `tee /dev/stderr`: Linux refuses to open /dev/stderr when it is a socket (ENXIO), as a spawned child's is.
bun "$apt_debs" --lock "$PWD/$lock" --repin --snapshot "$snapshot" > "$repin_log"
cat "$repin_log" >&2
sed -n 's/^repin: //p' "$repin_log" > "$moved_file"
# Every pin resolves in the snapshot it names, and the records are that snapshot's: the bake installs by these.
bun "$apt_debs" --lock "$PWD/$lock" --check >&2
if [ ! -s "$moved_file" ]; then
  report nothing "no pin moved between ${old_snapshot} and ${snapshot}"
  exit 0
fi
cp "$lock" "$target_lock_file"
count="$(wc -l < "$moved_file" | tr -d ' ')"
title="cmux-vm lock: Ubuntu pins follow snapshot ${snapshot} (${count} moved)"
if git fetch -q origin "refs/heads/${branch}" 2>/dev/null; then
  git checkout -q -B "$branch" FETCH_HEAD
  # The base moves on (rolls rewrite other lock fields): take it in, then lay today's lock over it.
  git merge -q --no-edit -X theirs "$base_sha"
else
  git checkout -q -B "$branch" HEAD
fi
cp "$target_lock_file" "$lock"
git add "$lock"
if git diff --cached --quiet; then
  report nothing "${branch} already proposes snapshot ${snapshot}"
  exit 0
fi
git commit -q -m "$title

Written by apt-debs.ts --repin --snapshot ${snapshot} (was ${old_snapshot}); apt-debs.ts --check passed on it.
$(sed 's/^/- /' "$moved_file")"
if [ -n "${REPIN_DRY_RUN:-}" ]; then report dry-run "$(git rev-parse HEAD)"; exit 0; fi
git push -q origin "HEAD:refs/heads/${branch}"
body_file="$(mktemp)"
trap 'rm -f "$moved_file" "$target_lock_file" "$repin_log" "$body_file"' EXIT
{
  echo "Ubuntu moved ${count} pinned packages between snapshot ${old_snapshot} and ${snapshot}. The base image takes these updates, and a pin left behind can break an exact-version dependency in the graduated closure (2026-12-12: libgfortran5 on gcc-14-base). This PR moves every pin to the snapshot's version and rewrites their .deb records from the same index, with \`apt-debs.ts --repin --snapshot ${snapshot}\`. \`apt-debs.ts --check\` passed on the result."
  echo
  sed 's/^/- /' "$moved_file"
  echo
  echo "- run: ${REPIN_RUN_URL:-unknown}"
  echo
  echo "The image canary bakes this lock before it merges. If a move is not wanted, close this PR: the next day's run proposes again on this same branch (there is only ever one such PR)."
  echo
  echo "## Changelog"
  echo
  echo "none"
} > "$body_file"
url="$(open_pr)"
if [ -n "$url" ]; then
  gh pr edit "$url" --repo "$repo" --title "$title" --body-file "$body_file" > /dev/null
  report pr-updated "$url"
else
  url="$(gh pr create --repo "$repo" --base "$base" --head "$branch" --title "$title" --body-file "$body_file" | grep -Eo 'https://[^ ]+/pull/[0-9]+' | tail -1)"
  [ -n "$url" ] || { echo "apt-repin-pr: gh pr create answered no pull request URL" >&2; exit 1; }
  report pr-opened "$url"
fi
echo "pr=${url}" >> "$out"
