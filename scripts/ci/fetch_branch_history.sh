#!/usr/bin/env bash
# Fetch one branch's full history, without blobs, into a checkout that actions/checkout left shallow.
#
#   scripts/ci/fetch_branch_history.sh [branch=feat-cmux-next] [repo dir=.]
#
# actions/checkout with fetch-depth: 0 fetches +refs/heads/* and +refs/tags/* (80,000+ refs here). On
# 2026-11-23 that fetch stalled under 1000 B/s and died "bad pack header" on all three of checkout's tries
# in browser-host release (jobs 137965629300, 137939822556, 137925913638), the Cloudflare relay plan
# (137746568589) and the web bundle publish (137969522125). A job that needs ancestry checks out the tip
# (the default depth 1) and calls this: one branch, --no-tags, blob:none (blob:none, not tree:0: git
# 2.55/2.56 aborts in pack-objects on a treeless --unshallow, run 43863985334), three tries.
#
# FETCH_ALSO (space-separated commit ids) rides the same fetch, and FETCH_AUTH_HEADER (an http extraheader value)
# goes on that one command line, never into .git/config. cmux ios verify fetched the branch, then the PR head in a
# second authenticated fetch: two negotiations with github.com over the same history, 35 s + 31 s of a 166 s job
# (20 jobs, 2026-12-01 01:4xZ), ~2,000 jobs a day. One fetch carries both.
set -euo pipefail
branch="${1:-feat-cmux-next}"
dir="${2:-.}"
also=()
for c in ${FETCH_ALSO:-}; do
  [[ "$c" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::FETCH_ALSO: not a commit id: $c" >&2; exit 2; }
  also+=("$c")
done
auth=()
if [ -n "${FETCH_AUTH_HEADER:-}" ]; then auth=(-c "http.https://github.com/.extraheader=$FETCH_AUTH_HEADER"); fi
# actions/checkout's depth-1 fetch marks the tip it fetched as a shallow boundary even in a reused pool
# workspace that already holds the branch's full history, so every later job saw a shallow repository and
# re-downloaded all of it with --unshallow (cmux ios verify on the fleet Macs: 17-74 s of a ~100 s job,
# ~1,600 jobs a day). A boundary whose parent commits are all here is stale: a pack arrives with its
# ancestry down to the boundaries listed then, so dropping it leaves the history as complete as it was.
# GIT_NO_LAZY_FETCH keeps the presence check from fetching a missing parent from the promisor remote.
drop_stale_shallow() {
  local file kept s p missing
  file="$(git -C "$dir" rev-parse --absolute-git-dir)/shallow"
  [ -s "$file" ] || return 0
  kept=()
  while read -r s; do
    [ -n "$s" ] || continue
    missing=no
    GIT_NO_LAZY_FETCH=1 git -C "$dir" cat-file -e "$s^{commit}" 2>/dev/null || missing=yes
    while [ "$missing" = no ] && read -r p; do
      GIT_NO_LAZY_FETCH=1 git -C "$dir" cat-file -e "$p^{commit}" 2>/dev/null || { missing=yes; break; }
    done < <(GIT_NO_LAZY_FETCH=1 git -C "$dir" cat-file commit "$s" 2>/dev/null | sed -n '/^$/q; s/^parent //p')
    if [ "$missing" = yes ]; then kept+=("$s"); fi
  done < "$file"
  if [ "${#kept[@]}" -eq 0 ]; then
    rm -f "$file"
  else
    printf '%s\n' "${kept[@]}" > "$file"
  fi
  echo "shallow boundaries whose parents are missing: ${#kept[@]} (an incremental fetch when 0)" >&2
}
drop_stale_shallow
# A reused pool workspace can hold full history already, and --unshallow refuses a complete repository.
# macOS bash 3.2 calls an empty "${unshallow[@]}" unbound under set -u (cmux ios verify run 46415243938): hence the + guard.
unshallow=()
if [ "$(git -C "$dir" rev-parse --is-shallow-repository)" = true ]; then unshallow=(--unshallow); fi
for try in 1 2 3; do
  if git -C "$dir" ${auth[@]+"${auth[@]}"} -c protocol.version=2 fetch --no-tags --no-recurse-submodules --filter=blob:none ${unshallow[@]+"${unshallow[@]}"} origin \
    "+refs/heads/$branch:refs/remotes/origin/$branch" ${also[@]+"${also[@]}"}; then
    exit 0
  fi
  echo "fetch of $branch's history: try $try failed; retrying" >&2
  sleep $((try * 15))
  # A failed --unshallow can leave the repository complete; recheck before the next try.
  unshallow=()
  if [ "$(git -C "$dir" rev-parse --is-shallow-repository)" = true ]; then unshallow=(--unshallow); fi
done
echo "::error::could not fetch $branch's history after three tries" >&2
exit 1
