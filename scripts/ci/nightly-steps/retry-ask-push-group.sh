#!/usr/bin/env bash
# nightly.yml retry-nightly-next: "Ask the push group for the newest head". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the job's env: sets every input. The retry builds the head; a stale
# retry waits in resolve-leave-build-slot.sh for the tick to promote a newer buildable commit, and leaves to it.
set -euo pipefail
tries=$(( ${RETRY:-0} + 1 ))
if [ "$tries" -gt 2 ]; then
  # The owner hears it: a comment on the nightly-next-feed-stale issue with the head, the failing step and its
  # error line, not only a warning nobody reads (2026-11-18/19: the feed went 24 h stale behind four such runs).
  echo "::warning::nightly-next failed after two retries in a row; the next push starts the loop again"
  python3 "$(dirname "${BASH_SOURCE[0]}")/../nightly_next_retry_exhausted.py" \
    --repo "$GITHUB_REPOSITORY" --run-id "$RUN_ID" --attempt "$RUN_ATTEMPT" --sha "$SHA"
  exit $?
fi
# A retry that repeats at once the GitHub call that just failed recovers nothing: run 45744507889 (2026-11-26)
# got "could not create workflow dispatch event: HTTP 500" once and the loop stopped. Each read and the dispatch
# back off (RETRY_BACKOFF_SECONDS, 30 60 120 240 by default, about 7.5 min in all) and are tried again; before a
# later dispatch the head is read again, so a push that moved it meanwhile still takes the slot.
#
# A retry of a commit feat-cmux-next has moved past rebuilds a source the tip may already have fixed (run 45589863477
# rebuilt 92c8d92d9, whose Cargo.toml the tip had fixed, while 6c8931ce2 waited). So when feat-cmux-next moved, ask
# main's tick to promote the newest buildable commit first, then still dispatch the retry: the retry's resolve step
# (resolve-leave-build-slot.sh, LOOP_RETRY) waits for that promotion and leaves to it, or builds this commit when the
# tick has nothing newer to promote. Exiting after the ask stopped the loop whenever the tick promoted nothing: run
# 47119512554 of a036303e9 (2026-12-03) was refused on its signer after 3600 s, the tick found every newer commit
# unpromotable (app FFI pin lag, unpublished cmux-tui trees), and no nightly-next build started for over 2 h.
read -r -a backoff < <(printf '%s\n' "${RETRY_BACKOFF_SECONDS:-30 60 120 240}")
# Bounded against a spent API hour (run 48514857455, 2026-12-10: this step sat 44 min while gh_budget_wait.sh waited
# for the installation's reset, and NIGHTLY had no publisher meanwhile). Branch heads are read with git ls-remote,
# which costs no API quota; the API read is only the fallback. Each remaining gh call (the tick ask, the dispatch)
# waits at most RETRY_GH_WAIT_SECONDS in all for a reset, not gh_budget_wait.sh's hour.
export GH_BUDGET_WAIT_MAX_SECONDS="${RETRY_GH_WAIT_SECONDS:-300}"
# The sha of refs/heads/$1: git ls-remote first (anonymous, no API quota, no job header), then the API without waiting.
ref_sha() {
  local sha
  sha=$(bash "$(dirname "${BASH_SOURCE[0]}")/../timeout.sh" "${GH_CALL_SECONDS:-30}" \
    git -c http.extraheader= ls-remote "${GITHUB_SERVER_URL:-https://github.com}/$GITHUB_REPOSITORY.git" "refs/heads/$1" \
    2>/dev/null | awk 'NR == 1 {print $1}') || sha=
  if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    sha=$(GH_BUDGET_WAIT_MAX_SECONDS=0 bash "$(dirname "${BASH_SOURCE[0]}")/../timeout.sh" "${GH_CALL_SECONDS:-30}" \
      gh api "repos/$GITHUB_REPOSITORY/git/ref/heads/$1" --jq .object.sha 2>/dev/null) || sha=
  fi
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] && echo "$sha"
}
attempt=0
asked_tick=
tick_tip=
dead_head=
while :; do
  if head=$(ref_sha nightly-next) && [ -n "$head" ]; then
    if [ "$head" != "$SHA" ] && [ "$head" != "$dead_head" ]; then
      # The hand-off is real only while the head's run can still build. A run whose admission already ended as a
      # duplicate builds nothing (2026-12-10, 3422f101ec28: runs 48596190009 and 48597550271 ended as duplicates
      # of this run's reservation, this step deferred to them, and NIGHTLY published nothing 16:12Z-17:38Z).
      # nightly_next_head_handoff.py exits 3 only for that; any other answer keeps the hand-off.
      handoff=0
      dead=$(python3 "$(dirname "${BASH_SOURCE[0]}")/../nightly_next_head_handoff.py" "$GITHUB_REPOSITORY" "$head" 2>/dev/null) || handoff=$?
      if [ "$handoff" != 3 ]; then
        echo "nightly-next moved to $head: its push run takes the group's pending place, so no retry"
        exit 0
      fi
      dead_head=$head
      echo "nightly-next moved to $head, but its runs ended as duplicates (${dead#duplicate }): nothing takes the group's pending place, so retry"
    fi
    if [ -z "$asked_tick" ]; then
      asked_tick=1
      tip=$(ref_sha feat-cmux-next || true)
      if [[ "$tip" =~ ^[0-9a-f]{40}$ && "$tip" != "$SHA" ]]; then
        if bash "$(dirname "${BASH_SOURCE[0]}")/../timeout.sh" "${GH_CALL_SECONDS:-30}" \
            gh workflow run nightly-next-tick.yml --repo "$GITHUB_REPOSITORY" --ref main; then
          tick_tip=$tip
          echo "feat-cmux-next moved to $tip: asked main's tick to promote the newest buildable commit; the retry of $SHA leaves to it, or builds $SHA when nothing newer is promotable"
        else
          echo "::warning::could not ask main's nightly-next tick; retrying $SHA as before"
        fi
      fi
    fi
    # A retry of a commit another run already published (or is building) builds it twice on the signer.
    if same="$(python3 "$(dirname "${BASH_SOURCE[0]}")/../nightly_next_same_sha_run.py" "$GITHUB_REPOSITORY" "$SHA" "$RUN_ID" --building 2>/dev/null)"; then
      echo "run ${same##* } (${same% *}) already has this commit: no retry"
      exit 0
    fi
    if python3 "$(dirname "${BASH_SOURCE[0]}")/../nightly_next_retry_guard.py" "$GITHUB_REPOSITORY" "$SHA" "$RUN_ID" ${tick_tip:+--tip "$tick_tip"}; then
      exit 0
    fi
    if [ "${GITHUB_EVENT_NAME:-}" = push ] && [ "${RUN_ATTEMPT:-}" = 1 ] \
        && python3 "$(dirname "${BASH_SOURCE[0]}")/../nightly_sealed_checkpoint_suppress.py" \
          --repo "$GITHUB_REPOSITORY" --run-id "$RUN_ID" --attempt "$RUN_ATTEMPT" --sha "$SHA" --event "$GITHUB_EVENT_NAME"; then
      exit 0
    fi
    echo "retry $tries of 2 after run $RUN_ID attempt $RUN_ATTEMPT: build the nightly-next head again"
    if dispatch=$(gh workflow run nightly.yml --repo "$GITHUB_REPOSITORY" --ref nightly-next -f nightly_next_loop_retry="$tries" 2>&1); then
      printf '%s\n' "$dispatch"
      exit 0
    fi
    printf '%s\n' "$dispatch" >&2
    # Run 49398687440 spent its last attempt 100 s before the local reserve reopened. Extend only the
    # last sleep for a reachable reset. The next iteration still checks the head and competing builds.
    reserve='held for NIGHTLY attest and publish until ([1-9][0-9]{9}) \(scripts/ci/api_call_log/gh,'
    if [ "$((attempt + 1))" -eq "${#backoff[@]}" ] && [[ "$dispatch" =~ $reserve ]]; then
      delay=$((BASH_REMATCH[1] + 2 - $(date +%s)))
      extra=$((delay - backoff[attempt]))
      if [ "$extra" -gt 0 ] && [ "$extra" -le 300 ] && [ "$extra" -le "$GH_BUDGET_WAIT_MAX_SECONDS" ]; then
        backoff[$attempt]=$delay
      fi
    fi
    what="the dispatch"
  else
    what="reading the nightly-next head"
  fi
  if [ "$attempt" -ge "${#backoff[@]}" ]; then
    echo "::error title=nightly-next retry::$what failed $((attempt + 1)) times over $(( ${backoff[*]/%/+} 0 )) s; the next push starts the loop again"
    exit 1
  fi
  echo "::warning title=nightly-next retry::$what failed; trying again in ${backoff[$attempt]} s"
  sleep "${backoff[$attempt]}"
  attempt=$((attempt + 1))
done
