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
# of decide, 4.8 of "Build the tip while its tree publishes", in a group of its own: NIGHTLY_NEXT_ONE_JOB unset or on gives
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
# It builds too when no commit after its own has a published tree and a passing Release compile (newer_marked, below):
# the tick promotes only those (or the tip, tree-pending), so leaving would only bring this commit back two retries later.
# Every gh call here is bounded (timeout.sh) and never waits through a rate limit (GH_BUDGET_WAIT_MAX_SECONDS=0): a
# refused or slow read is unknown, which keeps the slot and builds, as before.
# Env: TIP_SHA, REPOSITORY, GH_TOKEN; LOOP_RETRY (nightly_next_loop_retry); SUPERSEDE_SKIP (vars.NIGHTLY_NEXT_SUPERSEDE_SKIP,
# a push run leaves without waiting only with 1); YIELD_STALE_MINUTES (5), YIELD_MINUTES (6), YIELD_POLL_SECONDS (15);
# GH_CALL_SECONDS (30, each gh call's bound); SAME_SHA_WAIT_MINUTES (30), SAME_SHA_POLL_SECONDS (60).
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
# Whether the run of the commit nightly-next moved to ($1) is already building: a build or signer job in progress or
# done green on its latest attempt. 0 building, 1 not yet (its own build has not started), 2 unread.
# Yielding to a run that has not started building made a livelock (2026-12-16): promotions came every ~8 min and each
# push run spent ~10 min in decide and resolve, so every stale run left for a newer one that left in turn. Runs 07:53
# (cancelled by supersede-queued), 08:02 (yielded to 08:10), 08:10 (cancelled), 08:24 (yielded to 08:33): the first
# compile started at 08:46 and the feed lag reached 125 min. A run leaves only for a newer run that already builds;
# otherwise it builds its own commit, and publish's latest-wins recheck keeps the feed ordered.
newer_building() {
  local id n
  id="$(gh_bounded run list --repo "$REPOSITORY" --workflow nightly.yml --branch nightly-next --limit 20 \
    --json headSha,databaseId --jq ".[] | select(.headSha == \"$1\") | .databaseId" 2>/dev/null | head -n 1 || true)"
  [[ "$id" =~ ^[0-9]+$ ]] || return 2
  n="$(gh_bounded api "repos/$REPOSITORY/actions/runs/$id/jobs?per_page=100&filter=latest" \
    --jq '[.jobs[] | select(.name | test("^(nightly-next-build|nightly-next-prebuild|nightly-next-one|build-nightly-app)$"))
          | select(.status == "in_progress" or (.status == "completed" and .conclusion == "success"))] | length' \
    2>/dev/null)" || return 2
  [[ "$n" =~ ^[0-9]+$ ]] || return 2
  (( n > 0 )) && return 0
  return 1
}
# leave_if_newer_builds <sha>: leave for the newer run only once it builds (above); otherwise keep the slot.
leave_if_newer_builds() {
  local rc=0
  newer_building "$1" || rc=$?
  if (( rc == 0 )); then leave "$1"; fi
  if (( rc == 1 )); then
    echo "nightly-next moved to $1, but its run has not started building: building $TIP_SHA instead of yielding (no yield chain)"
  else
    echo "nightly-next moved to $1, and its run's jobs did not read: building $TIP_SHA (an unread answer keeps the slot)"
  fi
}
leave() {
  echo "superseded=true" >> "$GITHUB_OUTPUT"
  if [[ -n "${IN_SLOT:-}" ]]; then echo "LEFT_SLOT=1" >> "$GITHUB_ENV"; fi
  yielded_to="$(newer_run_url "$1")"
  # Not "${yielded_to:-...'s...}": macOS /bin/bash 3.2 reads an apostrophe inside ${...} in double quotes as a quote
  # and the whole script stops parsing (signing-keychain-macos.yml bash32-syntax, after cmux#75676).
  [[ -n "$yielded_to" ]] || yielded_to="the newer push's run"
  {
    echo "### Yielded, built nothing"
    echo "- this run's commit \`$TIP_SHA\` yielded to \`$1\` ($yielded_to); nothing from this run is published."
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  echo "::warning title=Yielded, nothing published::nightly-next moved from $TIP_SHA to $1; this run built nothing and yielded to $yielded_to"
  exit 0
}
# Another run can publish while this job waits for the signer. Recheck the resolved
# source before starting the build. A running sibling cannot prove publication.
# --or-ancestor: a source the feed already passed (an ancestor of every feed's published source) leaves too. The
# feed write refuses it at the end ("live source ... is newer than candidate source"), so building it only holds a
# signer for a whole build: 2026-12-10, run 48543677294 held one 69 min and attempt 2 of 48542727643 started at
# 13:33 for 6062c241e, 11 commits behind the live 7543f5568 since 12:49. No proof (a read failure) builds as before.
if [[ -n "${IN_SLOT:-}" && -n "${BUILD_SHA:-}" ]] &&
    why="$(bash "$here/../timeout.sh" 30 python3 "$here/../nightly_next_same_sha.py" --or-ancestor "$BUILD_SHA")"; then
  echo "superseded=true" >> "$GITHUB_OUTPUT"
  echo "LEFT_SLOT=1" >> "$GITHUB_ENV"
  if [[ "$why" == ancestor ]]; then
    echo "::notice title=Nightly already passed::the published source is newer than $BUILD_SHA (an ancestor of it); leaving the signer slot"
  else
    echo "::notice title=Nightly already published::the required feeds already contain $BUILD_SHA; leaving the signer slot"
  fi
  exit 0
fi
if [[ -n "${IN_SLOT:-}" && "${PREBUILT_APP:-}" == 1 ]]; then
  # nightly-next-build already compiled the Release app off-signer (~19 min) and lines 79-89 above confirmed the
  # live feeds neither contain BUILD_SHA nor a newer descendant. Yielding here when nightly-next moved to a newer
  # (not-yet-built) commit threw away finished compiles and caused 100% self-starvation (2026-12-11). Sign and
  # publish now; if a newer build finishes publishing first, publish-nightly's recheck still enforces latest-wins.
  echo "::notice title=Prebuilt app ready::nightly-next-build already compiled $TIP_SHA; signing and publishing instead of yielding"
  echo "superseded=false" >> "$GITHUB_OUTPUT"
  exit 0
fi
current="$(next_head)"
if moved "$current" && [[ -n "${LOOP_RETRY:-}" || "${SUPERSEDE_SKIP:-}" == 1 ]]; then
  leave "$current"
fi
# Another run at this commit already published it, or is building it past its own leave step: a second build of
# the same commit holds the signer and publishes nothing new (e32a221ab, 517fad3d8 on 2026-12-07;
# scripts/ci/nightly_next_same_sha_run.py; nightly_next_same_sha.py is the sha-only appcast proof since
# cmux-infra#1777). Unread counts as not published: the run builds as before.
# A run that is only building has not published: green here on its word alone hid run 48498576049's failure.
# Its retries 48501260228 and 48505871953 of de443f6260e0 (2026-12-10 08:04Z, 08:34Z) read it building, ended
# green with nothing built, and the owner failed at 09:04Z (its cmux-tui tree never published): the feed held
# 5357e4a7e, three green runs and no publish. Off the signer (no IN_SLOT) this run now waits for the owner: the
# feed holding the commit is a publish (green, below); the owner ending without one hands the build back to this
# run (it builds its own commit); the owner still building after SAME_SHA_WAIT_MINUTES fails this run red with
# that reason. A green nightly either published its commit or names the run that did.
owner_published() { # <run id>: 0 published, 1 the owner ended without publishing; exits 1 past the bound
  local deadline state
  deadline=$(( $(date -u +%s) + ${SAME_SHA_WAIT_MINUTES:-30} * 60 ))
  while :; do
    if bash "$here/../timeout.sh" 6 python3 "$here/../nightly_next_same_sha.py" "$TIP_SHA" 2>/dev/null; then return 0; fi
    state="$(gh_bounded api "repos/$REPOSITORY/actions/runs/$1" --jq '"\(.status) \(.conclusion)"' 2>/dev/null || true)"
    if [[ "$state" == completed\ * ]]; then
      bash "$here/../timeout.sh" 6 python3 "$here/../nightly_next_same_sha.py" "$TIP_SHA" 2>/dev/null && return 0
      echo "::notice title=Same commit, owner did not publish::run $1 ended ${state#completed } without publishing $TIP_SHA; this run builds it"
      return 1
    fi
    if (( $(date -u +%s) >= deadline )); then
      {
        echo "### Same commit, not published"
        echo "- run $1 was still building \`$TIP_SHA\` after ${SAME_SHA_WAIT_MINUTES:-30} min and the feed does not hold it; this run built nothing."
      } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
      echo "::error title=Same commit, not published::run $1 still building $TIP_SHA after ${SAME_SHA_WAIT_MINUTES:-30} min; the feed does not hold it and this run built nothing"
      exit 1
    fi
    sleep "${SAME_SHA_POLL_SECONDS:-60}"
  done
}
if same="$(python3 "$here/../nightly_next_same_sha_run.py" "$REPOSITORY" "$TIP_SHA" "${GITHUB_RUN_ID:-}" --building 2>/dev/null)" &&
    { [[ -n "${IN_SLOT:-}" || "${same% *}" != building ]] || owner_published "${same##* }"; }; then
  echo "superseded=true" >> "$GITHUB_OUTPUT"
  if [[ -n "${IN_SLOT:-}" ]]; then echo "LEFT_SLOT=1" >> "$GITHUB_ENV"; fi
  {
    echo "### Same commit, built nothing"
    echo "- run ${same##* } (${same% *}) already has \`$TIP_SHA\`; this run left the slot and published nothing."
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  echo "::notice title=Same commit, nothing built::run ${same##* } (${same% *}) already has $TIP_SHA; this run built nothing"
  exit 0
fi
minutes_since() { python3 -c 'import datetime as d,sys; print(int((d.datetime.now(d.timezone.utc)-d.datetime.fromisoformat(sys.argv[1].replace("Z","+00:00"))).total_seconds()//60))' "$1" 2>/dev/null; }
# Whole minutes from ISO time $1 to ISO time $2; nothing when either is not a time.
minutes_between() { python3 -c 'import datetime as d,sys; t=lambda v: d.datetime.fromisoformat(v.replace("Z","+00:00")); print(int((t(sys.argv[2])-t(sys.argv[1])).total_seconds()//60))' "$1" "$2" 2>/dev/null; }
stale=""
if [[ -n "${IN_SLOT:-}" ]]; then
  # The wait at the slot: from the latest prerequisite completion (resolve, signer pick, or off-signer
  # nightly-next-build) to nightly-next-one's start (the group admitted it and a runner took it). Measuring from
  # resolve alone counted nightly-next-build's ~19 min compile as "slot wait", marking every build stale and
  # causing 100% yields whenever nightly-next moved during compile (2026-12-11). A retry's age was already counted
  # before the slot; here only the slot wait counts, so a run admitted at once builds at once. Not up to now: the
  # job's own runner set-up and checkout are not a wait behind another build. Retry 46215755555 of b9665b95
  # (2026-11-29) was admitted at once at 02:33:47 on the signer Mac, spent 9.6 min in "Set up runner", read
  # "waited 10 min at the slot" at 02:44 and left the free Mac. With no start time in the answer, it counts to now.
  if slot="$(gh_bounded api "repos/$REPOSITORY/actions/runs/${GITHUB_RUN_ID:-0}/attempts/${GITHUB_RUN_ATTEMPT:-1}/jobs?per_page=100" \
      --jq '[(([.jobs[] | select(.name == "resolve-nightly-cmux-tui-client" or .name == "nightly-next-build" or .name == "pick-nightly-next-signer") | .completed_at | select(. != null)] | max) // empty), (.jobs[] | select(.name == "nightly-next-one" and .started_at != null) | .started_at)] | join(" ")' 2>/dev/null)"; then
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
# A fresh admission already has its verdict. A feature-tip read can only
# influence a stale run; avoid another API request on the signer or resolver.
if [[ -z "$stale" ]]; then
  echo "superseded=false" >> "$GITHUB_OUTPUT"
  exit 0
fi
tip="$(gh_bounded api "repos/$REPOSITORY/git/ref/heads/feat-cmux-next" --jq .object.sha 2>/dev/null || true)"
if [[ ! "$tip" =~ ^[0-9a-f]{40}$ || "$tip" == "$TIP_SHA" ]]; then
  echo "superseded=false" >> "$GITHUB_OUTPUT"
  exit 0
fi
# Whether a commit after TIP_SHA, up to $tip, has a published tree (tree-commit-marker.sh: a public read, no API
# budget). Main's tick promotes only such commits (or the tip, tree-pending), so with none of them a run that leaves
# the slot comes back to build its own commit: run 44935705074 of c3ddff (2026-11-21) left at 18:40 with nothing
# marked, its two retries yielded 6 min each (one failed on another Mac) and built c3ddff at 19:03, 24 min after the
# slot was free. A marked commit counts only with the tick's precheck too (prechecked, below): the tick refuses a
# marked commit with no passing Release compile, so leaving for it frees the Mac for nothing. 2026-12-01: baa7ead8
# left the free signing Mac at 06:19 and again at 06:53 for marked commits whose compile verdicts were "superseded"
# with no pass yet; the tick promoted nothing newer, retry 2 built baa7ead8 from 07:00, and the feed sat 144 min
# behind. Prints "marked <sha>" for the first marked, prechecked one, "none" when every read came back clean and none
# is both; anything else (a compare or marker read failure, more than NEWER_CHECK_MAX commits, the
# NEWER_CHECK_SECONDS bound) prints nothing, and the run leaves as before.
# prechecked <sha> <seconds>: 0 when main's tick's precheck (request-nightly-next.sh precheck) would pass it: the build
# fleet's Release compile verdict (one public read, no API budget) is pass, its superseding push's is, the service
# does not answer (the tick promotes unprechecked then), or the precheck is off. 1 for fail, pending or no verdict.
prechecked() {
  [[ "${NIGHTLY_NEXT_PRECHECK:-1}" != 0 ]] || return 0
  local word by
  word="$(verdict "$1" "$2")"
  if [[ "$word" == superseded:* ]]; then
    by="${word#superseded:}"
    word="$(verdict "$by" "$2")"
  fi
  [[ "$word" == pass || "$word" == down ]]
}
verdict() { # <sha> <seconds>: the read request-nightly-next.sh fleet_verdict makes (same URL, user agent and fields)
  local body code
  [[ "$1" =~ ^[0-9a-f]{40}$ ]] || { echo none; return 0; }
  body="$(curl -sS -A 'cmux-ci-fleet-compile-result/1' -w '\n%{http_code}' --connect-timeout 10 --max-time "$2" \
    "${CMUX_NIGHTLY_NEXT_PRECHECK_RESULTS:-https://gh-events.cmux.com/compile-checks/v1}/$1?repo=${REPOSITORY/\//%2F}" \
    2>/dev/null)" || { echo down; return 0; }
  code="${body##*$'\n'}"
  case "$code" in
    200) python3 -I -c '
import json, sys
try:
    r = json.loads(sys.argv[1])
except ValueError:
    print("none"); sys.exit()
ok = isinstance(r, dict) and r.get("sha") == sys.argv[2] and r.get("repo") == sys.argv[3] \
    and r.get("recipe_version") == 2 and r.get("configuration") == "release-onone"
by = (r.get("superseded_by") or "") if ok else ""
if ok and r.get("state") == "pass":
    print("pass")
elif ok and r.get("state") == "superseded" and len(by) == 40 and all(c in "0123456789abcdef" for c in by):
    print("superseded:" + by)
else:
    print("none")
' "${body%$'\n'*}" "$1" "$REPOSITORY" 2>/dev/null || echo none ;;
    404|429|503) echo none ;;
    *) echo down ;;
  esac
}
# A newer commit counts once its tree is ready: its tree-commit marker, else its own Rust-input tree published
# (tree-commit-marker.sh ready, RFD 0279), so a commit whose marker job is still queued does not hold this run back.
newer_marked() {
  local marker="$here/../../cmux-next/tree-commit-marker.sh" shas sha rc deadline left
  [[ -f "$marker" ]] || return 0
  shas="$(gh_bounded api "repos/$REPOSITORY/compare/$TIP_SHA...$tip" \
    --jq 'select(.status == "ahead" and .ahead_by == (.commits | length)) | .commits[].sha' 2>/dev/null)" || return 0
  [[ -n "$shas" ]] || return 0
  (( $(wc -l < <(printf '%s\n' "$shas")) <= ${NEWER_CHECK_MAX:-60} )) || return 0
  deadline=$(( $(date -u +%s) + ${NEWER_CHECK_SECONDS:-90} ))
  # Newest first: the tick promotes the newest buildable commit, and markers are written for a window from the tip.
  while IFS= read -r sha; do
    # Each read gets only the time left, so the reads together stay inside NEWER_CHECK_SECONDS.
    left=$(( deadline - $(date -u +%s) ))
    (( left > 0 )) || return 0
    (( left <= ${GH_CALL_SECONDS:-30} )) || left=${GH_CALL_SECONDS:-30}
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || return 0
    rc=0; bash "$here/../timeout.sh" "$left" bash "$marker" ready "$sha" >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0)
        left=$(( deadline - $(date -u +%s) ))
        (( left > 0 )) || return 0
        (( left <= ${GH_CALL_SECONDS:-30} )) || left=${GH_CALL_SECONDS:-30}
        if prechecked "$sha" "$left"; then echo "marked $sha"; return 0; fi
        echo "marked ${sha:0:12} is not prechecked (no passing Release compile): the tick would refuse it" >&2 ;;
      1) ;;
      *) return 0 ;;
    esac
  done < <(awk '{ l[NR] = $0 } END { for (i = NR; i > 0; i--) print l[i] }' < <(printf '%s\n' "$shas"))
  # A last read that ended past the bound is not a clean answer: leave as before.
  (( $(date -u +%s) <= deadline )) || return 0
  echo none
}
if [[ -n "${IN_SLOT:-}" ]]; then
  # Already promoted: the newer push's run builds it (one read, in the job's first minute).
  current="$(poll_head)"
  if moved "$current"; then leave_if_newer_builds "$current"; fi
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
if moved "$current"; then
  leave_if_newer_builds "$current"
else
  echo "nightly-next has not moved past $TIP_SHA; building it"
fi
echo "superseded=false" >> "$GITHUB_OUTPUT"
