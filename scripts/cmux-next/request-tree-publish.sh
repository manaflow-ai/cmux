#!/usr/bin/env bash
# Gets a cmux-tui tree published when the nightly finds none for its commit.
#
# NIGHTLY 46157002388 (2026-11-28, tip 1708b0ea) failed in nightly-next-one's "Bundle the cmux-tui client":
# the tip's tree 7d08fc25c99c had no active publisher, and none of the last 300 commits had a published
# tree, so there was no fallback either. Every later nightly failed the same way for 100+ min, past the
# 30-min bound, until a person dispatched a Team-signed tree at about 01:12Z on 2026-11-29. The step only
# waited and searched; it never asked for a tree.
#
# Usage: request-tree-publish.sh <tree key> <build commit>
# Exit 0 when a publisher for <key> is now published or active (the caller then waits for it), 1 when none
# could be started. Reuses the existing paths, builds nothing itself:
#   1. cmux-tui-tree-request.yml (commit=<build commit>): re-runs the commit's own cmux-tui artifacts run
#      (cancelled or failed) when its tree is missing and no run of the same key is active. It takes a same-key
#      neighbour's run for a commit that never had one, and refuses when none has.
#   2. When no publisher of the key is active after CMUX_TUI_TREE_REQUEST_GRACE_SECONDS (default 90), one
#      dispatch of cmux-tui-artifacts.yml on feat-cmux-next (as publish-bot-head-tree.sh does), which
#      publishes the newest head's tree: the key, or a newer tree the fallback search then finds.
# Env: GH_TOKEN (actions: write), GH_TOKEN_SPARES (space-separated pool tokens with actions write, tried in turn when
# a dispatch is refused), GITHUB_REPOSITORY, CMUX_TUI_PIN_SCRIPT (tests), CMUX_TUI_TREE_REQUEST_POLL_SECONDS.
set -uo pipefail
key="${1:-}" commit="${2:-}"
[[ "$key" =~ ^[0-9a-f]{40}$ && "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "usage: request-tree-publish.sh <40-hex tree key> <40-hex commit>" >&2; exit 2; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pin="${CMUX_TUI_PIN_SCRIPT:-$here/pin-cmux-tui.sh}"
repo="${GITHUB_REPOSITORY:-manaflow-ai/cmux}"
branch=feat-cmux-next
grace="${CMUX_TUI_TREE_REQUEST_GRACE_SECONDS:-90}"
poll="${CMUX_TUI_TREE_REQUEST_POLL_SECONDS:-15}"

# dispatch WORKFLOW [ARGS...]: gh workflow run on GH_TOKEN, then on each GH_TOKEN_SPARES token. Prints gh's own
# error, never a guess: NIGHTLY 46565402781 (2026-12-01) printed "the token needs actions: write" for a job that has
# actions: write; its token had spent its rate limit (the runs reads beside it were 403 rate limit), and the
# pool's spares were never tried.
# NIGHTLY 48351372508 (2026-12-09): token 1 (github.token) was rate limited and tokens 2 and 3 (CI_POOL_TOKEN_1, _2)
# answered 401. Those secrets hold one-hour App tokens the key home re-mints every 15 min, but a job reads its
# secrets once at its start, so a job past an hour holds expired copies. A 401 token is dead for the rest of this
# script: it is skipped from then on and named in one warning (NOW's nightly failure class reads it), so it never
# costs a dispatch again. The nightly puts a token minted just before this step first among the spares.
dead_tokens=" "
dispatch() {
  local wf="$1" err tok n=0
  shift
  local -a toks=("${GH_TOKEN:-}")
  read -r -a spares < <(printf '%s\n' "${GH_TOKEN_SPARES:-}") || true
  # ${a[@]+...}: bash 3.2 (a Mac) reads an empty array under set -u as unbound.
  toks+=(${spares[@]+"${spares[@]}"})
  for tok in "${toks[@]}"; do
    n=$((n + 1))
    [[ -n "$tok" ]] || continue
    [[ "$dead_tokens" == *" $n "* ]] && continue
    if err="$(GH_TOKEN="$tok" gh workflow run "$wf" --repo "$repo" --ref "$branch" "$@" 2>&1 >/dev/null)"; then
      (( n == 1 )) || echo "request-tree: dispatched $wf on token $n of ${#toks[@]}" >&2
      return 0
    fi
    if [[ "$err" == *"HTTP 401"* || "$err" == *"Bad credentials"* ]]; then
      dead_tokens+="$n "
      echo "::warning title=CI token expired (HTTP 401)::request-tree: token $n of ${#toks[@]} answered HTTP 401 Bad credentials (an expired or revoked App token; a CI_POOL_TOKEN_* secret read at job start expires after 1 h); skipped for the rest of this step"
      continue
    fi
    echo "request-tree: the dispatch of $wf on token $n of ${#toks[@]} failed: $(tr '\n' ' ' < <(printf '%s\n' "$err") | cut -c1-240)" >&2
  done
  return 1
}

published() { env -u CMUX_TUI_TREE_KEY bash "$pin" verify-key "$key" >/dev/null 2>&1; }
active() { local p; p="$(bash "$pin" active-publisher "$key" 2>/dev/null)" || return 1; [[ -n "$p" && "$p" != unknown ]]; }

if published; then echo "request-tree: tree $key is published; nothing to request"; exit 0; fi
if active; then echo "request-tree: a cmux-tui artifacts run is publishing tree $key; not dispatching"; exit 0; fi

# cmux-tui-tree-request.yml refuses a commit that is not on feat-cmux-next (that run holds the R2 publish
# credentials) and its refusal is a red run on the branch: run 47108407086 (2026-12-03) was a proof-build
# nightly's merge commit 83ea16b58b3a ("proof build: #73718 with #73687"), and the base-red board carried
# "cmux-tui tree request" for it. Such a commit skips the request and goes straight to the branch dispatch.
# An unanswered compare (rate limit, network) keeps the request: the workflow still decides.
on_branch() {
  local st
  st="$(gh api "repos/$repo/compare/$branch...$commit" --jq .status 2>/dev/null)" || return 0
  [[ "$st" == identical || "$st" == behind || -z "$st" ]]
}

if on_branch; then
  echo "request-tree: tree $key of ${commit:0:12} is not published and nothing publishes it; requesting it (cmux-tui-tree-request.yml)" >&2
  dispatch cmux-tui-tree-request.yml -f commit="$commit" \
    || echo "request-tree: no token could dispatch cmux-tui-tree-request.yml (errors above)" >&2
else
  echo "request-tree: ${commit:0:12} is not on $branch; cmux-tui-tree-request.yml would refuse it, so not requesting it" >&2
  grace=0
fi

deadline=$(( $(date +%s) + grace ))
while (( $(date +%s) < deadline )); do
  if published || active; then echo "request-tree: tree $key is published or has an active publisher now"; exit 0; fi
  sleep "$poll"
done

echo "request-tree: still no publisher of tree $key; dispatching cmux-tui-artifacts.yml on $branch" >&2
if dispatch cmux-tui-artifacts.yml; then
  echo "request-tree: dispatched cmux-tui-artifacts.yml on $branch for tree $key of ${commit:0:12}"
  exit 0
fi
echo "request-tree: no token could dispatch cmux-tui-artifacts.yml on $branch (errors above)" >&2
exit 1
