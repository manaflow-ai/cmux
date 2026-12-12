#!/usr/bin/env bash
# cmux-next-ios-kit.yml's simulator test build on the build fleet: the kit job's wait for it, and the pool run.
#
#   kit_sim_fleet.sh wait   kit-tests: is the kit-sim-fleet job's build ready? Writes hit=true|false and, on a hit,
#                           products=<artifact name> to $GITHUB_OUTPUT. The pool reads that artifact by name; nothing
#                           is downloaded or uploaded again. Never fails: no build means the Mac builds it (fallback).
#                           env: RUN (repos/O/R/actions/runs/ID), ATTEMPT, JOB (the job's name), ARTIFACT,
#                           BOUND (seconds, default 420), POLL (seconds between reads, default 15).
#   kit_sim_fleet.sh pool   One fleet pool run of the kit's simulator tests on PRODUCTS (RUN_ID/ARTIFACT), with the
#                           Mac simulator step's skips. Writes verdict=pass|fail|none, cases= and seconds= to
#                           $GITHUB_OUTPUT and the job summary. Exits 0 whatever the run did: the caller acts on the
#                           verdict. env: CONTROLLER, HEAD_SHA, PRODUCTS, LABEL (the summary's heading); CI_CLIENT
#                           (a ci-client.py to use instead of the controller's) is for tests. REACH=public, or a
#                           controller that does not answer, submits by OIDC instead (ios_sim_public.py, below).
#   kit_sim_fleet.sh reach  Can this runner reach the controller? Writes reach=yes|public|no. Two tries of
#                           REACH_TIMEOUT (default 5) s; the controller answers in milliseconds from the tailnet.
#                           `cmux-linux` is also served by GCP pool runners (cmux-runner-pool-s1a-*) that are not on
#                           the tailnet, so a submit from there timed out and read as no verdict (run 45912028627).
#                           A no is where the caller hands the submit to an owned Mac, never a verdict about the
#                           controller (cmuxterm-hq docs/handbook/unreachable-from-here-read-as-down.md).
#                           Off the tailnet the controller's public listener takes the pool step on the job's GitHub
#                           OIDC token (scripts/ci/ios_sim_public.py; the job needs id-token: write): that is
#                           reach=public, and this runner submits. A no is only a runner with neither route.
#                           env: CONTROLLER; SIM_PUBLIC (an ios_sim_public.py to use instead) is for tests.
#   kit_sim_fleet.sh supply Does the Linux simsdk pool, which runs the pool's tests, have runners? Writes live=yes|no
#                           from the controller's /v1/capabilities "simsdk" (cmuxterm-hq ci_step_simsdk_supply.go: false
#                           for 30 min after a simsdk run got no runner, and the controller then refuses a simsdk step).
#                           A no skips the Mac's pack and 813 MB upload (437 s in run 45996304968, for a pool run that
#                           ended "got no runner"); the Mac's own simulator tests run as always. Fails open: no answer,
#                           or no "simsdk" in it (an older controller), is yes. Off the tailnet it asks the public
#                           route's capabilities. env: CONTROLLER, REACH_TIMEOUT.
#
# Every command whose exit is read runs as `cmd || rc=$?`: a workflow step is `bash -e`, so a bare failing command
# would end the step before its status is read (review of cmux#59111).
set -uo pipefail

PUBLIC="${SIM_PUBLIC:-$(dirname "${BASH_SOURCE[0]}")/ios_sim_public.py}"
public_probe() { python3 -I "$PUBLIC" probe 2>&1; }

out() { [[ -n "${GITHUB_OUTPUT:-}" ]] && echo "$1" >> "$GITHUB_OUTPUT"; return 0; }
summary() { [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] && printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; return 0; }

# A read of the GitHub API, retried once after a failure; fails only when both tries did.
read_api() {
  local answer
  if answer="$(gh api "$@" 2>/dev/null)"; then printf '%s' "$answer"; return 0; fi
  sleep "${RETRY_SLEEP:-3}"
  gh api "$@" 2>/dev/null
}

fallback() {
  echo "no simulator test build from the build fleet ($1); Mac fallback"
  out "hit=false"
  exit 0
}

wait_for_build() {
  local bound="${BOUND:-420}" poll="${POLL:-15}" id state
  local deadline=$((SECONDS + bound)) last_look=0
  while :; do
    id="$(read_api "$RUN/artifacts?name=$ARTIFACT" --jq '[.artifacts[] | select(.expired | not)][0].id // empty')" \
      || fallback "the artifacts read failed twice"
    if [[ -n "$id" ]]; then
      echo "the build fleet's simulator test build is $ARTIFACT (artifact $id) after $SECONDS s; this Mac builds none"
      out "hit=true"
      out "products=$ARTIFACT"
      exit 0
    fi
    (( last_look )) && fallback "$JOB: $state, and no $ARTIFACT"
    state="$(read_api "$RUN/attempts/$ATTEMPT/jobs?per_page=100" --jq "[.jobs[] | select(.name == \"$JOB\")][0] | if . == null then \"absent\" elif .status == \"completed\" then .conclusion else .status end")" \
      || fallback "the jobs read failed twice"
    case "$state" in
      # Still coming: a job waiting for a runner or still building. Waited on up to the bound.
      queued|waiting|pending|requested|in_progress|absent) ;;
      # Ended. Its upload is listed before the job completes, but look once more for one that landed in between.
      *) last_look=1; continue ;;
    esac
    (( SECONDS >= deadline )) && fallback "none within $bound s; $JOB: $state"
    sleep "$poll"
  done
}

pool_run() {
  local dir="${RUNNER_TEMP:-/tmp}/sim-linux" client="${CI_CLIENT:-}" rc=0 step="" cases=0 verdict reason start seconds
  mkdir -p "$dir"
  local route=tailnet
  [[ "${REACH:-}" == public ]] && route=public
  if [[ -z "$client" && "$route" == tailnet ]]; then
    local root="${RUNNER_TEMP:-/tmp}/fleet-client" try
    mkdir -p "$root"
    # scripts/ci/fleet_client_fetch.py: no curl needed; exit 7 is no route on every try, and then the public route
    # (exit 8 too: the same no answer, seen from a tailnet runner).
    local frc=7
    if [[ -n "${CONTROLLER:-}" ]]; then
      frc=0
      python3 -I "$(dirname "${BASH_SOURCE[0]}")/fleet_client_fetch.py" fetch "$root" "$CONTROLLER" --tries 3 --sleep "${RETRY_SLEEP:-10}" || frc=$?
    fi
    if (( frc == 7 || frc == 8 )); then route=public; fi
    if (( frc != 0 && frc != 7 && frc != 8 )); then verdict_out none 0 0 "the fleet client did not download"; return 0; fi
  fi
  if [[ "$route" == public ]] && ! public_probe > "$dir/probe.log"; then
    cat "$dir/probe.log"
    verdict_out none 0 0 "neither the controller nor its public route answered from ${RUNNER_NAME:-this runner}"
    return 0
  fi
  if [[ -z "$client" && "$route" == tailnet ]]; then
    client="$root/ci-client.py"
  fi
  export CMUX_CI_CONTROLLER="${CONTROLLER:-}"
  start=$(date +%s)
  # The pool's share of the bundles (scripts/ci/ios_sim_bundles.py: the Mac step's skips, and with "on" the bundles
  # that stay on the Mac). Exit 3: every bundle stays on the Mac, so there is no pool run and no verdict.
  local skips=() brc=0
  python3 -I "$(dirname "${BASH_SOURCE[0]}")/ios_sim_bundles.py" pool > "$dir/skips" || brc=$?
  # No mapfile: an owned Mac runs this under /bin/bash 3.2, where mapfile does not exist and the empty array then
  # tripped set -u (kit run 46082499576, a fleet mini, 00:31Z 11-28: every pool submit from an owned Mac died in 7 s).
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do [[ -n "$line" ]] && skips+=("$line"); done < "$dir/skips"
  if [[ "$brc" == 3 ]]; then verdict_out none 0 0 "every simulator test bundle stays on the Mac"; return 0; fi
  [[ "$brc" == 0 ]] || { verdict_out none 0 0 "ios_sim_bundles.py failed (exit $brc)"; return 0; }
  if [[ "$route" == public ]]; then
    # The same step by OIDC: the route fixes the repository, commit (the token's), script, artifact and timeout=1800;
    # it takes the skips as bundle names (ios_sim_bundles.py's "--arg" "skip=NAME" pairs).
    local names=() s
    for s in ${skips[@]+"${skips[@]}"}; do [[ "$s" == skip=* ]] && names+=(--skip "${s#skip=}"); done
    echo "submitting by OIDC to the controller's public route from ${RUNNER_NAME:-this runner} (not a tailnet peer)"
    # --total 2880: the whole wait, requeues included, under the "Fleet pool run" step's 50 min.
    python3 -I "$PUBLIC" run --products "$PRODUCTS" ${names[@]+"${names[@]}"} --out "$dir/result.tgz" \
      --timeout 2400 --queue-timeout 900 --total 2880 > "$dir/step.log" 2>&1 || rc=$?
  else
    python3 "$client" run --class simulator --os linux --script scripts/ci/ios-sim-linux-test.sh \
      --ref "$HEAD_SHA" --repo manaflow-ai/cmux --env "CMUX_IOS_PRODUCTS=$PRODUCTS" \
      --arg suite=kit ${skips[@]+"${skips[@]}"} --arg timeout=1800 \
      --artifact artifacts/ios-sim-linux/result.tgz --timeout 2400 --queue-timeout 900 > "$dir/step.log" 2>&1 || rc=$?
  fi
  seconds=$(( $(date +%s) - start ))
  step="$(grep -o -E 'step [0-9a-f]{24}' "$dir/step.log" | head -1 | cut -d' ' -f2 || true)"
  if [[ -n "$step" && "$route" == tailnet ]]; then
    python3 "$client" artifact "$step" "$dir/result.tgz" \
      || python3 "$client" artifact --failed "$step" "$dir/result.tgz" || true
  fi
  if [[ -s "$dir/result.tgz" ]]; then
    mkdir -p "$dir/result"
    tar -xzf "$dir/result.tgz" -C "$dir/result" 2>/dev/null || true
  fi
  if [[ -f "$dir/result/summary.txt" ]]; then
    cat "$dir/result/summary.txt"
    grep -E -A400 '<failure|<error' "$dir/result/junit.xml" 2>/dev/null | head -80 || true
  else
    tail -n 40 "$dir/step.log" || true
  fi
  cases="$(grep -c '<testcase' "$dir/result/junit.xml" 2>/dev/null || true)"
  cases="${cases:-0}"
  # A failed step spilled to a Linux pool run returns no artifact (ci-step-overflow.yml uploads one only
  # after exit 0), so a red run came back as "0 test cases" and no verdict: step d8a01cf883c5e8a1f6f047ed
  # (kit run 46208133402) ran 3304 tests, 29 failed, read as none. Its verdict line is in the step's whole
  # log, which the controller keeps for a spilled step (step_spill_full_log.go) and may store a little after
  # the end, so it is read up to 4 times (KIT_SIM_LOG_PAUSE s apart).
  if [[ "$cases" == 0 && -n "$step" ]]; then
    local line="" try
    for try in 1 2 3 4; do
      line="$(python3 "$client" log --full "$step" 2>/dev/null \
        | grep -o -E 'suite kit: exit [0-9]+, .*passed [0-9]+, failed [0-9]+' | tail -n 1 || true)"
      [[ -n "$line" || $try == 4 ]] && break
      sleep "${KIT_SIM_LOG_PAUSE:-15}"
    done
    if [[ -n "$line" ]]; then
      echo "the step returned no result files; its log says: $line"
      local passed failed
      passed="$(sed -E 's/.*passed ([0-9]+).*/\1/' < <(printf '%s\n' "$line"))"
      failed="$(sed -E 's/.*failed ([0-9]+).*/\1/' < <(printf '%s\n' "$line"))"
      cases=$(( passed + failed ))
    fi
  fi
  if [[ "$rc" == 0 && "$cases" -gt 0 ]]; then verdict=pass; reason="step ${step:-?} passed $cases tests"
  elif [[ "$rc" == 1 && "$cases" -gt 0 ]]; then verdict=fail; reason="step ${step:-?} ran $cases tests and some failed"
  else verdict=none; reason="step ${step:-none} gave no verdict (exit $rc, $cases test cases)"; fi
  [[ "$route" == public ]] && reason="$reason (submitted by OIDC from ${RUNNER_NAME:-this runner})"
  verdict_out "$verdict" "$cases" "$seconds" "$reason"
}

verdict_out() {
  echo "${LABEL:-fleet pool}: $1 in $3 s: $4"
  summary "### iOS simulator tests, ${LABEL:-fleet pool}: $1" "$4; submit to result $3 s"
  out "verdict=$1"; out "cases=$2"; out "seconds=$3"
}

reach() {
  local here="${RUNNER_NAME:-this runner}" try
  # scripts/ci/fleet_client_fetch.py probe, not curl: a runner image without curl read as "no route" here (exit 127),
  # and the slow owned-Mac fallback ran with nothing in the log saying why. Exit 7 only is no route; anything else is
  # a loud error. Either way the public route is tried next, and the owned Mac only when it does not answer.
  local prc=7
  if [[ -n "${CONTROLLER:-}" ]]; then
    prc=0
    python3 -I "$(dirname "${BASH_SOURCE[0]}")/fleet_client_fetch.py" probe "$CONTROLLER" --timeout "${REACH_TIMEOUT:-5}" --tries 2 --sleep "${RETRY_SLEEP:-2}" --quiet || prc=$?
  else
    echo "no CMUX_FLEET_CONTROLLER variable"
  fi
  if (( prc == 0 )); then
    echo "the controller answers from $here"
    out "reach=yes"
    return 0
  fi
  if (( prc != 7 )); then
    echo "::error title=fleet pool::the controller probe failed on $here (exit $prc), not a missing route; trying its public route"
  fi
  local answer
  if answer="$(public_probe)"; then
    echo "::notice title=fleet pool::$here is not a tailnet peer; it submits the pool run by OIDC to the controller's public route (simsdk ${answer##*$'\n'})"
    out "reach=public"
    return 0
  fi
  printf '%s\n' "$answer"
  echo "::notice title=fleet pool::no route to the controller from $here (not a tailnet peer, and no answer from its public route); an owned Mac submits the pool run"
  summary "### Fleet pool submit: no route from $here" "Not a tailnet peer and no answer from the public route; the owned-Mac job submits instead. Not a verdict about the controller."
  out "reach=no"
}

supply() {
  local caps live
  [[ -n "${CONTROLLER:-}" ]] || { echo "no CMUX_FLEET_CONTROLLER variable; packing as before"; out "live=yes"; return 0; }
  if ! caps="$(curl -fsS -m "${REACH_TIMEOUT:-5}" "$CONTROLLER/v1/capabilities" 2>/dev/null)"; then
    local answer
    answer="$(python3 -I "$PUBLIC" probe 2>/dev/null)" \
      || { echo "no answer from the controller's capabilities; packing as before"; out "live=yes"; return 0; }
    caps="{\"simsdk\": ${answer:-true}}"
    echo "the controller's capabilities by its public route: $caps"
  fi
  live="$(printf '%s' "$caps" | python3 -c 'import json,sys
try: v = json.load(sys.stdin).get("simsdk")
except Exception: v = None
print("no" if v is False else "yes")' 2>/dev/null)" || live=yes
  if [[ "$live" == no ]]; then
    echo "::notice title=fleet pool::the Linux simsdk pool has no runners (the controller's capabilities: simsdk false); no pack, no upload, no pool run; the Mac's simulator step runs the tests"
    summary "### iOS simulator tests, fleet pool: skipped" "The Linux simsdk pool has no runners (controller capabilities simsdk=false). The Mac's own simulator step runs them."
    out "live=no"
    return 0
  fi
  echo "the Linux simsdk pool is live (or the controller did not say otherwise)"
  out "live=yes"
}

case "${1:-}" in
  supply) supply ;;
  wait) wait_for_build ;;
  pool) pool_run ;;
  reach) reach ;;
  *) echo "usage: $0 wait|pool|reach|supply" >&2; exit 2 ;;
esac
