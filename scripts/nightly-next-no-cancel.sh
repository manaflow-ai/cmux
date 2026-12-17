#!/usr/bin/env bash
# Stopgap for the nightly-next supersede pass. Remove it once ci-infra/stable carries cmux-infra
# 47bcc9d9 (point the workflow step back at the supersede script directly).
#
# The overlaid supersede script still cancels a run whose nightly-next-build has started, so each
# new nightly-next push cancelled the running build. This wrapper lists the other in-progress
# nightly.yml runs on nightly-next. When one has a started nightly-next-build (in_progress, or
# completed with any conclusion except skipped or cancelled), the pass runs dry: it logs what it
# would cancel and cancels nothing. A read error also means dry: a missed supersede costs one
# queued run, a wrong cancel costs a build.
#
# It lives at the top of scripts/ because the supersede job's sparse checkout (scripts/ci, cone
# mode) also checks out files directly under scripts/, and scripts/ci itself is overlaid.
set -uo pipefail

repo=${GITHUB_REPOSITORY:?}
run_id=${GITHUB_RUN_ID:?}
supersede=${NIGHTLY_NEXT_SUPERSEDE_SCRIPT:-scripts/ci/nightly-steps/inline-22-cancel-older-queued-nightly-ne.sh}
started_jq='.jobs[] | select(.name == "nightly-next-build" and (.status == "in_progress" or (.status == "completed" and (.conclusion | IN("skipped", "cancelled") | not)))) | .id'

keep=""
if runs=$(gh api "repos/$repo/actions/workflows/nightly.yml/runs?branch=nightly-next&status=in_progress&per_page=50" --jq '.workflow_runs[].id'); then
  for r in $runs; do
    [ "$r" = "$run_id" ] && continue
    if ! started=$(gh api "repos/$repo/actions/runs/$r/jobs?filter=latest&per_page=100" --paginate --jq "$started_jq"); then
      keep="could not read the jobs of run $r"; break
    fi
    if [ -n "$started" ]; then
      keep="run $r has a started nightly-next-build"; break
    fi
  done
else
  keep="could not list in-progress nightly-next runs"
fi

if [ -n "$keep" ] && [ "${NIGHTLY_NEXT_SUPERSEDE_QUEUED:-on}" != off ]; then
  echo "$keep: this supersede pass only logs (dry)"
  export NIGHTLY_NEXT_SUPERSEDE_QUEUED=dry
fi
exec bash "$supersede"
