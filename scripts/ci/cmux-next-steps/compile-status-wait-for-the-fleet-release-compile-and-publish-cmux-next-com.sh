#!/usr/bin/env bash
# cmux-next.yml compile-status: "Wait for the fleet Release compile and publish cmux-next/compile".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -uo pipefail
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "::error title=Compile check::bad head sha '$SHA'"; exit 1; }
[[ -z "${PR:-}" || "$PR" =~ ^[1-9][0-9]*$ ]] || PR=""
# Why: note-460
deadline=$((SECONDS + ${WAIT_SECONDS:-2400}))
# Why: note-547
post_end=$((SECONDS + ${POST_END_SECONDS:-3240}))
# Why: note-10 (a refused status post)
post() {  # state, description, target url[, seconds it may wait; POST_BUDGET (600) by default]
  local body code said pause min limited tries=0 until=$((SECONDS + ${4:-${POST_BUDGET:-600}})) cap
  # Why: note-461
  cap=$until; [[ -z "${4:-}" ]] && (( ${post_end:-0} > until )) && cap=$post_end
  local out="$RUNNER_TEMP/status-post.out" hdr="$RUNNER_TEMP/status-post.hdr"
  body="$(jq -nc --arg s "$1" --arg d "${2:0:140}" --arg u "$3" \
    '{state: $s, description: $d, target_url: $u, context: "cmux-next/compile"}')"
  while :; do
    tries=$((tries + 1))
    : > "$out"; : > "$hdr"
    code="$(bash "$(dirname "${BASH_SOURCE[0]}")/../timeout.sh" 40 curl -sS --connect-timeout 10 --max-time 30 -D "$hdr" -o "$out" -w '%{http_code}' \
      -X POST -H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github+json" \
      "$API/statuses/$SHA" -d "$body")" || true
    [[ "${code:=000}" =~ ^2[0-9][0-9]$ ]] && return 0
    said="HTTP $code: $(head -c 200 "$out" | tr -s '\r\n\t' '   ' || true)"
    # Why: note-462
    pause="" limited=""
    if [[ "$code" =~ ^(403|429)$ ]] && grep -qiE 'rate limit|^retry-after:|^x-ratelimit-remaining: *0' "$out" "$hdr"; then
      said="$said (rate limited)" limited=1
      pause="$(grep -iE '^retry-after: *[0-9]+' "$hdr" | head -n1 | tr -dc '0-9' || true)"
      if grep -qiE '^x-ratelimit-remaining: *0\b' "$hdr"; then
        min="$(grep -iE '^x-ratelimit-reset: *[0-9]+' "$hdr" | head -n1 | tr -dc '0-9' || true)"
        [[ -z "$min" ]] || pause=$(( min - $(date +%s) + 1 ))
      fi
      min=$(( ${LIMIT_GAP:-60} << (tries - 1) ))
      [[ -n "$pause" ]] && (( pause >= min )) || pause=$min
    elif [[ "$code" =~ ^(000|5[0-9][0-9])$ ]]; then
      pause="${POST_GAP:-10}"
    fi
    if [[ -z "$pause" ]] || (( tries >= 6 || SECONDS + pause > (limited ? cap : until) )); then
      echo "::warning title=Compile check::GitHub refused the $1 status for cmux-next/compile after $tries tries: $said"
      post_said="$said"
      return 1
    fi
    echo "::warning title=Compile check::GitHub refused the $1 status ($said); posting again in $pause s"
    # The job's deadline (JOB_END_EPOCH, scripts/ci/job_deadline.sh): a wait the runner would cut off is a named red, not a cancel.
    if [ -n "${JOB_END_EPOCH:-}" ] && [ "${pause:-0}" -gt $((JOB_END_EPOCH - 90 - $(date +%s))) ]; then
      until_z="$(date -u -d "@$(($(date +%s) + pause))" +%H:%MZ 2>/dev/null || date -u -r "$(($(date +%s) + pause))" +%H:%MZ)"
      echo "::error title=GitHub rate limit::rate-limited until $until_z; not waiting ${pause}s: the job ends first (JOB_END_EPOCH). Rerun after $until_z."
      exit 1
    fi
    sleep "$pause"
  done
}
reply="$RUNNER_TEMP/compile-check.json"
url="$RESULTS/$SHA?repo=${REPO/\//%2F}${PR:+&pr=$PR}"
# Why: 2026-11-24-compile-status-1.md
if [[ -n "${PR:-}" ]]; then
  tip_code="$(bash "$(dirname "${BASH_SOURCE[0]}")/../timeout.sh" 30 curl -sS -o "$reply" -w '%{http_code}' --connect-timeout 10 --max-time 20 "$url&phase=tip" 2>/dev/null)" || tip_code=000
  if [[ "$tip_code" == 200 ]] && jq -e --arg sha "$SHA" --arg repo "$REPO" '
      .sha == $sha and .repo == $repo and .recipe_version == 2 and
      .configuration == "release-onone" and .state == "awaiting_land" and
      .status_poster == "controller"' "$reply" >/dev/null 2>&1; then
    echo "state=awaiting_land" >> "$GITHUB_OUTPUT"
    echo "::notice title=Compile check::$SHA: Release compile deferred to land"
    exit 0
  fi
fi
# Why: note-463
post pending "The Release compile (-Onone) of this head is running" "$RUN_URL" "${PENDING_BUDGET:-30}" \
  || echo "::warning title=Compile check::no pending cmux-next/compile on $SHA; the verdict still posts"
state="" down="" last="" reads=0
# Why: note-82 (compile-status: the results service down)
ok_at=$SECONDS  # the last usable answer (200 or 404): one start time, before the first read
# Why: note-10 (the controller posts the status itself)
controller="" poster_unknown="${PR:+1}"
# Why: note-554
superseded="" head_read=""
tip_moved() {  # a push head whose branch moved on: the controller's newer tip check covers it
  [[ -z "${PR:-}" && "${SUPERSEDED_GATE:-1}" != 0 && -z "$head_read" ]] || return 1
  head_read=1
  local head
  head="$(bash "$(dirname "${BASH_SOURCE[0]}")/../timeout.sh" 30 git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=15 ls-remote \
    "${GITHUB_SERVER_URL:-https://github.com}/$REPO.git" "${GITHUB_REF:-refs/heads/feat-cmux-next}" 2>/dev/null |
    awk 'NR==1{print $1}')" || head=""
  [[ "$head" =~ ^[0-9a-f]{40}$ && "$head" != "$SHA" ]]
}
controller_posts() {  # the reply in $1 is a non-terminal receipt of this head the controller posts
  [[ -n "${PR:-}" ]] && jq -e --arg sha "$SHA" --arg repo "$REPO" '.sha == $sha and .repo == $repo and
    .recipe_version == 2 and .configuration == "release-onone" and .status_poster == "controller" and
    (.state == "queued" or .state == "running")' "$1" >/dev/null 2>&1
}
for probe in 1 2; do
  code="$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 20 "$url&wait=1" 2>/dev/null)" || true
  [[ "${code:=000}" =~ ^(000|52[0-9]|530)$ ]] || { [[ "$code" =~ ^(200|404)$ ]] && ok_at=$SECONDS; break; }
  (( probe == 2 )) && down="HTTP $code" || sleep "${PROBE_GAP:-30}"
done
while [[ -z "$down" && -z "$controller" ]]; do
  # Why: note-520
  end=$(( deadline < ok_at + ${BAD_BOUND:-300} ? deadline : ok_at + ${BAD_BOUND:-300} ))
  left=$((end - SECONDS))
  (( left > 1 )) || break
  wait=$(( left > 60 ? left - 30 : left / 2 )); wait=$(( wait < 1800 ? wait : 1800 ))
  [[ -z "$poster_unknown" ]] || wait=1
  code="$(bash "$(dirname "${BASH_SOURCE[0]}")/../timeout.sh" "$left" curl -sS -o "$reply" -w '%{http_code}' --connect-timeout 10 \
    --max-time "$left" "$url&wait=$wait")" || true
  case "${code:=000}" in
    200) reads=$((reads + 1)) ok_at=$SECONDS last=""
      state="$(jq -r --arg sha "$SHA" --arg repo "$REPO" '
        if .sha != $sha or .repo != $repo or .recipe_version != 2 or .configuration != "release-onone"
        then "mismatch" else (.state // "") end' "$reply" 2>/dev/null || echo unreadable)"
      echo "read $reads: $state"
      case "$state" in pass|fail|unavailable|mismatch|unreadable) break ;; esac
      [[ "$state" == superseded ]] && tip_moved && { superseded=1; break; }
      controller_posts "$reply" && { controller=1; break; }
      poster_unknown="" ;;
    404) ok_at=$SECONDS last="" ;;  # no result yet
    *) last="HTTP $code"; echo "::warning title=Compile check::the results service answered HTTP $code for $SHA" ;;
  esac
  gap=$(( end - SECONDS < ${READ_GAP:-30} ? end - SECONDS : ${READ_GAP:-30} ))
  (( gap <= 0 )) || sleep "$gap"
done
# Why: note-521
[[ -z "$down" && -n "$last" ]] && down="$last for $((SECONDS - ok_at)) s"
echo "state=${state:-none}" >> "$GITHUB_OUTPUT"
if [[ -n "$superseded" ]]; then
  by="$(jq -r '.superseded_by // empty' "$reply" 2>/dev/null || true)"
  [[ "$by" =~ ^[0-9a-f]{7,40}$ ]] || by="a newer push"
  post error "[no-verdict] [superseded] The controller checks ${by:0:12} instead; that tip check covers this commit" "$RUN_URL" || true
  echo "::notice title=Compile check::superseded push $SHA: the controller checks ${by:0:12} instead and the branch moved on; no 40-minute wait"
  exit 0
fi
if [[ -n "$controller" ]]; then
  echo "::notice title=Compile check::$SHA: the controller posts cmux-next/compile itself"
  exit 0
fi
if [[ -n "$down" ]]; then
  # Why: note-83 (compile-status-handoff)
  if [[ "$FALLBACK" == true ]]; then
    echo "handoff=$down" >> "$GITHUB_OUTPUT"
    post pending "The results service is down ($down); the Mac Release compile decides this head" "$RUN_URL" \
      || { echo "::error title=Compile check::could not post the handoff status"; exit 1; }
    echo "::warning title=Compile check::results service down ($down); compile-status-handoff posts the Mac Release compile's verdict"
    exit 0
  fi
  # Why: note-346 (overflow handoff)
  if [[ -n "${PR:-}" ]]; then
    post pending "[overflow] Results service down ($down); the overflow compile of this head posts the verdict" "$RUN_URL" \
      || { echo "::error title=Compile check::could not post the overflow handoff status"; exit 1; }
    echo "::warning title=Compile check::results service down ($down); the overflow compile posts cmux-next/compile for $SHA"
    exit 0
  fi
  # Why: 2026-11-24-compile-status-down-superseded.md
  if tip_moved; then
    post error "[no-verdict] [superseded] Results service down ($down); the branch moved on and its newer tip check covers this commit" "$RUN_URL" || true
    echo "::notice title=Compile check::results service down ($down) for superseded push $SHA; the branch moved on"
    exit 0
  fi
  # Why: note-84 ([no-verdict])
  post error "[no-verdict] No compile verdict: results service down ($down); no fallback compile runs here, re-run this job" "$RUN_URL" || true
  echo "::error title=Compile check::cmux-next/compile is not a pass for $SHA (results service down, $down)"
  exit 1
fi
log_url="$(jq -r '.log_url // empty' "$reply" 2>/dev/null || true)"
post_said=""
[[ "$log_url" =~ ^https://github\.com/ ]] || log_url="$RUN_URL"
case "$state" in
  pass) post success "The app compiled and linked in SwiftPM Release (-Onone)" "$log_url" && exit 0 ;;
  fail) post failure "The app did not compile in SwiftPM Release (-Onone); see the log" "$log_url" || true ;;
  unavailable) post failure "[no-verdict] The compile check gave no verdict (unavailable); re-run this job" "$RUN_URL" || true ;;
  mismatch|unreadable) post failure "[no-verdict] The compile result does not match this head; re-run this job" "$RUN_URL" || true ;;
  *) post failure "[no-verdict] No compile result for this head in 40 minutes${state:+ (last: $state)}" "$RUN_URL" || true ;;
esac
# Why: note-522
[[ -z "$post_said" ]] || echo "::error title=Compile check::NO_VERDICT: GitHub refused the cmux-next/compile verdict (${state:-no result}) for $SHA ($post_said); its status stays as last posted: re-run this job, $RUN_URL"
echo "::error title=Compile check::cmux-next/compile is not a pass for $SHA (${state:-no result})"
exit 1
