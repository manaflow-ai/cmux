#!/usr/bin/env bash
# ask-golden-tree.sh --repo OWNER/REPO [--promoted SHA]
#
# Asks cmux-tui-tree-request.yml for the cmux-tui tree of the golden commit (refs/golden/compile) while that commit
# waits for promotion. request-nightly-next.sh runs it once per tick, for the tip.
#
# Why (2026-12-06): the tick promotes only a commit with both a published cmux-tui tree and a green
# nightly-golden/compile. The tree build and the golden compile each keep one run and one pending, and a newer push
# replaces the pending one, so on a busy branch they settled on different commits: nightly-next stayed at 5e1a0f8d
# from 10:03Z while 168 commits waited (162 refused, 154 for their tree). The golden compile asks for its commit's
# tree after a green verdict (nightly-golden-compile.yml), but that request starts nothing while the commit's own
# push run is still active, and that run can still be replaced or fail. This repeats the ask each tick until the
# commit is promoted, at most once per ASK_GOLDEN_TREE_GAP_MIN (default 15) per commit.
#
# cmux-tui-tree-request.yml starts nothing for a published tree or one already building, and its run title names
# the commit, so a run for the same commit that is active or recent is read from the run list. Any read failure
# asks nothing (one line says why). Exit 0 always: the tick's promotion never depends on this ask.
set -uo pipefail

repo="" promoted=""
while (($#)); do
  case "$1" in
    --repo) repo="${2:-}"; shift 2 ;;
    --promoted) promoted="${2:-}"; shift 2 ;;
    *) echo "ask-golden-tree: unknown argument $1" >&2; exit 0 ;;
  esac
done
[[ -n "$repo" ]] || { echo "ask-golden-tree: --repo is required" >&2; exit 0; }

say() { echo "golden tree: $*"; }

golden="$(gh api "repos/$repo/git/ref/golden/compile" --jq '.object.sha' 2>/dev/null)" || golden=""
if ! [[ "$golden" =~ ^[0-9a-f]{40}$ ]]; then
  say "refs/golden/compile could not be read; not asking"
  exit 0
fi
if [[ "$promoted" =~ ^[0-9a-f]{40}$ ]]; then
  status="$(gh api "repos/$repo/compare/$promoted...$golden" --jq '.status' 2>/dev/null)" || status=""
  case "$status" in
    ahead) ;;
    identical|behind) say "${golden:0:12} is already on nightly-next; not asking"; exit 0 ;;
    *) say "could not compare ${golden:0:12} with nightly-next ${promoted:0:12}; not asking"; exit 0 ;;
  esac
fi

gap_min="${ASK_GOLDEN_TREE_GAP_MIN:-15}"
[[ "$gap_min" =~ ^[0-9]+$ ]] || gap_min=15
# The newest tree-request run whose title names this commit: "status created_at", or nothing.
if ! last="$(gh api "repos/$repo/actions/workflows/cmux-tui-tree-request.yml/runs?event=workflow_dispatch&per_page=50" \
    --jq "[.workflow_runs[] | select((.display_title // \"\") | contains(\"$golden\"))][0] | if . == null then \"\" else \"\\(.status) \\(.created_at)\" end" 2>/dev/null)"; then
  say "the tree-request runs could not be read; not asking"
  exit 0
fi
if [[ -n "$last" ]]; then
  last_status="${last%% *}" last_at="${last#* }"
  if [[ "$last_status" != completed ]]; then
    say "a tree request for ${golden:0:12} is $last_status; not asking again"
    exit 0
  fi
  if last_s="$(date -u -d "$last_at" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$last_at" +%s 2>/dev/null)"; then
    age_min=$(( ($(date -u +%s) - last_s) / 60 ))
    if (( age_min < gap_min )); then
      say "the last tree request for ${golden:0:12} was ${age_min} min ago (gap ${gap_min} min); not asking again"
      exit 0
    fi
  fi
fi

if gh workflow run cmux-tui-tree-request.yml --repo "$repo" --ref feat-cmux-next -f commit="$golden" >/dev/null 2>&1; then
  say "asked cmux-tui-tree-request.yml for ${golden:0:12}'s tree (golden, not yet on nightly-next)"
else
  say "could not dispatch cmux-tui-tree-request.yml for ${golden:0:12}"
fi
exit 0
