#!/usr/bin/env bash
# Fetch what scripts/cmux-next/release-notes.py reads, and nothing else: the
# commits from the published <tag> to <head_sha>, plus the files at <head_sha>.
# A full fetch of every branch and tag timed out the sign-release-notes job
# (nightly-next run 37526646874). This fetch is blobless (git fetches the few
# highlight files on demand) and starts at a bounded depth, deepened until the
# tag and the head share history; past the bound it unshallows the head only.
#
# With <since_sha> (the previous published commit), the span starts there
# instead of at <tag>: by the time the notes jobs run, publish-nightly may
# already have moved <tag> to <head_sha>, which made every span empty.
#
# Usage: fetch-release-notes-span.sh <remote> <head_sha> <tag> [<since_sha>]
# Environment: RELEASE_NOTES_FETCH_DEPTH (default 300),
#              RELEASE_NOTES_DEEPEN_STEP (default 1000), RELEASE_NOTES_DEEPEN_ROUNDS (default 4)
set -euo pipefail
# Each fetch runs under net_retry: a transfer under 1 KB/s for 120 s ends and is tried again,
# into this same repository (nightly run 44232805509 died on a stalled cmux-cua transfer).
# shellcheck source=scripts/cmux-next/lib/origin-net.sh
source "$(dirname "$0")/lib/origin-net.sh"
export GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1}" GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-120}"
[[ $# -eq 3 || $# -eq 4 ]] || { echo "usage: $0 <remote> <head_sha> <tag> [<since_sha>]" >&2; exit 64; }
remote="$1" head="$2" tag="$3" since_sha="${4:-}"
[[ "$head" =~ ^[0-9a-f]{40}$ ]] || { echo "error: head must be a full commit sha: $head" >&2; exit 64; }
depth="${RELEASE_NOTES_FETCH_DEPTH:-300}"
step="${RELEASE_NOTES_DEEPEN_STEP:-1000}"
rounds="${RELEASE_NOTES_DEEPEN_ROUNDS:-4}"

# The host's full git mirror, when it holds every commit named: the fleet Macs' glaeda mirror and the GCP hosts'
# (cmuxterm-hq#37400). Fetching the span from it sends github.com nothing (Leo's checkout-429 order: a nightly makes
# 0 github.com git fetches; nightly run 46207768934's notes span made 2). CMUX_NOTES_GIT_MIRRORS: colon-separated
# bare repositories, or empty for none.
host_mirror() {
  local m sha
  local IFS=:
  for m in ${CMUX_NOTES_GIT_MIRRORS-/Users/Shared/cmux-build-fleet/git/cmux.git:/var/lib/cmux-git/cmux.git}; do
    [[ -n "$m" && -d "$m/objects" && -f "$m/HEAD" ]] || continue
    for sha in "$@"; do
      git --git-dir="$m" cat-file -e "$sha^{commit}" 2>/dev/null || continue 2
    done
    printf '%s\n' "$m"
    return 0
  done
  return 1
}
# The span is whole when <since> and the head share history AND no commit between them is a shallow boundary.
# A shared merge base alone is not enough: a branch merged into the span can still be cut off mid-way, and its
# cut commit then reads as a root that adds every file in the tree. Build 4485813982701 shipped all 425
# highlight files ever written that way (depth 300 against a 318-commit span; the real span added 2).
span_complete() {
  local base="$1" shallow span
  git merge-base "$base" "$head" >/dev/null 2>&1 || return 1
  # An empty answer names no shallow file to read, which is not evidence that the clone is whole.
  shallow="$(git rev-parse --git-path shallow)" && [[ -n "$shallow" ]] || return 1
  [[ -s "$shallow" ]] || return 0
  span="$(git rev-list "$base..$head")" || return 1
  # Read the whole range before grep: early grep -q would SIGPIPE git under pipefail.
  if grep -qxFf "$shallow" < <(printf '%s\n' "$span"); then
    return 1
  else
    [[ $? == 1 ]]  # A grep error is not evidence of a complete range.
  fi
}

from_mirror=()
filter=(--filter=blob:none)
refspecs=("$head")
if [[ -n "$since_sha" ]]; then
  [[ "$since_sha" =~ ^[0-9a-f]{40}$ ]] || { echo "error: since must be a full commit sha: $since_sha" >&2; exit 64; }
  # The signer already prefetches this exact immutable span beside notarization.
  # A full checkout or a complete shallow range needs no second fetch. A
  # changed feed base is checked afresh; tag-based requests still query origin.
  # Keep blobless clone behavior: notes can lazily read any needed file blobs.
  if GIT_NO_LAZY_FETCH=1 span_complete "$since_sha"; then
    echo "release notes span already complete locally ($since_sha..$head)" >&2
    exit 0
  fi
  refspecs+=("$since_sha")
  tag=""
  # Both ends are commits, so the mirror alone can serve the span (it keeps no tags, so a tag span still asks
  # the remote). insteadOf keeps the remote's name, so the fetch stays on the partial clone's promisor remote.
  if mirror="$(host_mirror "$head" "$since_sha")" && remote_url="$(git remote get-url "$remote" 2>/dev/null)"; then
    from_mirror=(-c "url.file://$mirror.insteadOf=$remote_url")
    # Every blob too: it is a local copy, and a blobless span would read its highlight files by lazy fetches
    # from the remote, outside this rewrite.
    filter=()
    echo "the release notes span comes from the host's git mirror $mirror (github.com git fetches: 0)" >&2
  fi
elif git ls-remote --exit-code --tags "$remote" "refs/tags/$tag" >/dev/null 2>&1; then
  refspecs+=("+refs/tags/$tag:refs/tags/$tag")
else
  echo "no $tag tag on $remote; the notes cover the head's fetched history" >&2
  tag=""
fi
# A full clone (a developer's, or a worktree of one) already has the history
# and must stay full: --depth there writes .git/shallow and truncates history
# for every worktree sharing it. Fetch without a depth and stop.
if [[ "$(git rev-parse --is-shallow-repository)" != true ]]; then
  net_retry "fetch the release notes span" git ${from_mirror[@]+"${from_mirror[@]}"} fetch --no-recurse-submodules --no-tags ${filter[@]+"${filter[@]}"} "$remote" "${refspecs[@]}"
  exit 0
fi
net_retry "fetch the release notes span" git ${from_mirror[@]+"${from_mirror[@]}"} fetch --no-recurse-submodules --no-tags ${filter[@]+"${filter[@]}"} --depth="$depth" "$remote" "${refspecs[@]}"
if [[ -n "$since_sha" ]]; then
  since="$since_sha"
else
  [[ -n "$tag" ]] || exit 0
  since="refs/tags/$tag^{commit}"
fi
for ((i = 0; i < rounds; i++)); do
  span_complete "$since" && exit 0
  net_retry "deepen the release notes span" git ${from_mirror[@]+"${from_mirror[@]}"} fetch --no-recurse-submodules --no-tags ${filter[@]+"${filter[@]}"} --deepen="$step" "$remote" "${refspecs[@]}"
done
span_complete "$since" && exit 0
echo "the span from ${tag:-$since_sha} to $head is not whole within the bounded depth; unshallowing the head" >&2
net_retry "unshallow the release notes head" git ${from_mirror[@]+"${from_mirror[@]}"} fetch --no-recurse-submodules --no-tags ${filter[@]+"${filter[@]}"} --unshallow "$remote" "${refspecs[@]}"
