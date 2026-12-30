#!/usr/bin/env bash
# Decides whether this base autofix run repairs or is held: at most one run repairs per window
# (cmux-next-base-autofix.yml, "Once per window"). Prints run=true|false and why=... for $GITHUB_OUTPUT.
#
# A push run is held when an older run of this workflow on BRANCH, created within the last
# NEXT_BASE_AUTOFIX_WINDOW_MINUTES (default 120), repaired or is still in flight. A held run is cancelled by
# its window job, so it ends cancelled and base-autofix-since.sh passes over it: the next run that repairs
# diffs from the last successful one and so covers every held push. Runs that never count: cancelled and
# skipped ones (held runs among them), the push of this workflow's own repair commit, which repairs nothing, a
# completed run (green or red) with no repair commit pushed after it (it pushed nothing), and a run in flight for
# longer than NEXT_BASE_AUTOFIX_STUCK_MAX_MINUTES (default 90; a repair takes ~45 min), which is stuck.
# 2026-12-04: run 47336402173 ended success having pushed no repair (the base did not compile, so there was nothing
# it could repair), and the window held 7 push runs on it for 2 h; base autofix repaired nothing on feat-cmux-next
# for 3 h. The workflow's concurrency group and the in-flight hold still keep one repair at a time.
# Nor does a completed run whose main push did not finish: its autofix job has no green "The main push finished" step.
# 2026-12-26: the CI target graph job lands its own small commit within minutes, so run 51885991602, whose main push
# landed nothing in 48 min, counted as one that repaired.
# Nor does a completed run that took under NEXT_BASE_AUTOFIX_HELD_MAX_SECONDS (default 300): only its window job
# ran, so it was held and its cancel was refused. 2026-11-27: that cancel 403s whenever the job token's hour is
# spent, so held runs ended success, each held the next as "ended success", and base autofix repaired nothing
# after 01:50Z for over 7 h (run 45971956330 held on 45971940223, itself held). A repair takes ~38 min, a held run <3.
#
# Every other case runs, as before the window: a window of 0, a dispatch, a re-run (someone asked for it),
# and any GitHub read that fails (fail open). A push that changes a Cargo.toml or Cargo.lock also always runs
# (BASE_AUTOFIX_CARGO_CHANGED=true, set by the workflow from the push's head commit): a manifest change can leave
# another workspace's lock stale, and a stale lock fails every --locked cargo build on the base until cargo-locks.py
# fix commits it. 2026-11-27: #57132 added url to cmux-config and updated one lock of five; the window held every
# repair, so app-ffi-release.yml failed on each push for 65 min and the app FFI pin stopped (deploy lag 176 min).
#
#   base-autofix-window.sh RUN_ID [BRANCH]
# Env: GH_TOKEN (actions: read), GITHUB_REPOSITORY, GITHUB_EVENT_NAME, GITHUB_RUN_ATTEMPT,
#      NEXT_BASE_AUTOFIX_WINDOW_MINUTES, NEXT_BASE_AUTOFIX_HELD_MAX_SECONDS, NEXT_BASE_AUTOFIX_STUCK_MAX_MINUTES,
#      BASE_AUTOFIX_CARGO_CHANGED; BASE_AUTOFIX_WINDOW_NOW (epoch seconds, tests only).
set -uo pipefail

run_id="${1:?usage: base-autofix-window.sh RUN_ID [BRANCH]}"
branch="${2:-feat-cmux-next}"
repo="${GITHUB_REPOSITORY:-manaflow-ai/cmux}"
window="${NEXT_BASE_AUTOFIX_WINDOW_MINUTES:-}"
[[ -n "$window" ]] || window=120
held_max="${NEXT_BASE_AUTOFIX_HELD_MAX_SECONDS:-}"
[[ "$held_max" =~ ^[0-9]+$ ]] || held_max=300
stuck_max="${NEXT_BASE_AUTOFIX_STUCK_MAX_MINUTES:-}"
[[ "$stuck_max" =~ ^[0-9]+$ ]] || stuck_max=90

# The step of the workflow's autofix job that runs only when the push landed all it had (tests hold the two together).
finished_step="The main push finished"

say() { printf 'run=%s\nwhy=%s\n' "$1" "$2"; }

main_push_finished() { # <run id>: false too when the run's jobs can't be read (fail open)
  local got
  got="$(GH_TOKEN="$read_ok" gh api "repos/$repo/actions/runs/$1/jobs?per_page=100" \
    --jq ".jobs[].steps[]? | select(.name == \"$finished_step\") | .conclusion" 2>/dev/null)" || return 1
  [[ "$got" == success ]]
}

if ! [[ "$window" =~ ^[0-9]+$ ]] || [[ "$window" == 0 ]]; then
  say true "window off (NEXT_BASE_AUTOFIX_WINDOW_MINUTES=${window})"
  exit 0
fi
if [[ "${GITHUB_EVENT_NAME:-push}" != push ]]; then
  say true "event ${GITHUB_EVENT_NAME}"
  exit 0
fi
if [[ "${GITHUB_RUN_ATTEMPT:-1}" != 1 ]]; then
  say true "re-run (attempt ${GITHUB_RUN_ATTEMPT})"
  exit 0
fi
if [[ "${BASE_AUTOFIX_CARGO_CHANGED:-}" == true ]]; then
  say true "the push changes a Cargo.toml or Cargo.lock: a stale lock fails every --locked build, so it repairs now"
  exit 0
fi

now="${BASE_AUTOFIX_WINDOW_NOW:-$(date -u +%s)}"
since="$(date -u -d "@$((now - window * 60))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" || {
  say true "no clock"
  exit 0
}

# One read: this workflow's push runs on BRANCH created within the window, newest first. Each token in turn: the
# job token, then the CI pool Apps' (BASE_AUTOFIX_POOL_TOKENS, space-separated, each its own installation hour).
# 2026-11-26 20:00-23:30Z every window read but a few failed open with the job token's hour spent, so 37 repairs
# ran in 3 h instead of about 2 (about 8.7k runner-min/day of autofix, all red on base reds; run 45910636692).
url="repos/$repo/actions/workflows/cmux-next-base-autofix.yml/runs?branch=$branch&event=push&created=%3E%3D$since&per_page=100"
# The fifth field: a completed run's seconds from start to last update ("" when either time is missing). The sixth:
# when the run was created, in epoch seconds ("" when missing), so a run in flight too long reads as stuck.
took_jq='if .status == "completed" and .run_started_at and .updated_at then (.updated_at | fromdate) - (.run_started_at | fromdate) else "" end'
created_jq='if .created_at then (.created_at | fromdate) else "" end'
jq_rows=".workflow_runs[] | [.id, .status, (.conclusion // \"\"), .display_title, ($took_jq), ($created_jq)] | map(tostring) | join(\"\\u001f\")"
# read_ok is the token that read, for main_push_finished.
read_ok="" read_err="" errf="$(mktemp)"
# shellcheck disable=SC2086 # BASE_AUTOFIX_POOL_TOKENS is a space-separated list
for token in "${GH_TOKEN:-}" ${BASE_AUTOFIX_POOL_TOKENS:-}; do
  [[ -n "$token" ]] || continue
  if rows="$(GH_TOKEN="$token" gh api "$url" --jq "$jq_rows" 2>"$errf")"; then
    read_ok="$token"
    break
  fi
  read_err="$(head -n1 "$errf" | tr -d '\r' | cut -c1-120)"
done
rm -f "$errf"
if [[ -z "$read_ok" ]]; then
  say true "runs unreadable (fail open; the workflow's concurrency group still keeps one run in flight): ${read_err:-no token}"
  exit 0
fi

# The newest push run of a repair commit ("chore(next): base autofix at SHA"): a failed run created before it may have
# pushed that repair; one created after it pushed nothing. 2026-11-28: run 46113326457 failed (lib tests did not
# compile, its compile-gate push got 403, rounds hit the deadline) having pushed nothing, and the window counted it
# and held every push run for 120 min, so base autofix repaired nothing for 3 h.
newest_repair=0
while IFS=$'\x1f' read -r id _ _ title _; do
  [[ "$id" =~ ^[0-9]+$ && "$title" == "chore(next): base autofix at "* ]] && (( id > newest_repair )) && newest_repair=$id
done < <(printf '%s\n' "$rows")

# Fields split on the unit separator: a tab is whitespace to read, so an empty conclusion would vanish.
while IFS=$'\x1f' read -r id status conclusion title took created; do
  [[ -n "$id" ]] || continue
  # Only older runs hold this one: of two runs that start together, the older decides and the newer follows it.
  (( id < run_id )) || continue
  case "$title" in
    "chore(next): base autofix at "* | "chore(next): pin GhosttyKit for ghostty "*) continue ;;
  esac
  if [[ "$status" != completed ]]; then
    # Stuck in flight (a hung job, a runner that never came): it never holds the next one past the bound.
    if [[ "$created" =~ ^[0-9]+$ ]] && (( now - created > stuck_max * 60 )); then
      continue
    fi
    say false "run $id is in flight (window ${window} min)"
    exit 0
  fi
  case "$conclusion" in
    cancelled | skipped | "") continue ;;
  esac
  # Held with its cancel refused: it ended success (or failure) having repaired nothing.
  [[ "$took" =~ ^[0-9]+$ ]] && (( took < held_max )) && continue
  # A run that pushed no repair commit after it started repaired nothing, green or red: it never holds the next one.
  (( newest_repair < id )) && continue
  # That commit may be the CI target graph alone, or a part of the repair: only a main push that finished holds.
  main_push_finished "$id" || continue
  say false "run $id ended $conclusion within the last ${window} min"
  exit 0
done < <(printf '%s\n' "$rows")

say true "no run repaired within the last ${window} min"
