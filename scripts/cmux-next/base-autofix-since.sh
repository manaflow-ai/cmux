#!/usr/bin/env bash
# Prints the commit the base autofix diffs from: the head of the newest run on BRANCH
# whose autofix job landed its repairs and made its own Mac exports.
#
# Any completed run counts, not only successful ones: the marker is the proof, written only when the
# autofix job and every exports job it used succeeded. Requiring the whole run green let one unrelated
# red (the GhosttyKit pin, a Mac runner missing ~/.bun/bin) pin the start at 2026-11-27 11:50Z, so every
# later run repaired all areas (clippy over 238 crates, 28 min), lost the race to the next push, and
# ended red itself (run 46214877420, 2026-11-29).
# Such a run's autofix job uploads the `base-autofix-own-exports` marker
# artifact (cmux-next-base-autofix.yml). A run that left its exports to another run's queued or running
# Mac job (base-autofix-mac-busy.sh) ends green with its "Mac exports deferred" job but exported nothing,
# and uploads no marker, so the next run reaches past it and its changes stay in range; so does the run of
# this workflow's own repair push, whose jobs all skip (cmux-next-base-autofix.yml, No loop), and the run
# its batch window job held (Once per window) when the cancel did not take: its autofix job skips.
#
# One listing, the markers: each names its run's branch and head commit. The runs listing it replaced read
# the newest 30 completed runs, and a run superseded while it waits ends completed/cancelled too: on
# 2026-11-29 the page held 29 of them and 1 failure, so the marker run (46197053838, 11-28 22:51Z) was past
# it, nothing printed, and every run repaired all areas cold (run 46301641807: clippy past its budget, the
# acpmux bless 34 min, cancelled at 50 min), so none landed a marker. Reading each run's jobs instead cost
# one GITHUB_TOKEN call per run (2026-11-22: 31 calls, twice a run, to print nothing).
#
# Prints nothing when no run qualifies or GitHub can't be read; the caller then runs every repair. A
# missing marker (one that expired, or a run from before the marker) only widens the range the same way.
set -uo pipefail

branch="${1:-feat-cmux-next}"
repo="${GITHUB_REPOSITORY:-manaflow-ai/cmux}"
marker="base-autofix-own-exports"

# Newest first. An expired marker still names its run: the proof is that it was written, not its files.
# A refused call (rate limit, 403) still writes its JSON error body to stdout and exits 1; printing that
# handed it to git as a commit ("fatal: invalid refspec '{'", run 48434772571). Only a read that succeeded
# prints, and only one token.
if head="$(gh api "repos/$repo/actions/artifacts?name=$marker&per_page=100" \
  --jq "[.artifacts[] | select(.workflow_run.head_branch == \"$branch\") | .workflow_run.head_sha][0] // empty" 2>/dev/null)" \
  && [[ "$head" =~ ^[[:alnum:]]+$ ]]; then
  printf '%s\n' "$head"
fi
exit 0
