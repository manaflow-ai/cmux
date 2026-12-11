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
# TOKEN: the push token (unset: the caller's git credentials). SOURCES_TOKEN: for the proposal branch's pushes
# (default: TOKEN). PR_TOKEN: for gh pr (default: TOKEN, then gh's own).
# RUN_URL: named in the pull request. Prints "proposed=<number>" on its last line when a pull request waits.
set -uo pipefail
remote="${1:?remote}" branch="${2:?branch}" base_sha="${3:?base sha}"
proposal="${PROPOSAL_BRANCH:-base-autofix-repair}"
token="${TOKEN:-}" pr_token="${PR_TOKEN:-$token}"
# The proposal branch is made at a BRANCH commit, so GitHub checks its workflow files against main's, which a
# token without workflows refuses ("Unable to determine if workflow can be created or updated due to timeout;
# `workflows` scope may be required": runs 48784309749 and 48818380861, every proposal until this). Its pushes go
# with SOURCES_TOKEN, the sources-branch token that holds workflows (base-autofix-land.sh's sources branch,
# cmux-next-base-autofix.yml "Mint the sources-branch token"); empty: TOKEN.
branch_token="${SOURCES_TOKEN:-$token}"
unset SOURCES_TOKEN

with_token() {
  if [[ -n "$branch_token" ]]; then
    local auth
    auth="$(printf 'x-access-token:%s' "$branch_token" | base64 -w0)"
    env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.https://github.com/.extraheader" \
      GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $auth" "$@"
  else
    "$@"
  fi
}
with_pr_token() { if [[ -n "$pr_token" ]]; then GH_TOKEN="$pr_token" "$@"; else "$@"; fi; }

files="$(git diff --name-only "$base_sha" HEAD)"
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
  # Two pushes, as base-autofix-land.sh's sources branch does: the branch at BASE_SHA first, then the repair
  # commit, so GitHub's workflow-file check never walks a long range (that check times out here).
  pushed=""
  for attempt in 1 2 3; do
    ((attempt > 1)) && with_token git push --quiet "$remote" ":refs/heads/$proposal" 2>/dev/null
    if with_token git push --quiet --force "$remote" "$base_sha:refs/heads/$proposal" \
      && with_token git push --quiet "$remote" "HEAD:refs/heads/$proposal"; then pushed=1; break; fi
    echo "::warning title=Base autofix proposal::push to $proposal refused (attempt $attempt of 3)" >&2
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
