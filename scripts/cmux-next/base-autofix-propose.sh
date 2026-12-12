#!/usr/bin/env bash
# Proposes base autofix's repair (HEAD, one commit on top of BASE_SHA) as one pull request into BRANCH, for a
# run whose direct push GitHub would refuse (base-autofix-push-preflight.sh said push=refused: a ruleset
# requires a pull request and the push App has no bypass). The repair waits in review instead of being thrown away.
#
# The repair goes to PROPOSAL_BRANCH (default base-autofix-repair). A newer run replaces that head and keeps the
# one open pull request, so review sees one autofix pull request, never one per run. A head that already holds
# the same change (the repair made again on the next base push) is left alone, so its CI is not restarted.
#
# Usage: scripts/cmux-next/base-autofix-propose.sh REMOTE BRANCH BASE_SHA
# TOKEN: the push token (unset: the caller's git credentials). PR_TOKEN: for gh pr (default: TOKEN, then gh's own).
# RUN_URL: named in the pull request. Prints "proposed=<number>" on its last line when a pull request waits.
set -uo pipefail
remote="${1:?remote}" branch="${2:?branch}" base_sha="${3:?base sha}"
proposal="${PROPOSAL_BRANCH:-base-autofix-repair}"
token="${TOKEN:-}" pr_token="${PR_TOKEN:-$token}"

with_token() {
  if [[ -n "$token" ]]; then
    local auth
    auth="$(printf 'x-access-token:%s' "$token" | base64 -w0)"
    env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.https://github.com/.extraheader" \
      GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $auth" "$@"
  else
    "$@"
  fi
}
with_pr_token() { if [[ -n "$pr_token" ]]; then GH_TOKEN="$pr_token" "$@"; else "$@"; fi; }
with_api_token() { if [[ -n "$token" ]]; then GH_TOKEN="$token" "$@"; else "$@"; fi; }

# Puts the proposal branch at BASE_SHA through the REST API, never a git push: GitHub checks the workflow files of
# a pushed new branch against the default branch (main, far from feat-cmux-next), and that check timed out on
# every try of every run (run 48991046388, 16:04Z 2026-12-12: "Unable to determine if workflow can be created or
# updated due to timeout; `workflows` scope may be required"). An existing branch moves (its pull request stays
# open); one that will not move is made again.
place_base() {
  local refs="repos/${GITHUB_REPOSITORY:?}/git/refs"
  if [[ -n "$previous" ]] \
    && with_api_token gh api -X PATCH "$refs/heads/$proposal" -f sha="$base_sha" -F force=true --silent; then
    return 0
  fi
  [[ -z "$previous" ]] || with_api_token gh api -X DELETE "$refs/heads/$proposal" --silent 2>/dev/null || true
  with_api_token gh api -X POST "$refs" -f ref="refs/heads/$proposal" -f sha="$base_sha" --silent
}

files="$(git diff --name-only "$base_sha" HEAD)"
# The push token holds contents: write and no workflows permission, so a repair that touches a workflow file
# could never reach the proposal branch and every run would end red on it. Those files stay as the base has them;
# the warning names them for a human, and the rest of the repair still waits for review.
held="$(grep '^\.github/workflows/' <<<"$files" || true)"
if [[ -n "$held" ]]; then
  echo "::warning title=Base autofix proposal::the push token cannot change workflow files; left for a human: $(paste -sd ' ' - <<<"$held")" >&2
  held_paths=(); while IFS= read -r path; do held_paths+=("$path"); done <<<"$held"
  git restore --source="$base_sha" --staged --worktree -- "${held_paths[@]}"
  if git diff --cached --quiet "$base_sha"; then
    git reset -q --soft "$base_sha"
  else
    git commit -q --amend --no-edit
  fi
  files="$(git diff --name-only "$base_sha" HEAD)"
fi
if [[ -z "$files" ]]; then
  echo "The repair changes nothing against ${base_sha:0:12}; no pull request."
  exit 0
fi

previous="$(with_token git ls-remote "$remote" "refs/heads/$proposal" | cut -f1)" || {
  echo "::warning title=Base autofix proposal::$remote did not answer; the run fails and the next run makes the repair again" >&2
  exit 1
}
if [[ -n "$previous" ]] && with_token git fetch --no-recurse-submodules --quiet --no-tags "$remote" "$previous" 2>/dev/null \
  && [[ "$(git diff --name-only "$previous^" "$previous" 2>/dev/null)" == "$files" ]] \
  && git diff --quiet "$previous" HEAD -- $files; then
  echo "The same repair already waits on $proposal (${previous:0:12})."
else
  # The branch at BASE_SHA first (place_base: the API, no push), then the repair commit pushed on it, so the
  # push's range is the repair alone and GitHub's workflow-file check has nothing long to walk.
  pushed=""
  for attempt in 1 2 3; do
    if place_base && with_token git push --quiet "$remote" "HEAD:refs/heads/$proposal"; then pushed=1; break; fi
    echo "::warning title=Base autofix proposal::push to $proposal refused (attempt $attempt of 3)" >&2
    previous="$(with_token git ls-remote "$remote" "refs/heads/$proposal" | cut -f1)" || previous=""
  done
  if [[ -z "$pushed" ]]; then
    echo "::error::the repair reached neither $branch nor $proposal; the next run makes it again" >&2
    exit 1
  fi
  echo "Pushed the repair to $proposal ($(git rev-parse --short HEAD))."
fi

# The label and the title's "base autofix" are how the land queue and reviewers know this pull request.
label="${PROPOSAL_LABEL:-base-autofix}"
number="$(with_pr_token gh pr list --repo "${GITHUB_REPOSITORY:?}" --base "$branch" --head "$proposal" --state open \
  --json number --jq '.[0].number // empty' 2>/dev/null || true)"
if [[ -z "$number" ]]; then
  title="base autofix: repair of $branch, waiting for review"
  body="$(printf 'The base autofix could not push this repair to %s (a ruleset there requires a pull request and the push App has no bypass), so it waits here. One pull request is kept open: a newer run replaces its head. Made by %s.\n\nThis pull request needs a human review like any other while the branch requires one; the autofix does not bypass it.\n\n%s\n\n## Changelog\n\nnone\n' \
    "$branch" "${RUN_URL:-the base autofix}" "$(printf '%s\n' "$files" | sed 's/^/- /')")"
  # A missing label must not lose the pull request: open it without the label then.
  url="$(with_pr_token gh pr create --repo "$GITHUB_REPOSITORY" --base "$branch" --head "$proposal" \
    --title "$title" --label "$label" --body "$body" 2>&1)" \
    || url="$(with_pr_token gh pr create --repo "$GITHUB_REPOSITORY" --base "$branch" --head "$proposal" \
      --title "$title" --body "$body" 2>&1)" || {
    echo "::warning title=Base autofix proposal::could not open the pull request for $proposal into $branch; open it by hand: $url" >&2
    exit 1
  }
  number="${url##*/}"
else
  with_pr_token gh api -X POST "repos/$GITHUB_REPOSITORY/issues/$number/labels" -f "labels[]=$label" --silent >/dev/null 2>&1 \
    || echo "::warning title=Base autofix proposal::could not label #$number $label" >&2
fi
echo "Its pull request #$number holds the repair for review."
echo "proposed=$number"
