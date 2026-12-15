#!/bin/bash
# gh, except that a GitHub API rate-limit refusal waits for the budget to reset
# and tries again instead of failing the job.
#
# Every workflow shares one installation budget an hour. When something else has
# spent it, a nightly's publish path used to fail on its next gh call and throw a
# finished, signed build away (2026-10-26: run 40298250989 failed in
# legacy-identity-target's feed compare and in the daemon attestation). Waiting
# for the reset relaxes nothing: the same call runs, with the same token, later.
#
#   gh_budget_wait.sh --install [--job-minutes N]
#                                    put this wrapper first on PATH as `gh` for the
#                                    rest of the job (GITHUB_PATH); every later gh
#                                    call, scripts' included, goes through it. N is
#                                    the job's timeout-minutes: no wait runs past it
#   gh_budget_wait.sh --reserve N    wait (once, bounded) until the core budget has
#                                    at least N calls left; never fails
#   gh_budget_wait.sh --backoff TRY [WHAT]
#                                    wait (once, bounded) after try TRY of a call
#                                    made outside gh (an action) failed; never fails
#   gh_budget_wait.sh --backoff-probe TRY PROBE [WHAT]
#                                    as --backoff, but waits until GitHub stops
#                                    refusing PROBE (a gh api path on the same API
#                                    as the refused call) for the rate limit, for
#                                    the reset each refusal names; never fails
#
# A refused call is tried at most GH_BUDGET_WAIT_ATTEMPTS times (default 6), and
# one job waits at most GH_BUDGET_WAIT_MAX_SECONDS in all (default 3600, the
# longest a reset can be away); each wait is logged. Reading /rate_limit costs
# nothing. A refused request did nothing on GitHub's side, so retrying a write is
# safe. Standard input is replayed only when the call reads it (`--input -`,
# `@-`, `-F -`); otherwise it is left alone for the caller. With GH_TOKEN_SPARE set (a
# token with its own limit), the first refusal moves the call to it at once, with no wait.
# GH_TOKEN_SPARES (whitespace-separated tokens, each another App installation's pool) are
# the pools after it: a refused pool hands the call to the next one not yet refused, in
# order, and only when every pool has refused does the call wait for a reset (then the
# rotation starts over). A rate limit on one pool never fails a call while another has room.
# A request that never reached GitHub (a TLS handshake timeout, a failed dial or DNS lookup:
# run 44154643146's nightly-loop restart died on one) is tried again the same way, after 15,
# 30, 60, then 120 s; a failure after the request went out (a reset, a read timeout) is not,
# since a dispatch may already have run. A dispatch GitHub answers with a 5xx "could not create
# workflow dispatch event" did not run either, so it is tried again the same way.
# Runs on macOS's bash 3.2.

REAL_GH=gh # --install writes the real gh's path here

set -u

# A loop of gh wrappers ends here. 2026-12-15, a CI host: two wrappers that each named the other as the real gh nested one
# `gh` call to ~53,000 bash processes, the runner group OOM-looped and sshd hung. A real call nests at most a few
# wrappers (this one, gh_budget_wait.sh or gh_app_token.sh, gh's own credential helper), so past 12 it is a loop.
if [ "${1:-}" != "--install" ]; then
  _gh_depth="${CMUX_GH_WRAPPER_DEPTH:-0}"
  case "$_gh_depth" in '' | *[!0-9]*) _gh_depth=0 ;; esac
  if [ "$_gh_depth" -ge 12 ]; then
    echo "::error title=gh wrapper loop::$0 is nested $_gh_depth gh wrappers deep (REAL_GH=$REAL_GH); not calling gh" >&2
    exit 70
  fi
  export CMUX_GH_WRAPPER_DEPTH=$((_gh_depth + 1))
fi

# The ledger is this job's alone: a self-hosted runner can keep $RUNNER_TEMP across jobs (2026-12-03: an
# earlier job's 08:31Z deadline left in it cut RFD 0135 gates (move) at 09:30Z, run 47076421035), so the
# directory is keyed by the runner's per-job RUNNER_TRACKING_ID (else run, attempt and job). job_deadline.py
# ledger_dir() is the same; tests/test_job_deadline_ledger_scoped.py holds every copy to it.
ledger_job="${RUNNER_TRACKING_ID:-${GITHUB_RUN_ID:+$GITHUB_RUN_ID-${GITHUB_RUN_ATTEMPT:-1}-${GITHUB_JOB:-}}}"
ledger_dir="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/gh-budget-wait${ledger_job:+/job-$ledger_job}"
max_total="${GH_BUDGET_WAIT_MAX_SECONDS:-3600}"
# Seconds a wait leaves before the job's deadline, for the call itself and the steps after it.
leave="${GH_BUDGET_WAIT_LEAVE_SECONDS:-90}"
attempts="${GH_BUDGET_WAIT_ATTEMPTS:-6}"
throttled='rate limit exceeded|secondary rate limit|abuse detection|too many requests|HTTP 429'
# Go's net/http errors for a request that was never sent.
unsent='net/http: TLS handshake timeout|dial tcp'
# GitHub's own answer that a dispatch did not run (run 45776501690's wake-nightly-next-tick died on one
# HTTP 500 after its spare-token move): nothing was dispatched, so trying again cannot run it twice.
unsent="$unsent|could not create workflow dispatch event: HTTP 5[0-9][0-9]"
# GitHub could not read the workflow file to start the run (run 45798252585's dispatch-published-in: "HTTP 422:
# Invalid Argument - failed to parse workflow: failed to fetch workflow: getting blob contents: twirp error
# resource_exhausted: gitmon refuses to schedule us"): its own storage was throttled, nothing was dispatched.
unsent="$unsent|could not create workflow dispatch event: HTTP 422: .*twirp error resource_exhausted"

# No ledger yet is nothing waited; one that cannot be read or parsed counts as the whole
# budget spent (fail closed: an earlier step's waits are unknown).
# One `gh-refused` line per rate-limit refusal, every try, so refused calls an hour can be counted
# from job logs (2026-11-29: the repository's GITHUB_TOKEN hour runs dry 10-26 min in, and demand
# past 5,000 an hour is only inferred, since nothing counted the refusals). Fields: time, workflow,
# job, HTTP status, primary (an exhausted hour) or secondary (a per-token burst limit), the call
# with an 8-hex token fingerprint (never the token). Into the API call log's sink when it is on, else
# stderr when stderr is its own stream (a caller reading 2>&1 must get only gh's output), else the
# step summary.
count_refusal() {
  local text status kind fp tok line sink
  text="$(cat "$work/err" "$work/out" 2>/dev/null | tr '\n' ' ' | cut -c1-2000)"
  status="$(printf '%s' "$text" | grep -oE 'HTTP (403|429)' | head -n 1 | cut -c6-)"
  [ -n "$status" ] || status=403
  case "$text" in
    *[Ss]econdary* | *[Aa]buse* | *[Tt]oo\ [Mm]any\ [Rr]equests*) kind=secondary ;;
    *) kind=primary ;;
  esac
  tok=${GH_TOKEN:-${GITHUB_TOKEN:-}}
  if [ -z "$tok" ]; then fp=none; else
    fp=$(printf '%s' "$tok" | { sha256sum 2>/dev/null || shasum -a 256 2>/dev/null; } | cut -c1-8)
  fi
  unset tok
  line="$(printf 'gh-refused\t%s\t%s\t%s\t%s\t%s\tgh %s %s [gh tok=%s]' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    "${GITHUB_WORKFLOW:-}" "${GITHUB_JOB:-}" "$status" "$kind" "${1:-}" "${2:-}" "$fp" | tr '\r\n' '  ')"
  { mkdir -p "$ledger_dir" && printf '%s\n' "$line" >>"$ledger_dir/refused.log"; } 2>/dev/null
  sink=${API_CALL_LOG_SINK:-}
  if [ -n "$sink" ] && printf '%s\n' "$line" >>"$sink" 2>/dev/null; then
    :
  elif ! [ /dev/fd/1 -ef /dev/fd/2 ]; then
    printf '%s\n' "$line" >&2
  elif [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf -- '- %s\n' "$line" >>"$GITHUB_STEP_SUMMARY" 2>/dev/null
  fi
  return 0
}

waited_so_far() {
  local spent
  [ -e "$ledger_dir/waited" ] || { echo 0; return; }
  spent="$(cat "$ledger_dir/waited" 2>/dev/null)" || { echo "$max_total"; return; }
  case "$spent" in '' | *[!0-9]*) echo "$max_total" ;; *) echo "$spent" ;; esac
}

# Seconds until the exhausted budget resets (core, graphql or search). When none reads
# exhausted, the refusal is GitHub's secondary limit on bursts (it sends no reset; all of
# the repository's GITHUB_TOKENs count as one actor), so back off: 60 s on the first try,
# then 120, 240 and 300 s per wait. $1 is the try number.
seconds_to_reset() {
  local now reset left try="${1:-1}" base="${2:-60}" cap="${3:-300}"
  now="$(date +%s)"
  reset="$("$REAL_GH" api rate_limit --jq \
    '[.resources.core, .resources.graphql, .resources.search] | map(select(.remaining == 0) | .reset) | max // 0' \
    2>/dev/null || echo 0)"
  case "$reset" in '' | *[!0-9]*) reset=0 ;; esac
  if [ "$reset" -gt "$now" ]; then
    left=$((reset - now + 5))
  else
    left=$((base << (try - 1)))
    [ "$left" -le "$cap" ] || left="$cap"
  fi
  echo "$left"
}

# Seconds until the core budget resets, for --reserve.
seconds_to_reset_core() {
  local now reset
  now="$(date +%s)"
  reset="$("$REAL_GH" api rate_limit --jq '.resources.core.reset' 2>/dev/null || echo 0)"
  case "$reset" in '' | *[!0-9]*) reset=0 ;; esac
  if [ "$reset" -gt "$now" ]; then echo $((reset - now + 5)); else echo 60; fi
}

# Log a wait. A caller that reads stderr with stdout (`2>&1`, as the nightly guard scripts that
# compare an exact status do) would get the notice in its data, so then it goes to the step
# summary instead. Every wait is also kept in the job's ledger directory.
log_wait() {
  { mkdir -p "$ledger_dir" && echo "$(date -u +%H:%M:%SZ) $1" >>"$ledger_dir/waits.log"; } 2>/dev/null
  if [ /dev/fd/1 -ef /dev/fd/2 ]; then
    [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "- GitHub API budget: $1" >>"$GITHUB_STEP_SUMMARY"
  else
    echo "::notice title=GitHub API budget::$1" >&2
  fi
}

# The epoch second the runner kills this job, or nothing when unknown: JOB_END_EPOCH when set,
# else the deadline --install --job-minutes recorded. A wait the runner would cut off in its
# sleep shows as a cancelled job, not a failed call (run 46225859760's gallery comment: its
# check was judged, then the post slept through a rate limit into the 10-minute kill).
# The earliest of JOB_END_EPOCH, gh_http.py's GH_HTTP_DEADLINE_AT and the recorded deadline: the one
# job deadline every rate-limit wait honors (scripts/ci/job_deadline.sh is the same for other scripts;
# this copy is inlined because --install runs a copy of this file from the runner's temp directory).
job_deadline() {
  local best="" at
  for at in "${JOB_END_EPOCH:-}" "$(h="${GH_HTTP_DEADLINE_AT:-}"; echo "${h%%.*}")" "$(l="$(cat "$ledger_dir/deadline" 2>/dev/null || true)"; case "$l" in ('' | *[!0-9]*) ;; (*) [ "$l" -gt "$(date +%s)" ] && echo "$l" ;; esac)"; do
    case "$at" in '' | *[!0-9]*) continue ;; esac
    if [ -z "$best" ] || [ "$at" -lt "$best" ]; then best="$at"; fi
  done
  [ -z "$best" ] || echo "$best"
}

hhmm() { date -u -d "@$1" +%H:%MZ 2>/dev/null || date -u -r "$1" +%H:%MZ 2>/dev/null || echo "epoch $1"; }

# A wait the deadline leaves no room for: named as an error with the reset time, so the red says when
# to rerun instead of the runner cancelling the job mid-sleep.
deadline_error() {
  local msg="$1; rate-limited until $(hhmm "$2"); not waiting: the job ends at $(hhmm "$3") (JOB_END_EPOCH, ${leave}s kept for what follows). Rerun after $(hhmm "$2")."
  { mkdir -p "$ledger_dir" && echo "$(date -u +%H:%M:%SZ) $msg" >>"$ledger_dir/waits.log"; } 2>/dev/null
  if [ /dev/fd/1 -ef /dev/fd/2 ]; then
    [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "- GitHub API budget: $msg" >>"$GITHUB_STEP_SUMMARY"
  else
    echo "::error title=GitHub rate limit::$msg" >&2
  fi
}

# Sleep for $1 seconds within this job's total and before its deadline, logging why. Fails when
# the total is spent or no room is left before the deadline.
wait_for_budget() {
  local want="$1" why="$2" until="${3:-for the budget to reset}" spent remaining deadline room now
  spent="$(waited_so_far)"
  remaining=$((max_total - spent))
  [ "$remaining" -gt 0 ] || return 1
  [ "$want" -le "$remaining" ] || want="$remaining"
  deadline="$(job_deadline)"
  if [ -n "$deadline" ]; then
    now="$(date +%s)"
    room=$((deadline - leave - now))
    if [ "$room" -le 0 ]; then
      deadline_error "$why" $((now + want)) "$deadline"
      return 1
    fi
    [ "$want" -le "$room" ] || want="$room"
  fi
  # Reserved before sleeping, so a caller's timeout that kills this mid-wait still leaves it counted.
  # A reservation that cannot be written is not waited (later steps could not see it).
  mkdir -p "$ledger_dir" 2>/dev/null &&
    echo $((spent + want)) 2>/dev/null >"$ledger_dir/waited.$$" &&
    mv -f "$ledger_dir/waited.$$" "$ledger_dir/waited" 2>/dev/null || {
    log_wait "could not record a ${want}s wait in $ledger_dir/waited; not waiting"
    return 1
  }
  log_wait "$why; waiting ${want}s $until (${spent}s waited in this job so far)"
  # Structured wait marker for ci-trace, on stderr. Not when stdout and stderr are one stream: those
  # callers compare the captured text exactly (see log_wait), so the marker would break them.
  [ /dev/fd/1 -ef /dev/fd/2 ] || echo "CMUX-WAIT {\"on\":\"github-api-budget\",\"class\":\"quota\",\"bound_s\":${max_total},\"waited_s\":${want}}" >&2
  sleep "$want"  # sleep-ok: waiting out the API rate-limit reset is the point
}

if [ "${1:-}" = "--install" ]; then
  real="$(command -v gh 2>/dev/null || true)"
  if [ -z "$real" ] || [ -z "${GITHUB_PATH:-}" ]; then
    echo "::warning title=GitHub API budget::no gh or GITHUB_PATH; gh calls in this job will not wait through a rate limit"
    exit 0
  fi
  mkdir -p "$ledger_dir/bin"
  # Installed already in this job ($ledger_dir/bin is on PATH): a second --install would record the wrapper first on PATH
  # (this one, or the other wrapper that recorded this one) as the real gh, and the two would call each other without
  # end (the depth bound above stops one that does).
  case ":$PATH:" in *":$ledger_dir/bin:"*)
    echo "gh wrapper already installed in this job ($ledger_dir/bin); kept as is"
    exit 0 ;;
  esac
  sed "s|^REAL_GH=gh |REAL_GH='$real' |" "$0" >"$ledger_dir/bin/gh"
  chmod +x "$ledger_dir/bin/gh"
  echo "$ledger_dir/bin" >>"$GITHUB_PATH"
  # BASH_ENV prepends the API log shim again in the next step. If this wrapper calls
  # back through it, let the shim hand off to the retry loop before checking the reserve.
  if [ -n "${GITHUB_ENV:-}" ] && [ -n "${API_CALL_LOG_DIR:-}" ] && [ "$real" -ef "$API_CALL_LOG_DIR/bin/gh" ]; then
    echo "API_CALL_LOG_GH_BUDGET_WRAPPER=$ledger_dir/bin/gh" >>"$GITHUB_ENV"
  fi
  echo "gh calls in this job wait through a rate limit (real gh: $real)"
  # --job-minutes N: the job's timeout-minutes, counted from now (install runs in the job's first
  # steps, so this errs late by their seconds; the leave margin covers them).
  if [ "${2:-}" = "--job-minutes" ]; then
    case "${3:-}" in
      '' | *[!0-9]*) echo "::warning title=GitHub API budget::--job-minutes wants a whole number of minutes, got '${3:-}'; waits are not bounded by the job's time limit" ;;
      *) end="${JOB_END_EPOCH:-$(($(date +%s) + $3 * 60))}"
         echo "$end" >"$ledger_dir/deadline"
         # The job's one deadline for every later step's waits (scripts/ci/job_deadline.py, .sh).
         [ -n "${JOB_END_EPOCH:-}" ] || echo "JOB_END_EPOCH=$end" >>"${GITHUB_ENV:-/dev/null}"
         echo "no wait runs within ${leave}s of the job's ${3}-minute limit" ;;
    esac
  fi
  exit 0
fi

# --backoff TRY: one wait after try TRY of a call that is not gh (an action such as
# actions/attest-build-provenance) was refused. Until the exhausted budget's reset
# (x-ratelimit-reset, read from /rate_limit) or, with none exhausted, GitHub's
# secondary limit backoff for that try. Within the job total; never fails, so the
# next try decides.
if [ "${1:-}" = "--backoff" ]; then
  try="${2:-1}"
  case "$try" in '' | *[!0-9]* | 0) try=1 ;; esac
  wait_for_budget "$(seconds_to_reset "$try")" "${3:-a GitHub API call} failed (try $try), likely the API rate limit" || true
  exit 0
fi

# probe_refusal_wait PROBE ROUND: reads PROBE once (`gh api -i`, which prints the response
# headers even for an error status). When GitHub refuses it for the rate limit (a 429, or a 403
# with x-ratelimit-remaining: 0, a Retry-After or a message naming the limit), prints the seconds
# until that refusal says to come back: Retry-After, else x-ratelimit-reset, else (a secondary
# limit names no reset) the backoff for round ROUND. At least 5 s, so a refusal that names no
# time is not read again at once. Exit 1 when GitHub answers it otherwise: a 2xx, a 404, a
# permission 403 or no answer at all is not a rate limit.
probe_refusal_wait() {
  local out status retry remaining reset now left round="${2:-1}"
  out="$("$REAL_GH" api -i "$1" 2>&1)"
  out="$(printf '%s\n' "$out" | tr -d '\r')"
  status="$(printf '%s\n' "$out" | awk 'toupper($1) ~ /^HTTP\// { code = $2 } END { print code }')"
  retry="$(printf '%s\n' "$out" | awk -F': *' 'tolower($1) == "retry-after" { v = $2 } END { print v }')"
  remaining="$(printf '%s\n' "$out" | awk -F': *' 'tolower($1) == "x-ratelimit-remaining" { v = $2 } END { print v }')"
  reset="$(printf '%s\n' "$out" | awk -F': *' 'tolower($1) == "x-ratelimit-reset" { v = $2 } END { print v }')"
  case "$status" in
    429) ;;
    403)
      case "$retry" in '' | *[!0-9]*) ;; *) remaining=0 ;; esac
      [ "$remaining" = 0 ] || printf '%s\n' "$out" | grep -qiE "$throttled" || return 1 ;;
    *) return 1 ;;
  esac
  now="$(date +%s)"
  case "$retry" in '' | *[!0-9]*) retry="" ;; esac
  case "$reset" in '' | *[!0-9]*) reset=0 ;; esac
  if [ -n "$retry" ]; then
    left="$retry"
  elif [ "$remaining" = 0 ] && [ "$reset" -gt "$now" ]; then
    left=$((reset - now + 5))
  else
    left=$((60 << (round - 1)))
    [ "$left" -le 300 ] || left=300
  fi
  [ "$left" -ge 5 ] || left=5
  echo "$left"
}

# --backoff-probe TRY PROBE [WHAT]: the wait after try TRY of a call that is not gh (the
# attestation's write) was refused, read from GitHub's own answer instead of a fixed schedule.
# The action that was refused hides the response, so PROBE, a cheap read on the same API with the
# same token, stands in for it: while GitHub refuses PROBE for the rate limit, this waits for the
# reset that refusal names and reads it again, and once GitHub answers it the caller's next try
# runs at once. When PROBE answers on the first read (a limit the read does not share, or no
# limit at all), nothing says when the refused call may go again, so this waits as --backoff TRY.
# Within the job total; never fails, so the next try decides.
if [ "${1:-}" = "--backoff-probe" ]; then
  try="${2:-1}"
  probe="${3:-}"
  what="${4:-a GitHub API call}"
  case "$try" in '' | *[!0-9]* | 0) try=1 ;; esac
  if [ -z "$probe" ]; then
    wait_for_budget "$(seconds_to_reset "$try")" "$what failed (try $try), likely the API rate limit" || true
    exit 0
  fi
  if ! want="$(probe_refusal_wait "$probe" "$try")"; then
    # GitHub answers PROBE, so the refusal was not its rate limit on this token: most often an outage of a
    # service the call writes through, which lasts minutes, not a reset. Sigstore's transparency log answered
    # 500 to tries 2-4 of run 48736278181 (2026-12-11 08:03-08:10Z) while 60/120/240 s backoffs ran out in
    # 7 min. GH_BUDGET_OUTAGE_BACKOFF_SECONDS (180) doubles per try up to 900 s: 180, 360, 720 (21 min),
    # inside the job total. A spent budget the probe does not share still waits for its reset.
    wait_for_budget "$(seconds_to_reset "$try" "${GH_BUDGET_OUTAGE_BACKOFF_SECONDS:-180}" 900)" \
      "$what failed (try $try) and GitHub answers $probe: not the rate limit, likely an outage (such as the transparency log's 500)" || true
    exit 0
  fi
  round="$try"
  while wait_for_budget "$want" "$what failed (try $try), and GitHub refuses $probe for the rate limit"; do
    round=$((round + 1))
    want="$(probe_refusal_wait "$probe" "$round")" || {
      log_wait "GitHub answers $probe again; the next try of $what runs now"
      break
    }
  done
  exit 0
fi

if [ "${1:-}" = "--reserve" ]; then
  want="${2:-200}"
  left="$("$REAL_GH" api rate_limit --jq '.resources.core.remaining' 2>/dev/null || echo "")"
  case "$left" in '' | *[!0-9]*) exit 0 ;; esac
  if [ "$left" -lt "$want" ]; then
    wait_for_budget "$(seconds_to_reset_core)" "the core budget has $left calls left, under $want" || true
  fi
  exit 0
fi

# A logger called by the installed retry wrapper must resolve the next gh past
# this wrapper. This also covers callers that invoke the wrapper by path.
if [ -n "${API_CALL_LOG_GH_BUDGET_WRAPPER:-}" ] && [ "$0" -ef "$API_CALL_LOG_GH_BUDGET_WRAPPER" ]; then
  export API_CALL_LOG_GH_BUDGET_ACTIVE="$API_CALL_LOG_GH_BUDGET_WRAPPER"
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/gh-budget-wait.XXXXXX")" || exec "$REAL_GH" "$@"
trap 'rm -rf "$work"' EXIT

stdin_file=""
for arg in "$@"; do
  case "$arg" in
    - | *@- | --input=- | --body-file=-) stdin_file="$work/stdin" ;;
  esac
done
[ -z "$stdin_file" ] || cat >"$stdin_file"

# Pools this call may move to, in order, and the ones that refused it so far (space-padded).
pools="${GH_TOKEN_SPARE:-} ${GH_TOKEN_SPARES:-}"
refused=" "
# The token the call came with: a spare that cannot do this call (a read-only pool on a write, a
# repo it does not cover) hands the call back to it, which then waits out its reset as before.
orig_set="${GH_TOKEN+set}" orig_token="${GH_TOKEN:-}" moved=""
denied='Resource not accessible|HTTP 403|HTTP 404|Not Found|Bad credentials|HTTP 401'

try=1
while [ "$try" -le "$attempts" ]; do
  if [ -n "$stdin_file" ]; then
    "$REAL_GH" "$@" <"$stdin_file" >"$work/out" 2>"$work/err"
  else
    "$REAL_GH" "$@" >"$work/out" 2>"$work/err"
  fi
  rc=$?
  # Counted on every refused try, the last one too (it breaks out below before any wait).
  if [ "$rc" -ne 0 ] && grep -qiE "$throttled" "$work/err" "$work/out"; then count_refusal "$@"; fi
  [ "$rc" -ne 0 ] && [ "$try" -lt "$attempts" ] || break
  if ! grep -qiE "$throttled" "$work/err" "$work/out"; then
    if [ -n "$moved" ] && grep -qiE "$denied" "$work/err" "$work/out"; then
      log_wait "gh ${1:-} ${2:-} was denied on a spare token (try $try of $attempts); the call goes back to its own token"
      if [ -n "$orig_set" ]; then export GH_TOKEN="$orig_token"; else unset GH_TOKEN; fi
      pools="" moved=""
      wait_for_budget "$(seconds_to_reset "$try")" "gh ${1:-} ${2:-} was refused for the API rate limit on its own token" || break
      try=$((try + 1))
      continue
    fi
    grep -qE "$unsent" "$work/err" || break
    want=$((15 << (try - 1)))
    [ "$want" -le 120 ] || want=120
    wait_for_budget "$want" "gh ${1:-} ${2:-} did not reach GitHub ($(grep -oE "$unsent" "$work/err" | head -n 1), try $try of $attempts)" "before trying again" || break
    try=$((try + 1))
    continue
  fi
  # A spare token with its own limit (GH_TOKEN_SPARE, the cmux-bot App's, then each of
  # GH_TOKEN_SPARES) takes the next try at once, before any wait: every workflow's github.token
  # shares one installation budget, and each App installation has its own.
  refused="$refused${GH_TOKEN:-} "
  next="" n=0 which=""
  for pool in $pools; do
    n=$((n + 1))
    case "$refused" in *" $pool "*) continue ;; esac
    next="$pool"
    if [ "$pool" = "${GH_TOKEN_SPARE:-}" ]; then which=GH_TOKEN_SPARE; else which="GH_TOKEN_SPARES pool $n"; fi
    break
  done
  if [ -n "$next" ]; then
    log_wait "gh ${1:-} ${2:-} was refused for the API rate limit (try $try of $attempts); the next try goes out on $which now"
    export GH_TOKEN="$next"
    moved=1
    try=$((try + 1))
    continue
  fi
  wait_for_budget "$(seconds_to_reset "$try")" "gh ${1:-} ${2:-} was refused for the API rate limit (try $try of $attempts)" || break
  # A reset may have come for any pool: after a wait every pool may be tried again.
  refused=" "
  try=$((try + 1))
done
cat "$work/out"
cat "$work/err" >&2
exit "$rc"
