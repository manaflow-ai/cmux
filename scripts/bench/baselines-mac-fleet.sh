#!/usr/bin/env bash
# bench-baselines-nightly.yml record-mac-fleet: the Mac-only areas' baseline is one fleet step (SidebarChiefLagTests
# 3 times) that no GitHub runner waits on. It is submitted detached at the light class's normal place in the queue
# (not --background: a background step queues after every foreground job, and with the light queue's p90 wait at
# 108-118 min it was cancelled unrun at --queue-timeout 1200 on every run, so the Mac class never got one record,
# and each run held a gateway runner 21 min to learn that). Its id is kept in R2 at PENDING_KEY; each later due run
# reads it:
#   still queued or running  -> a notice, exit 0 within seconds (the step keeps its place in the queue)
#   ended (done or failed)   -> its log goes to $RUNNER_TEMP/mac-bench.log and log=... to $GITHUB_OUTPUT, so the
#                               workflow's from-log and upload steps record it (no bench line is red there)
#   cancelled, unknown, none -> a new step is submitted and its id kept
# Needs CMUX_CI_CLIENT or ~/.local/bin/cmux-ci, CI_CACHE_R2_PUBLIC_URL, the R2 write env baselines-upload.sh needs,
# CMUX_BENCH_MACHINE_CLASS and GITHUB_SHA.
#   scripts/bench/baselines-mac-fleet.sh
set -uo pipefail
client="${CMUX_CI_CLIENT:-$HOME/.local/bin/cmux-ci}"
here="$(cd "$(dirname "$0")" && pwd)"
pending_key="bench-baselines/v1/$CMUX_BENCH_MACHINE_CLASS/_pending.json"
out="${GITHUB_OUTPUT:-/dev/null}"
log="${RUNNER_TEMP:-/tmp}/mac-bench.log"
if ! [[ -x "$client" ]]; then
  echo "::error::$client is not installed on runner ${RUNNER_NAME:-?}: no Mac baseline recorded"
  exit 1
fi

field() { # <json> <key>: a top-level string or number field, or empty
  python3 -I -c 'import json,sys
try: v = json.loads(sys.argv[1]).get(sys.argv[2], "")
except Exception: v = ""
print("" if v is None else v)' "$1" "$2"
}
keep_pending() { # <json text>
  local f
  f="$(mktemp)"
  printf '%s\n' "$1" > "$f"
  bash "$here/baselines-upload.sh" --put "$f" "$pending_key"
  local rc=$?
  rm -f "$f"
  return $rc
}

pending="$(curl -fsS --max-time 10 "$CI_CACHE_R2_PUBLIC_URL/$pending_key?t=$(date +%s)" 2>/dev/null)" || pending=""
id="$(field "$pending" id)"
if [[ "$id" =~ ^[0-9a-f]{6,64}$ ]]; then
  json="$("$client" status "$id" 2>/dev/null)" || json=""
  state="$(field "$json" state)"
  code="$(field "$json" exit_code)"
  echo "pending step $id (submitted $(field "$pending" submitted_at) at $(field "$pending" sha | cut -c1-12)): state ${state:-unknown}, exit ${code:-none}"
  case "$state" in
    done|failed)
      "$client" log "$id" --full > "$log" 2>&1 || "$client" log "$id" > "$log" 2>&1 || true
      # The step is used up either way: a log with no bench line is red in from-log, and the next due run submits anew.
      keep_pending "{\"id\": \"\", \"recorded_from\": \"$id\"}" || true
      { echo "log=$log"; echo "sha=$(field "$pending" sha)"; } >> "$out"
      exit 0 ;;
    queued)
      # A step kept from before --deadline never reaches a worker (it sorts after every deadline): ours, still
      # queued, so cancel it and submit one with a deadline below.
      if [[ -z "$(field "$pending" deadline)" ]]; then
        "$client" cancel "$id" --reason "bench baselines: resubmitted with --deadline 90m" || true
      else
        echo "::notice title=Mac bench baselines::step $id is queued on the fleet light queue; the next due feat-cmux-next push records it once it ends"
        exit 0
      fi ;;
    leased|claimed|running)
      echo "::notice title=Mac bench baselines::step $id is $state on the fleet light queue; the next due feat-cmux-next push records it once it ends"
      exit 0 ;;
  esac
  echo "step $id is ${state:-not known to the controller}: submitting a new one"
fi

# One build, then the suite 3 times on the same worker (package-test-lane.sh runs each filter in turn).
# --deadline 90m: with no deadline the step kept its submit-time place behind every other light job, and with 550
# queued it never reached a worker (step a710b319, submitted 2026-11-29 10:44Z, still queued 16 h later). The
# controller orders each queue tier earliest deadline first (job_deadline.go), never ahead of a nightly, promote
# or DEV build, so this asks for a place within 90 min without --urgent.
status=0
"$client" run --class light --script scripts/ci/package-test-lane.sh --ref "$GITHUB_SHA" \
  --arg=suite --arg=Packages/macOS/CmuxNext \
  --arg=SidebarChiefLagTests --arg=SidebarChiefLagTests --arg=SidebarChiefLagTests --no-supersede \
  --env=CMUX_SWIFT_PACKAGE_TEST_TIMEOUT_SECONDS=600 \
  --report-check "Mac bench baselines (fleet)" --detach --deadline 90m \
  --timeout 2400 --queue-timeout 1200 > "$log" 2>&1 || status=$?
cat "$log"
new="$(grep -oE '^\{"id": *"[0-9a-f]{6,64}"' "$log" | head -1 | grep -oE '[0-9a-f]{6,64}' || true)"
if [[ "$status" == 0 && -n "$new" ]]; then
  keep_pending "{\"id\": \"$new\", \"sha\": \"$GITHUB_SHA\", \"submitted_at\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\", \"deadline\": \"90m\"}" || {
    echo "::error::step $new was submitted but its id was not kept at $pending_key"; exit 1; }
  echo "::notice title=Mac bench baselines::submitted step $new detached; the next due feat-cmux-next push records it once it ends"
  exit 0
fi
# A controller that took no check run is waited on here (run_detached falls back), so a finished log is used as is.
if grep -q 'SIDEBAR-CHIEF-LAG' "$log"; then { echo "log=$log"; echo "sha=$GITHUB_SHA"; } >> "$out"; exit 0; fi
if [[ "$status" == 75 ]]; then
  echo "::notice title=Mac bench baselines::not measured: the step did not start within 1200 s and no detached id came back; the next due push asks again"
  exit 0
fi
echo "::error::fleet step client exit $status and no step id: no Mac baseline recorded"
exit 1
