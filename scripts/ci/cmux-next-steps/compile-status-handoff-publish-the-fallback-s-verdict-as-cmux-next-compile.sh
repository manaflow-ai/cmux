#!/usr/bin/env bash
# cmux-next.yml compile-status-handoff: "Publish the fallback's verdict as cmux-next/compile".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -uo pipefail
# Why: note-548
post_end=$((SECONDS + ${POST_END_SECONDS:-3240}))
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "::error title=Compile check::bad head sha '$SHA'"; exit 1; }
# Why: note-549
case "$FAST/$MAC" in
  success/pass/*|*/success) state=success d="The Release compile (fallback) compiled this head; the results service was down" ;;
  */fail/*|*/failure) state=failure d="The Release compile (fallback) failed at this head; see its log" ;;
  *) state=error d="[no-verdict] No compile verdict: results service was down ($DOWN) and no fallback compile ran; re-run all jobs" ;;
esac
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
post "$state" "$d" "$RUN_URL" \
  || { echo "::error title=Compile check::NO_VERDICT: could not post the fallback's verdict ($state) for $SHA (${post_said:-refused}); its status stays as last posted: re-run this job, $RUN_URL"; exit 1; }
echo "cmux-next/compile: $state ($d)"
# Why: note-550
[[ "$state" != error ]] || { echo "::error::no verdict: cmux-next/compile for $SHA: the results service was down and no fallback compile ran ($FAST/$MAC); re-run all jobs"; exit 3; }
[[ "$state" == success ]] || { echo "::error title=Compile check::the Release compile (fallback) of $SHA failed ($FAST/$MAC); see its log"; exit 1; }
