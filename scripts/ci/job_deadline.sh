#!/bin/bash
# This job's deadline for bash rate-limit waits: the shell twin of job_deadline.py (read its doc).
#
#   source scripts/ci/job_deadline.sh
#   job_deadline_fits WANT [WHAT [RESET_EPOCH]] || exit 1
#                         0 when a WANT-second wait ends ${JOB_DEADLINE_LEAVE_SECONDS:-90}s before
#                         the job's deadline (or none is known); else prints a named ::error giving
#                         the reset time and returns 1, and the caller gives up instead of sleeping
#                         into the runner's kill
#   job_deadline_epoch    prints the epoch second the job ends, or nothing when unknown
#   bash scripts/ci/job_deadline.sh --set MINUTES
#                         records JOB_END_EPOCH (now + MINUTES, the job's timeout-minutes) in
#                         $GITHUB_ENV for the job's later steps; a job that already has one keeps it
# Runs on macOS's bash 3.2 (date -u -r there, date -u -d on Linux).

# The gh-budget-wait ledger directory, this job's alone (gh_budget_wait.sh's ledger_dir; job_deadline.py ledger_dir):
# a self-hosted runner can keep $RUNNER_TEMP across jobs, and an earlier job's deadline there cut a later job.
job_deadline_ledger_dir() {
  local ledger_job="${RUNNER_TRACKING_ID:-${GITHUB_RUN_ID:+$GITHUB_RUN_ID-${GITHUB_RUN_ATTEMPT:-1}-${GITHUB_JOB:-}}}"
  echo "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/gh-budget-wait${ledger_job:+/job-$ledger_job}"
}

job_deadline_epoch() {
  local best="" at
  for at in "${JOB_END_EPOCH:-}" "$(h="${GH_HTTP_DEADLINE_AT:-}"; echo "${h%%.*}")" \
    "$(l="$(cat "$(job_deadline_ledger_dir)/deadline" 2>/dev/null)"; case "$l" in ('' | *[!0-9]*) ;; (*) [ "$l" -gt "$(date +%s)" ] && echo "$l" ;; esac)"; do
    case "$at" in '' | *[!0-9]*) continue ;; esac
    if [ -z "$best" ] || [ "$at" -lt "$best" ]; then best="$at"; fi
  done
  [ -z "$best" ] || echo "$best"
}

job_deadline_hhmm() {
  date -u -d "@$1" +%H:%MZ 2>/dev/null || date -u -r "$1" +%H:%MZ 2>/dev/null || echo "epoch $1"
}

job_deadline_fits() {
  local want="${1:-0}" what="${2:-a GitHub API call}" reset="${3:-}" leave="${JOB_DEADLINE_LEAVE_SECONDS:-90}"
  local end now room
  end="$(job_deadline_epoch)"
  [ -n "$end" ] || return 0
  case "$want" in '' | *[!0-9]*) want=0 ;; esac
  now="$(date +%s)"
  room=$((end - leave - now))
  [ "$want" -gt "$room" ] || return 0
  case "$reset" in '' | *[!0-9]*) reset=$((now + want)) ;; esac
  [ "$room" -ge 0 ] || room=0
  echo "::error title=GitHub rate limit::$what: rate-limited until $(job_deadline_hhmm "$reset"); not waiting ${want}s, since the job ends at $(job_deadline_hhmm "$end") (JOB_END_EPOCH, ${room}s of room with ${leave}s kept). Rerun after $(job_deadline_hhmm "$reset")." >&2
  return 1
}

if [ "${BASH_SOURCE[0]}" = "$0" ] && [ "${1:-}" = "--set" ]; then
  case "${2:-}" in
    '' | *[!0-9]*) echo "::warning title=Job deadline::--set wants the job's timeout-minutes, got '${2:-}'" >&2; exit 0 ;;
  esac
  if [ -n "${JOB_END_EPOCH:-}" ]; then echo "JOB_END_EPOCH already set ($JOB_END_EPOCH)"; exit 0; fi
  end=$(($(date +%s) + $2 * 60))
  [ -z "${GITHUB_ENV:-}" ] || echo "JOB_END_EPOCH=$end" >>"$GITHUB_ENV"
  echo "rate-limit waits in this job end before $(job_deadline_hhmm "$end") (JOB_END_EPOCH, the job's ${2}-minute limit)"
fi
