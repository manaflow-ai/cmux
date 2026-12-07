#!/usr/bin/env bash
# nightly.yml resolve-nightly-cmux-tui-client: "Leave the build slot to a newer nightly-next push". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
#
# Latest wins (docs/ci/nightly-workflow-notes.md#note-16). A run leaves the slot, before any build job starts, when
# nightly-next moved past its commit: the newer push's run is pending in the same group and builds the head.
# A stale run waits here for that move first: a loop retry (it rebuilds a commit that just failed), or a push run that
# sat YIELD_STALE_MINUTES or more in the group behind another build, while feat-cmux-next has commits after it.
# Main's tick does not count a run in this step as building (nightly_next_rolling.py, LEAVE_SLOT_STEP), so its
# next pass (the finished build's tick, or the 5-minute cron) promotes the newest buildable commit and this run
# leaves. Run 43558081148 of a22a4eb1 waited 23 min behind another build, started at 05:06 with 20 newer commits on
# feat-cmux-next and failed; its retry 43560964857 built a22a4eb1 again: 60.9 min from landing to the feed.
# With nothing promoted at the one read the run builds its own commit at once (no poll loop). A fresh push run never waits.
# A push run's wait is the time before its first job was queued (from this attempt's start: run_started_at) plus
# each started job's own queue time (created_at to started_at; a job is created when its needs end): its own decide
# and resolve steps are not waiting. Counted from creation to this step, run 44893172356 of 89a0aaea (2026-11-21) read 6 min (1.4 min
# of decide, 4.8 of "Build the tip while its tree publishes", in a group of its own: NIGHTLY_NEXT_ONE_JOB=on gives
# every push run one), waited the whole YIELD_MINUTES for a promotion nothing asked for and built its commit 6 min late.
# IN_SLOT=1: nightly-next-one's first step, once its group (nightly-next-one-push) admits it. A run that waited
# YIELD_STALE_MINUTES or more at that slot (from resolve's end) is stale the same way, and one that leaves sets
# LEFT_SLOT=1 in the job's env: every later build and publish step skips, so it ends green with nothing cancelled.
# At the slot (IN_SLOT=1) a stale run waits for nothing on the signing Mac (2026-11-19). Of 83.0 Mac-minutes that 29
# nightly-next runs with no feed held, 63.5 were this step waiting for main's next tick to promote (run 44014825385:
# 24.7 min, partly gh_budget_wait.sh's hour-long rate-limit wait). Leo: "if i wait for the nightly then i might as well
# just update to the thing". So it asks main's tick at once (gh workflow run nightly-next-tick.yml, bounded, fail-open)
# and leaves with pending=true; wake-nightly-next-tick, on a nightly-only mini, then dispatches the loop's retry of
# this commit unless nightly-next already moved (nightly-steps/slot-left-retry.sh). That retry waits for the promotion
# in resolve (this script without IN_SLOT, off the signing Mac) and leaves to it, or builds this commit after
# YIELD_MINUTES. The loop's last retry (LOOP_RETRY 2) has no retry after it, so at the slot it asks the tick and builds.
# Every gh call here is bounded (timeout.sh) and never waits through a rate limit (GH_BUDGET_WAIT_MAX_SECONDS=0): a
# refused or slow read is unknown, which keeps the slot and builds, as before.
# Env: TIP_SHA, REPOSITORY, GH_TOKEN; LOOP_RETRY (nightly_next_loop_retry); SUPERSEDE_SKIP (vars.NIGHTLY_NEXT_SUPERSEDE_SKIP,
# a push run leaves without waiting only with 1); YIELD_STALE_MINUTES (5), YIELD_MINUTES (6), YIELD_POLL_SECONDS (15);
# GH_CALL_SECONDS (30, each gh call's bound).
set -euo pipefail
export GH_BUDGET_WAIT_MAX_SECONDS=0
here="$(dirname "${BASH_SOURCE[0]}")"
gh_bounded() { bash "$here/../timeout.sh" "${GH_CALL_SECONDS:-30}" gh "$@"; }
next_head() { gh_bounded api "repos/$REPOSITORY/git/ref/heads/nightly-next" --jq .object.sha 2>/dev/null || true; }
# The wait reads the ref with git ls-remote against the public repository: no API budget
# (tests/test_ci_no_github_token_polling.py). It reads through origin-net.sh's remote_refs, one try per poll
# (the loop is the retry): a remote that does not answer is named and reads as "not moved yet", never as a ref.
# shellcheck source=scripts/cmux-next/lib/origin-net.sh
source "$here/../../cmux-next/lib/origin-net.sh"
poll_head() {
  local refs
  if refs="$(ORIGIN_NET_TRIES=1 remote_refs . "${NIGHTLY_NEXT_REMOTE:-https://github.com/$REPOSITORY}" refs/heads/nightly-next)"; then
    printf '%s\n' "$refs" | cut -f1
  fi
}
moved() { [[ "$1" =~ ^[0-9a-f]{40}$ && "$1" != "$TIP_SHA" ]]; }
# The run of the commit nightly-next moved to, so a yielded run names what built instead of reading as a plain success.
newer_run_url() {
  gh_bounded run list --repo "$REPOSITORY" --workflow nightly.yml --branch nightly-next --limit 20 --json headSha,url \
    --jq ".[] | select(.headSha == \"$1\") | .url" 2>/dev/null | head -n 1 || true
}
leave() {
  echo "superseded=true" >> "$GITHUB_OUTPUT"
  if [[ -n "${IN_SLOT:-}" ]]; then echo "LEFT_SLOT=1" >> "$GITHUB_ENV"; fi
  yielded_to="$(newer_run_url "$1")"
  {
    echo "### Yielded, built nothing"
    echo "- this run's commit \`$TIP_SHA\` yielded to \`$1\` (${yielded_to:-the run of the newer push}); nothing from this run is published."
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  echo "::warning title=Yielded, nothing published::nightly-next moved from $TIP_SHA to $1; this run built nothing and yielded to ${yielded_to:-the run of the newer push}"
  exit 0
}
current="$(next_head)"
if moved "$current" && [[ -n "${LOOP_RETRY:-}" || "${SUPERSEDE_SKIP:-}" == 1 ]]; then
  leave "$current"
fi
minutes_since() { python3 -c 'import datetime as d,sys; print(int((d.datetime.now(d.timezone.utc)-d.datetime.fromisoformat(sys.argv[1].replace("Z","+00:00"))).total_seconds()//60))' "$1" 2>/dev/null; }
# Whole minutes from ISO time $1 to ISO time $2; nothing when either is not a time.
minutes_between() { python3 -c 'import datetime as d,sys; t=lambda v: d.datetime.fromisoformat(v.replace("Z","+00:00")); print(int((t(sys.argv[2])-t(sys.argv[1])).total_seconds()//60))' "$1" "$2" 2>/dev/null; }
stale=""
if [[ -n "${IN_SLOT:-}" ]]; then
  # The wait at the slot: from this run's resolve job's end (nightly-next-one queued then) to nightly-next-one's
  # start (the group admitted it and a runner took it). A retry's age was already counted before the slot; here only
  # the slot wait counts, so a run admitted at once builds at once. Not up to now: the job's own runner set-up and
  # checkout are not a wait behind another build. Retry 46215755555 of b9665b95 (2026-11-29) was admitted at once at
  # 02:33:47 on cmux15, spent 9.6 min in "Set up runner", read "waited 10 min at the slot" at 02:44 and left the free
  # Mac; with its own retry counted as building, main's tick promoted nothing and no build started until 02:55.
  # With no start time in the answer (an older reading), it counts to now as before.
  if slot="$(gh_bounded api "repos/$REPOSITORY/actions/runs/${GITHUB_RUN_ID:-0}/attempts/${GITHUB_RUN_ATTEMPT:-1}/jobs?per_page=100" \
      --jq '[(.jobs[] | select(.name == "resolve-nightly-cmux-tui-client") | .completed_at), (.jobs[] | select(.name == "nightly-next-one" and .started_at != null) | .started_at)] | join(" ")' 2>/dev/null)"; then
    read -r ended admitted _ < <(printf '%s\n' "$slot") || true
    waited=""
    if [[ -n "${admitted:-}" ]]; then waited="$(minutes_between "$ended" "$admitted" || true)"; else waited="$(minutes_since "${ended:-}" || true)"; fi
    if [[ "$waited" =~ ^-?[0-9]+$ ]] && (( waited >= ${YIELD_STALE_MINUTES:-5} )); then
      stale="a run that waited $waited min at nightly-next-one's push slot"
    fi
  fi
elif [[ -n "${LOOP_RETRY:-}" ]]; then
  stale="a loop retry of $TIP_SHA"
elif created="$(gh_bounded api "repos/$REPOSITORY/actions/runs/${GITHUB_RUN_ID:-0}" --jq '.run_started_at // .created_at' 2>/dev/null)" \
  && queued="$(gh_bounded api "repos/$REPOSITORY/actions/runs/${GITHUB_RUN_ID:-0}/attempts/${GITHUB_RUN_ATTEMPT:-1}/jobs?per_page=100" \
    --jq '[.jobs[] | select(.started_at != null and .created_at != null)] | "\(map(.created_at) | min) \(map((.started_at | fromdateiso8601) - (.created_at | fromdateiso8601)) | add)"' 2>/dev/null)" \
  && [[ "$queued" =~ ^([0-9T:Z-]+)\ ([0-9]+)$ ]] \
  && before="$(minutes_between "$created" "${BASH_REMATCH[1]}")" \
  && waited=$(( before + BASH_REMATCH[2] / 60 )) \
  && (( waited >= ${YIELD_STALE_MINUTES:-5} )); then
  stale="a push run that waited $waited min for the build slot"
fi
tip="$(gh_bounded api "repos/$REPOSITORY/git/ref/heads/feat-cmux-next" --jq .object.sha 2>/dev/null || true)"
if [[ -z "$stale" || ! "$tip" =~ ^[0-9a-f]{40}$ || "$tip" == "$TIP_SHA" ]]; then
  echo "superseded=false" >> "$GITHUB_OUTPUT"
  exit 0
fi
if [[ -n "${IN_SLOT:-}" ]]; then
  # Already promoted: the newer push's run builds it (one read, in the job's first minute).
  current="$(poll_head)"
  moved "$current" && leave "$current"
  # A run that reached the signer builds (2026-12-06). It used to leave here for a newer commit on feat-cmux-next
  # that nightly-next had not taken yet: run 47630050893 of 51c9810f3 read "waited 54 min at the slot" on its
  # rerun (resolve's end came from attempt 1, which had built, signed and notarized), left the free signing Mac at
  # 09:51 and a retry started the build over. With NIGHTLY_NEXT_SLOTS signer slots the newer commit builds beside
  # this one, so leaving frees a Mac nothing waits for and costs a whole build. Main's tick is still asked at once,
  # so the newest buildable commit is promoted and builds in another slot meanwhile.
  if gh_bounded workflow run nightly-next-tick.yml --repo "$REPOSITORY" --ref main; then
    echo "asked main's nightly-next tick to promote the newest buildable commit"
  else
    echo "::warning::could not ask main's nightly-next tick; wake-nightly-next-tick asks again when this job ends"
  fi
  echo "$stale, and feat-cmux-next is at $tip; nightly-next has not moved past $TIP_SHA: building it now (a run at the signer never leaves for an unpromoted commit)"
  echo "superseded=false" >> "$GITHUB_OUTPUT"
  exit 0
fi
# One read, no wait (Leo: "no slot handoff waits"): a stale run used to poll here up to 6 min for the tick to promote
# a newer commit (run 45562645699 sat 6.2 min and built its own commit). Now it leaves only when nightly-next has
# already moved; otherwise it builds at once. The newer push's own run still builds the head and publishes after it.
echo "$stale, and feat-cmux-next is at $tip: one read of nightly-next, no wait"
current="$(poll_head)"
moved "$current" && leave "$current"
echo "nightly-next has not moved past $TIP_SHA; building it"
echo "superseded=false" >> "$GITHUB_OUTPUT"
