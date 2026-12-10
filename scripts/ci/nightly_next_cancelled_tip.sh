#!/bin/bash
# Re-run the nightly-next tip's nightly when its newest run ended cancelled, or failed waiting for a
# cmux-tui client that is published now.
#
# The tick requests a promotion only for a commit that is not on nightly-next yet,
# so a tip whose run was cancelled was never built again: the owned-pool rescue
# cancelled run 40340830337 (e22f9384) at 2026-10-26 14:36Z to move a queued job,
# lost the re-run to a rate limit, and the tick then logged "already on
# nightly-next" every half hour. A nightly is never cancelled on purpose once
# started (a newer tip builds alongside it), so a cancelled tip run is one to
# finish: its failed and cancelled jobs are re-run, at most MAX_ATTEMPTS attempts
# in all.
#
# A re-run of failed jobs keeps pick-nightly-build-runner's outputs from the
# earlier attempt, so its jobs take that pick's Blacksmith label (nightly.yml takes
# the owned pick only when it was made for the run's own attempt). That is right
# after a refusal, and wrong when the earlier attempt's label was in outage: a job
# of the cancelled attempt that ended cancelled or failed with no runner ever
# assigned, on a picked macOS label (glaeda-* or blacksmith-*-macos-*), never got a
# machine there. Then pick-nightly-build-runner is re-run instead (GitHub re-runs a
# job and every job that needs it), so the picker chooses fresh (an idle owned Mac,
# else a moving Blacksmith label) rather than queueing on the same dead label. That
# is done only when scripts/ci/nightly_repick.py (owned_pool_rescue.repick_job(), the
# rescue's own rule) finds it safe: every failed job needs the picker, and a finished
# job it would build again uploads only with `overwrite: true`. A whole re-run is never
# sent: it would repeat jobs whose fixed-name uploads then fail. Otherwise, or if a
# read fails, the failed jobs are re-run as before.
#
# A tip whose newest run ended failure is re-run the same way in one case: a job failed at its
# "Bundle the cmux-tui client" step (the build waited for the commit's cmux-tui client and the
# wait ran out): it builds that client when published now, else the tree-miss fallback (RFD 0021). Run 46654549333 (f0fd1fc7,
# 2026-12-01) failed after a 30 minute wait while the artifacts run lost a runner; the artifacts
# re-run published the client 50 minutes later, and every tick then logged "newest run ended
# failure" and built nothing. Any other failure, or a client still unpublished, is left alone.
#
# A run whose build-nightly-app failed on a compile error (scripts/ci/nightly_compile_red.py) is not re-run at
# all: its commit cannot compile, and only a newer landing can fix that.
#
#   nightly_next_cancelled_tip.sh REPO
# CMUX_TUI_PIN_BASE is where client manifests are published (default https://files.cmux.com/cmux-tui).
# Needs gh (GH_TOKEN with actions: write) and git with an `origin` for REPO.
set -euo pipefail

repo="${1:?usage: nightly_next_cancelled_tip.sh OWNER/REPO}"
max_attempts="${MAX_ATTEMPTS:-3}"

line="$(git ls-remote origin refs/heads/nightly-next)"
tip="${line%%[[:space:]]*}"
[[ "$tip" =~ ^[0-9a-f]{40}$ ]] || { echo "nightly-next tip: unreadable; nothing to check"; exit 0; }

# The tip's runs of nightly.yml, newest first: id, status, conclusion, attempt, event. A run of any event that is
# not finished is a build of the tip (a loop retry is a workflow_dispatch run). Only push runs are re-run, and only
# they decide: a loop retry that yielded to a same-commit sibling (resolve-leave-build-slot.sh,
# nightly_next_same_sha_run.py --building) ends success with nothing built. Run 48414249604 (2026-12-09) yielded
# so at 22:15Z; its sibling push run 48409134344 then failed waiting for the arm64 cmux-tui tree, its retry job died
# before it could dispatch, and with the push-only list this step saw nothing to do: no NIGHTLY published.
runs="$(gh api "repos/$repo/actions/workflows/nightly.yml/runs?branch=nightly-next&head_sha=$tip&per_page=20" \
  --jq '.workflow_runs | sort_by(.id) | reverse | .[] | "\(.id) \(.status) \(.conclusion // "-") \(.run_attempt) \(.event)"')"
if [[ -n "$runs" ]] && grep -qv ' completed ' <<<"$runs"; then
  echo "nightly-next tip ${tip:0:12}: a nightly run is building"
  exit 0
fi
runs="$(awk '$5 == "" || $5 == "push"' <<<"$runs")"
if [[ -z "$runs" ]]; then
  echo "nightly-next tip ${tip:0:12}: no nightly run yet"
  exit 0
fi
read -r id _ conclusion attempt _ <<<"$(head -n1 <<<"$runs")"
if [[ "$conclusion" != cancelled && "$conclusion" != failure ]]; then
  echo "nightly-next tip ${tip:0:12}: newest run $id ended $conclusion"
  exit 0
fi
if (( attempt >= max_attempts )); then
  echo "::warning title=nightly-next tick::the tip ${tip:0:12}'s run $id ended $conclusion on attempt $attempt of $max_attempts; not re-run again"
  exit 0
fi

# Jobs of that attempt that ended with no runner on a picked macOS label: name<TAB>labels.
unserved_filter='select((.conclusion == "cancelled" or .conclusion == "failure") and ((.runner_name // "") == "")) | select(any(.labels[]; test("^(glaeda-|blacksmith-[0-9]+vcpu-macos-)"))) | "\(.name)\t\(.labels | join(","))"'
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
unserved=""
jobs_file=""
if gh api --paginate "repos/$repo/actions/runs/$id/attempts/$attempt/jobs?per_page=100" --jq '.jobs[]' >"$scratch/jobs"; then
  unserved="$(jq -r "$unserved_filter" "$scratch/jobs")" || unserved=""
  jobs_file="$scratch/jobs"
elif [[ "$conclusion" == cancelled ]]; then
  echo "nightly-next tip ${tip:0:12}: could not read attempt $attempt's jobs; re-running its failed jobs"
fi

# A failed run is re-run only when it failed waiting for the commit's cmux-tui client and that client
# is published now: the same commit then builds. A read that fails leaves the run for the next tick.
if [[ "$conclusion" == failure ]]; then
  waited=""
  if [[ -n "$jobs_file" ]]; then
    waited="$(jq -r 'select(.conclusion == "failure") | select(any(.steps[]?; .conclusion == "failure" and .name == "Bundle the cmux-tui client")) | .name' "$jobs_file" | head -n1)" || waited=""
  fi
  if [[ -z "$waited" ]]; then
    echo "nightly-next tip ${tip:0:12}: newest run $id ended failure, not at the cmux-tui client step; not re-run"
    exit 0
  fi
  manifest="$(curl -fsS --max-time 20 --retry 2 "${CMUX_TUI_PIN_BASE:-https://files.cmux.com/cmux-tui}/$tip/manifest.json" 2>/dev/null)" || manifest=""
  # The commit's own client still unpublished is no reason to leave the tip unbuilt: per RFD 0021 (option 4) the
  # re-run's bundle step takes the tree-miss fallback (an older client that serves the contract) instead of
  # waiting out the same tree, so the tip publishes. MAX_ATTEMPTS above still bounds the re-runs.
  if jq -e --arg commit "$tip" '.commit == $commit and ((.binaries["cmux-tui-aarch64-apple-darwin"] // "") | test("^[0-9a-f]{64}$"))' <<<"$manifest" >/dev/null 2>&1; then
    echo "nightly-next tip ${tip:0:12}: run $id failed waiting for the cmux-tui client ($waited), and the client is published now"
  else
    echo "nightly-next tip ${tip:0:12}: run $id failed waiting for the cmux-tui client ($waited), still unpublished; the re-run takes the tree-miss fallback (RFD 0021)"
  fi
fi

# A run whose build failed to compile (a swiftc error, xcodebuild exit 65) is never re-run: the same commit
# compiles the same source and fails the same way, burning a Mac each time (run 40989498281, 00c873b5, was
# re-run to attempt 4 on 2026-10-30). The promotion below asks for the next landing, which carries the fix.
# scripts/ci/nightly_compile_red.py applies the owned-pool rescue's rule (it reads older attempts when this
# one never ran the build); a failed read prints nothing, so the run stays retryable.
red="$(python3 "$(dirname "$0")/nightly_compile_red.py" "$repo" "$id" "$attempt" ${jobs_file:+"$jobs_file"})" || red=""
if [[ -n "$red" ]]; then
  echo "::warning title=nightly-next tick::the tip ${tip:0:12}'s run $id is not re-run: $red; the next landing builds instead"
  exit 0
fi
# The picker job to re-run, when nightly.yml at the tip says that is safe.
picker=""
if [[ -n "$unserved" ]]; then
  if gh api "repos/$repo/contents/.github/workflows/nightly.yml?ref=$tip" --jq .content | base64 -d >"$scratch/nightly.yml"; then
    picker="$(python3 "$(dirname "$0")/nightly_repick.py" "$scratch/nightly.yml" "$scratch/jobs" 2>"$scratch/why")" || picker=""
    [[ "$picker" =~ ^[0-9]+$ ]] || picker=""
  else
    echo "nightly.yml at the tip could not be read" >"$scratch/why"
  fi
fi

# The reads above may have waited out a rate limit, and a rescue may have re-run the run
# meanwhile: re-read it right before the re-run, and send the re-run with no wrapper
# retries (gh_budget_wait.sh), so a stale decision is never sent. A refused re-run fails
# this step; the next tick decides again from fresh state.
now="$(gh api "repos/$repo/actions/runs/$id" --jq '"\(.status) \(.conclusion // "-") \(.run_attempt)"')"
if [[ "$now" != "completed $conclusion $attempt" ]]; then
  echo "nightly-next tip ${tip:0:12}: run $id changed to '$now' since it was read; not re-run"
  exit 0
fi
if [[ -n "$unserved" ]]; then
  first="$(head -n1 <<<"$unserved")"
  if [[ -n "$picker" ]]; then
    if GH_BUDGET_WAIT_ATTEMPTS=1 gh api -X POST "repos/$repo/actions/jobs/$picker/rerun" >/dev/null; then
      echo "::notice title=nightly-next tick::the tip ${tip:0:12}'s run $id ended $conclusion (attempt $attempt) with ${first%%$'\t'*} never served on ${first#*$'\t'}; re-ran pick-nightly-build-runner and every job that needs it, so the runner picker chooses fresh"
      exit 0
    fi
    # Refused: the failed jobs below. If the job re-run did start, the run is no longer
    # finished and GitHub refuses that re-run in turn.
    echo "nightly-next tip ${tip:0:12}: the re-run of pick-nightly-build-runner was refused; re-running the failed jobs"
  else
    echo "nightly-next tip ${tip:0:12}: ${first%%$'\t'*} was never served on ${first#*$'\t'}, but the picker is not re-run ($(head -n1 "$scratch/why" 2>/dev/null)); re-running the failed jobs"
  fi
fi
GH_BUDGET_WAIT_ATTEMPTS=1 gh run rerun "$id" --failed -R "$repo"
echo "::notice title=nightly-next tick::the tip ${tip:0:12}'s run $id ended $conclusion (attempt $attempt); re-ran its failed and cancelled jobs"
