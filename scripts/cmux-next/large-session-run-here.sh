#!/usr/bin/env bash
# large-session-run-here.sh: the large-session check on this Mac, one commit against another, with no build fleet.
#
#   large-session-run-here.sh BASE HEAD [--runs N] [--arms small,large] [--lanes LIST] [--only-lanes LIST]
#                             [--harness REF] [--who NAME] [--wait] [--detach] [--allow-small-host] [--build-only]
#                             [--loaded-ok] [--tag TAG] [--fixture 1500,15000] [--head-app APP] [--base-app APP]
#                             [--base-from RUN[:SIDE]] [--base-env NAME=VALUE]... [--head-env NAME=VALUE]...
#                             [-- BENCH ARGUMENTS...]
#   large-session-run-here.sh --verify PR [--target METRIC] [--who NAME] [--runs N] [--arms A,B] [--head-app APP] ...
#   large-session-run-here.sh --slot --who NAME [--limit SECONDS] [--wait] -- CMD [ARG...]
#   large-session-run-here.sh --status | --attach | --stop
#
# BASE and HEAD are commits or branches of manaflow-ai/cmux (the same one twice: that commit alone, N times, for a
# repro or a noise measurement). For each side it builds the app in the bench configuration (Release optimization, the
# debug.* verbs kept; scripts/reload.sh --config bench under this runner's own tag, cached by the app's sources, so two commits that
# differ only in scripts share one build), then runs scripts/cmux-next/large-session-bench.py on each app, the sides
# interleaved (base, head, head, base, ...), and writes one report.json per run plus summary.json and summary.html
# (large_session_summary.py). The bench script, the mock agent and the lanes come from one commit for both sides
# (--harness, default: the branch that carries the suite), so an app fix is measured by one ruler.
#
# Meant for a Mac mini nobody uses, called over ssh:
#   ssh mini-cmux20 '~/large-session/run-here.sh BASE HEAD --who NAME'
# (install: `git show REF:scripts/cmux-next/large-session-run-here.sh > ~/large-session/run-here.sh && chmod +x` there;
# a copy that is older than the harness's own is replaced by it at the start of a run).
#
# An ssh shell has no window server (launchd's Background session), and the app needs one. So the work runs as a
# launchd job of this account's logged-in console session (gui/UID, no root needed), and this command follows its
# log. The job goes on when the ssh connection drops: --attach follows it again, --stop ends it.
#
# Every build gets a tag of its own, ls-<who>-<sha8> (<who> from --who), so no two builds on a Mac ever share a
# DerivedData folder; pass --who. A built app stays at ~/large-session/builds/<full sha>/ (a link into the cache; the six apps
# used last are kept), so another task on the Mac that needs the bench app of the same commit takes it from there
# instead of building it; --build-only builds (or finds) the two commits' apps, prints the paths and measures nothing.
#
# --verify PR is the merge check of one pull request: feat-cmux-next against GitHub's merge of the pull request into it
# (refs/pull/PR/merge), small and large arm, one run, every lane, and a verdict page first in summary.html: launched and
# stayed up, state correct, no agent died, stalls over 100 ms, churn, conformance diffs, the row the author names
# (--target METRIC, a name from summary.json `metrics`) before and after, and every metric worse than base among those
# a noise measurement found stable (~/large-session/stable-metrics.json, a three-run summary.json; without it only
# counts are judged). A pull request that changes cmux-tui or acpmux needs its app built by hand and --head-app.
#
# A Mac that is kept quiet for timing can refuse to build: with a file ~/large-session/no-build there, a commit whose
# app is not in the cache ends the run with the cache key to bring (build with --build-only on another Mac, copy its
# cache/apps/<key> over). The mock agent's small cargo build is the suite's own and stays.
#
# --head-app and --base-app take a built `cmux DEV <tag>.app` for that side instead of building it (a commit this Mac
# cannot build, such as a side branch with no published cmux-tui); HEAD or BASE still names the commit in the report.
#
# --base-env and --head-env (each repeatable) make a switch pair: ONE app, two sides that differ only in the
# environment the app is started with (`COMMIT COMMIT --head-app APP --base-env SWITCH=0 --head-env SWITCH=1`). It is
# the cleanest comparison there is, the same binary on both sides, so nothing but the switch can differ, and it costs
# no build: the app is one bundle that is already there (--head-app, or the commit's own in the cache). The suite puts
# the pairs into the app's own environment at every launch of that side and reads them back from the running
# process; a side whose app was not started with what was asked is blind, never compared. Give each side an explicit
# value (0 and 1): a name left out on one side is whatever that build's default is, and the summary says so. Each
# side.json and report.json `run_here` gets `env` and `pair` ("switch"), and the summary names the pair by its
# switches. With two commits or two apps the pairs are still set, and the pair is no switch pair: the sides differ in
# more than the environment. The harness must have the suite's --app-env; an older one is refused before anything runs.
#
# A commit that is on no branch of the repository yet (a harness or a lane that is still to be handed in) comes as a git
# bundle: put NAME.bundle (`git bundle create NAME.bundle BASE..BRANCH`) into ~/large-session/bundles and name the
# commit by its full id as BASE, HEAD or --harness. Nothing is pushed anywhere for a run.
#
# --fixture SIZES builds (or finds) the saved-session fixtures of those sizes for HEAD's app and launches the app on
# each (scripts/perf-bench/session_fixture.py launch): build time, size, launch and memory, no suite. The suite's huge
# arm (--arms small,large,huge) then installs the cached fixture. Both need the same --tag: a fixture is its tag's.
#
# One run at a time on one Mac: the job's label is the lock, and ~/large-session/lock says who holds it. A second
# call prints the holder and exits 75 (--wait: waits for it instead).
#
# The Mac is shared with other measurements, so the timed part follows their convention: it holds ~/measure.lock (a
# folder made with mkdir, an `owner` file inside with the task and the start time; it waits while another task holds
# it and removes only its own), it does not start a build while another task is timing, and it does not start timing
# while a compiler or build of anybody's is running (it waits, at most LARGE_SESSION_QUIET_WAIT seconds, then exits
# 75; it never holds the lock while it waits for a build). --loaded-ok times anyway: for a check of counts or of the
# harness itself, never for a time anybody will compare. Each report.json gets `run_here`: the side and commit, `uptime` before and after, and the builds seen on the
# Mac before, during and after the run.
#
# A side timed beside somebody else's work is void for timings. While a side is timed the Mac is looked at every
# LARGE_SESSION_LOOK_SECONDS (10) for two things that are not the benchmark's own: compilers and build tools (5% CPU
# or more), and any other process at LARGE_SESSION_LOAD_CPU (20) % CPU or more (a simulator, a CI job, a disk
# sweep). Three more end the try at once: a simulator that boots while the side is timed (a launchd_sim that was not
# there at the look before); a file a background builder of the Mac writes only while it builds
# (LARGE_SESSION_WATCH_FILES) that changed; and more than LARGE_SESSION_WATCH_CPU_PER_MIN (5) CPU-seconds a minute
# by the accounts and process trees the Mac is told to watch (LARGE_SESSION_WATCH_UIDS, the seats of other logged-in
# sessions; LARGE_SESSION_WATCH_TREES, a CI job's worker), counted from a minute into the side (their agents answer
# the app's own launch) and judged once a minute of that is in. A Mac's own settings are lines
# LARGE_SESSION_NAME=value in ~/large-session/host.env. The benchmark's own are the suite and what it started, the app and its daemons (their executable is in the
# app bundle), its terminal hosts and holders (their --owner names the tag) and what those started; the system
# services the app itself keeps busy (the window server, WebKit's processes, Terminal.app as a competitor, ...:
# SYSTEM_NAMES) are not counted either. A build seen in LARGE_SESSION_VOID_LOOKS (2) looks in a row, or one other
# process busy in that many looks in a row, ends the side early: the suite is stopped, the Mac is waited quiet, and
# the side runs again, at most LARGE_SESSION_VOID_RETRIES (2) times; what the stopped tries left is kept under
# <run>/void/. The last try runs to its end whatever starts and is kept, marked `contaminated` in its `run_here` and
# in <side>-<n>/side.json, with every sighting (builds-during.txt, load-during.txt), the looks and the load average
# at its start and end: its counts hold, its times do not, and the summary leaves them out of every median, range
# and verdict. Before a side the Mac is waited quiet by the same rule: no build, and no other process busy in that
# many looks in a row (one busy in a single look, a `ps` or a daemon's burst, is written down and stops nothing).
# --loaded-ok never stops a side; it is marked the same way. LARGE_SESSION_VOID=builds stops and marks
# for builds alone (other busy processes are still written down); =off stops nothing and marks as usual. These
# LARGE_SESSION_* settings are read from the caller's environment and handed to the job.
#
# --wait is first come, first served: each waiting caller takes a ticket in ~/large-session/queue when it arrives and
# starts only when the lock is free and nobody who came earlier is still waiting (--status lists the line). A waiter
# whose process is gone loses its place; one that somebody holds stopped (SIGSTOP) keeps its place and lets later
# ones pass until it is continued. Without --wait a caller is told BUSY while a run holds the lock or others wait.
#
# --slot is for one command that is no base and head run and still must have the Mac to itself (a film of the app, a
# cleanup): it stands in the same line, holds the Mac's lock and ~/measure.lock while CMD runs, in the caller's own
# shell and with its standard input (`... --slot --who NAME --wait -- bash -s < script.sh`), and gives both back
# when CMD ends, when the caller's connection goes away, or after --limit seconds (600), when CMD is ended by its
# PID. What CMD started is CMD's to end. Its exit code is CMD's (124: the limit ended it).
#
# It refuses a Mac whose console user is not this account (the app would get no window), and the 1,500-workspace arm
# or the huge arm on a Mac with under 32 GiB of memory (--allow-small-host overrides: it would measure swapping).
#
# Everything lives under ~/large-session (LARGE_SESSION_ROOT): src (one blobless clone), wt/<sha> (a worktree per
# built commit), cache (the built apps, the mock agent's cargo target), runs/<id> (reports, logs). It ends only
# processes it started, by their PIDs, and the tagged bench app (scripts/cmux-next/tag_teardown.py); never a process
# found by a name. Never on a person's Mac: the large arm opens 1,500 workspaces.
set -euo pipefail

ROOT="${LARGE_SESSION_ROOT:-$HOME/large-session}"
# This Mac's own settings: $ROOT/host.env, lines `LARGE_SESSION_NAME=value` (the rest of the line is the value: no
# quotes, nothing expanded). A setting the caller gave wins.
if [[ -f "$ROOT/host.env" ]]; then
  while IFS= read -r host_line || [[ -n "$host_line" ]]; do
    if [[ "$host_line" =~ ^(LARGE_SESSION_[A-Z_]+)=(.*)$ ]]; then
      host_name="${BASH_REMATCH[1]}" host_value="${BASH_REMATCH[2]}"
      if [[ -z "${!host_name+given}" ]]; then export "$host_name=$host_value"; fi
    fi
  done < "$ROOT/host.env"
fi
REPO_URL="${LARGE_SESSION_REPO:-https://github.com/manaflow-ai/cmux.git}"
LABEL="ai.manaflow.large-session.run"
# The app's tag is made per task and commit, `ls-<who>-<sha8>` (build_tag): a tag names the build's DerivedData folder
# (cmux-<tag>) and the app's state, and two builds that share one corrupt each other (a hand-run split-spring build
# and this runner's both used `split-spring` on mini-cmux15, 2026-12-07). The DerivedData of a build is removed once
# its app is in the cache (LARGE_SESSION_KEEP_DERIVED=1 keeps it), so a commit costs its app and nothing else.
TAG_WHO="run"
# --tag TAG: one fixed tag instead. A saved-session fixture belongs to the tag of the app it was built with (the daemon
# refuses another tag's session, and the fixture's cache key holds the tag), so the apps that share the 1,500 and
# 15,000 fixtures must share a tag. Safe here: this runner builds one app at a time and removes the build's DerivedData.
FIXED_TAG="${LARGE_SESSION_TAG:-}"
UID_NOW="$(id -u)"
DOMAIN="gui/$UID_NOW"
SUITE="scripts/cmux-next/large-session-bench.py"
# Tried in order for --harness when none is given: the first that fetches and holds the suite.
HARNESS_REFS="${LARGE_SESSION_HARNESS:-feat-cmux-next-large-session-stress feat-cmux-next}"
MIN_FREE_GIB="${LARGE_SESSION_MIN_FREE_GIB:-12}"
MEASURE_LOCK="${LARGE_SESSION_MEASURE_LOCK:-$HOME/measure.lock}"
QUIET_WAIT="${LARGE_SESSION_QUIET_WAIT:-3600}"
LOCK_WAIT="${LARGE_SESSION_LOCK_WAIT:-21600}"
# The installed copy (~/large-session/run-here.sh) is replaced by a harness's only when that one is not older.
RUNNER_VERSION=6
# A side is void for timings when somebody's build was seen in VOID_LOOKS looks, LOOK_SECONDS apart, while it was
# timed; such a side is stopped and run again at most VOID_RETRIES times.
LOOK_SECONDS="${LARGE_SESSION_LOOK_SECONDS:-10}"
VOID_LOOKS="${LARGE_SESSION_VOID_LOOKS:-2}"
VOID_RETRIES="${LARGE_SESSION_VOID_RETRIES:-2}"
# What voids: `load` (somebody's build, or any other busy process that is not the benchmark's), `builds`, or `off`.
VOID_ON="${LARGE_SESSION_VOID:-load}"
# A process that is not the benchmark's own counts as load from this share of one core.
LOAD_CPU="${LARGE_SESSION_LOAD_CPU:-20}"
BUILD_NAMES='^(xcodebuild|swift-frontend|swift-build|swiftc|clang|clang[+][+]|rustc|cargo|ld|zig|ibtool|actool|esbuild)$'
# System services the app under test keeps busy itself (drawing, web content, launches, its own hang and crash
# reports), and Terminal.app and Finder, which the tab content lane asks to open things: never somebody else's load.
# No backslash in either pattern: awk reads them as strings first.
SYSTEM_NAMES="${LARGE_SESSION_SYSTEM_NAMES:-^(WindowServer|kernel_task|launchd|logd|Terminal|Finder|com[.]apple[.]WebKit[.].*|com[.]apple[.]AppKit[.].*|runningboardd|launchservicesd|lsd|tccd|syspolicyd|trustd|cfprefsd|distnoted|coreaudiod|ReportCrash|spindump|osanalyticshelper|diagnosticd|sandboxd|securityd|secd|opendirectoryd|fseventsd|notifyd|VTDecoderXPCService|VTEncoderXPCService|MTLCompilerService|ViewBridgeAuxiliary|pboard|loginwindow|universalaccessd|hidd|fontd|iconservicesagent|iconservicesd|coreservicesd|sysmond)\$}"
# Work on this Mac that cannot be sent away and is not one busy process: the accounts WATCH_UIDS (numeric user ids:
# the seats of other logged-in sessions) and the trees of processes named WATCH_TREES (a CI job's worker). The CPU
# time they use while a side is timed is summed, and more than WATCH_CPU_PER_MIN CPU-seconds a minute of side voids
# it like any other work beside it. Set per Mac in $ROOT/host.env.
WATCH_UIDS="${LARGE_SESSION_WATCH_UIDS:-}"
WATCH_TREES="${LARGE_SESSION_WATCH_TREES-Runner.Worker}"  # set and empty: no tree is watched
WATCH_CPU_PER_MIN="${LARGE_SESSION_WATCH_CPU_PER_MIN:-5}"
# What they use in a side's first WATCH_AFTER seconds is written down and not judged: the other sessions' own agents
# (menu bar, Control Center, Spotlight) answer the launch of the app under test with a few CPU-seconds, on every side
# (a Mac with four other seats, 2026-12-07: 4.2 in the first ten seconds of each try, then 0.4 a look). They are judged on what
# they use after that, once WATCH_SPAN seconds of it are in.
WATCH_AFTER="${LARGE_SESSION_WATCH_AFTER:-60}"
WATCH_SPAN="${LARGE_SESSION_WATCH_SPAN:-60}"
# Where this Mac's limit comes from (its measured rest and the spread: one line of words), written into every side's
# record beside the number, so a side that was stopped by it says what it was held to.
WATCH_WHY="${LARGE_SESSION_WATCH_WHY:-}"
# Files a background builder of this Mac writes only while it builds (its log, its stamp; paths without spaces): one
# that changes while a side is timed voids the side. Set per Mac in $ROOT/host.env.
WATCH_FILES="${LARGE_SESSION_WATCH_FILES:-}"
# Agents this Mac's owner keeps unloaded while it measures (launchd labels of this account's session, or DOMAIN/LABEL):
# timers whose runs take a core for longer than a look. This runner loads and unloads nothing. It looks before every
# try and at every look: one that is loaded again ends the run untimed (exit 69), so whoever paused it hears of it
# instead of reading numbers taken beside it. Set per Mac in $ROOT/host.env.
PAUSED_LABELS="${LARGE_SESSION_PAUSED_LABELS:-}"
# The census: every CENSUS_SECONDS (0: never) while a side is timed, the CPU time of every process on this Mac is read
# and summed per launchd job, so a side's record says what each agent of the Mac cost it, per run of that agent, and
# in how many looks one of its processes was busy. It costs a `ps` each time (its own cost is in the record).
CENSUS_SECONDS="${LARGE_SESSION_CENSUS_SECONDS:-0}"
# The line of callers that wait for the Mac (--wait), and how often a waiter looks.
QUEUE="$ROOT/queue"
QUEUE_POLL="${LARGE_SESSION_QUEUE_POLL:-15}"
# A follower calls its run lost when launchd did not run the job in this many looks in a row, 2 s apart.
LOST_LOOKS="${LARGE_SESSION_LOST_LOOKS:-8}"

say() { printf 'large-session-run: %s\n' "$*"; }
die() { printf 'large-session-run: %s\n' "$1" >&2; exit "${2:-1}"; }

# A job launchd holds whose process is alive. One whose process is gone (it was killed before it could clean up) is
# no run: its label is taken away before the next start.
job_running() {
  local printed
  printed="$(launchctl print "$DOMAIN/$LABEL" 2>/dev/null || true)"  # read whole: a pipe into grep -q fails under pipefail
  [[ "$printed" == *"state = running"* ]]
}

# xml TEXT: TEXT as the content of a property list string.
xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

# console_user: the account whose session is on this Mac's screen. With several accounts logged in (fast user
# switching, as on a Mac that also keeps sessions for interface tests), /dev/console belongs to whoever logged in
# last, not to the one on the screen: the window server's own list says which session is on the console.
console_user() {
  local name
  name="$(ioreg -n Root -d1 -a 2>/dev/null | python3 -c '
import plistlib, sys
try:
    users = plistlib.loads(sys.stdin.buffer.read()).get("IOConsoleUsers") or []
except Exception:
    users = []
print(next((str(user.get("kCGSSessionUserNameKey") or "") for user in users if user.get("kCGSSessionOnConsoleKey")), ""))' 2>/dev/null || true)"
  if [[ -z "$name" ]]; then name="$(stat -f %Su /dev/console 2>/dev/null || echo '?')"; fi
  printf '%s\n' "$name"
}

holder() {
  if [[ -f "$ROOT/lock/owner" ]]; then cat "$ROOT/lock/owner"; else echo "(no owner file)"; fi
}

status() {
  if job_running; then
    say "RUNNING on $(hostname -s): $(holder)"
    [[ -f "$ROOT/lock/run" ]] && say "log: $(cat "$ROOT/lock/run")/run.log"
    queue_status
    return 0
  fi
  if lock_held; then
    say "RUNNING on $(hostname -s): $(holder)"  # a slot (its caller's command), or a run this second being started
    queue_status
    return 0
  fi
  say "idle on $(hostname -s)"
  queue_status
  # shellcheck disable=SC2012 # run ids are timestamps
  ls -1t "$ROOT/runs" 2>/dev/null | head -n 5 | while read -r id; do
    say "  run $id: $(cat "$ROOT/runs/$id/exit" 2>/dev/null || echo unfinished) $(head -c 200 "$ROOT/runs/$id/owner" 2>/dev/null || true)"
  done
  return 1
}

# ---------------------------------------------------------------- the line of waiting callers (first come, first served)

# stamp_now: the time now as twenty digits (nanoseconds since 1970), so tickets sort by arrival.
stamp_now() { python3 -c 'import time; print("%020d" % time.time_ns())' 2>/dev/null || printf '0%s000000000\n' "$(date +%s)"; }

# born_of PID: when the process started (ps lstart): a PID alone may be another process later.
born_of() { ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ' | sed -e 's/^ //' -e 's/ $//'; }

# held PID: whether somebody holds the process stopped (SIGSTOP).
held() { [[ "$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')" == T* ]]; }

# take_ticket WHO ARGUMENTS...: this caller's place in the line, the file $QUEUE/<arrival>-<PID> (its start time, who,
# what it asked for); sets `ticket`.
take_ticket() {
  local who="$1"
  shift
  mkdir -p "$QUEUE"
  ticket="$(stamp_now)-$$"
  { born_of "$$"; printf '%s\n' "$who"; printf '%s\n' "$*"; } > "$QUEUE/.$ticket.tmp"
  mv "$QUEUE/.$ticket.tmp" "$QUEUE/$ticket"
}

# drop_ticket: this caller leaves the line (it got the Mac, or it ends).
drop_ticket() {
  if [[ -n "${ticket:-}" ]]; then rm -f "$QUEUE/$ticket"; fi
  ticket=""
}

# queue_line: the tickets of the waiters that are alive, the one that came first first, one a line. A ticket whose
# process is gone (or whose PID is another process now) is removed.
queue_line() {
  local name pid
  # shellcheck disable=SC2012 # the names are digits and a PID
  for name in $(ls -1 "$QUEUE" 2>/dev/null | sort); do
    pid="${name##*-}"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null && [[ "$(born_of "$pid")" == "$(head -n 1 "$QUEUE/$name" 2>/dev/null)" ]]; then
      printf '%s\n' "$name"
    else
      rm -f "$QUEUE/$name"
    fi
  done
  return 0
}

# queue_ahead [TICKET]: the waiters that go before TICKET (before anybody, with none): alive, came earlier, not held.
queue_ahead() {
  local name
  for name in $(queue_line); do
    [[ -n "${1:-}" && "$name" == "$1" ]] && break
    held "${name##*-}" || printf '%s\n' "$name"
  done
  return 0
}

# queue_status: the line, as --status prints it.
queue_status() {
  local name pid n=0
  for name in $(queue_line); do
    n=$((n + 1))
    pid="${name##*-}"
    say "  waiting $n: pid $pid$(if held "$pid"; then printf ' (held stopped: later ones pass)'; fi), $(sed -n 2p "$QUEUE/$name" 2>/dev/null): $(sed -n 3p "$QUEUE/$name" 2>/dev/null | cut -c1-200)"
  done
  return 0
}

# The lock: the folder $ROOT/lock, made atomically by the caller that starts a run and removed by the run's job when it
# ends. It is held while the job runs or while the caller that made it is still starting the job (its PID).
lock_held() {
  job_running && return 0
  [[ -d "$ROOT/lock" ]] || return 1
  local pid
  pid="$(cat "$ROOT/lock/pid" 2>/dev/null || true)"
  if [[ -n "$pid" ]]; then kill -0 "$pid" 2>/dev/null; return $?; fi
  [[ -n "$(find "$ROOT/lock" -maxdepth 0 -mmin -1 2>/dev/null)" ]]  # made this minute, its PID not written yet
}

# take_lock WAIT WHO WHAT...: this caller holds the Mac's lock when it returns ($ROOT/lock, its PID inside). First
# come, first served: a caller that waits (WAIT 1) takes its ticket now, and gets the lock only when it is free and
# nobody who came earlier still waits. A caller that does not wait never passes one that does: it is told BUSY (75).
take_lock() {
  local waits="$1" who="$2" ahead now told=""
  shift 2
  ticket=""
  trap drop_ticket EXIT
  while :; do
    if (( waits )) && [[ -z "$ticket" ]]; then take_ticket "$who" "$@"; fi
    ahead="$(queue_ahead "$ticket")"
    if [[ -z "$ahead" ]]; then
      if mkdir "$ROOT/lock" 2>/dev/null; then
        echo "$$" > "$ROOT/lock/pid"
        drop_ticket
        return 0
      fi
      if ! lock_held; then
        rm -rf "$ROOT/lock"  # left by a run that was killed: nobody holds it
        continue
      fi
      now="waiting for: $(holder)"
    else
      now="waiting in line behind $(printf '%s\n' "$ahead" | wc -l | tr -d ' ') earlier caller(s), the first: $(sed -n 2p "$QUEUE/$(printf '%s\n' "$ahead" | head -n 1)" 2>/dev/null || true)"
    fi
    if (( ! waits )); then
      if lock_held; then say "BUSY on $(hostname -s): $(holder)"; else say "BUSY on $(hostname -s): $(printf '%s\n' "$ahead" | wc -l | tr -d ' ') caller(s) wait in line for it (first come, first served)"; fi
      say "one run at a time: wait for it (--wait), follow it (--attach), or take another Mac"
      exit 75
    fi
    if [[ "$now" != "$told" ]]; then say "$now"; told="$now"; fi
    sleep "$QUEUE_POLL"  # the other run's end is the only thing waited for
  done
}

# slot WAIT LIMIT WHO CMD...: one command that is no base and head run, in the same line as the runs. It waits its
# turn like a run, holds the Mac's lock and ~/measure.lock while CMD runs (in the caller's own shell, with the
# caller's standard input: a script can be fed to `bash -s`), and gives both back when CMD ends, when the caller
# goes away, or after LIMIT seconds (CMD is then ended by its PID; what CMD started is CMD's to end). Exit: CMD's;
# 124 when the limit ended it.
slot() {
  local waits="$1" limit="$2" who="$3" id began code=0
  shift 3
  mkdir -p "$ROOT/runs"
  take_lock "$waits" "$who" "slot ($limit s at most): $*"
  id="$(date -u +%Y%m%dT%H%M%SZ)-$$-slot"
  RUN="$ROOT/runs/$id"
  mkdir -p "$RUN"
  printf '%s, since %s, slot %s (%s s at most): %s\n' "$who" "$(date -u +%Y-%m-%dT%H:%MZ)" "$id" "$limit" "$*" | tee "$RUN/owner" > "$ROOT/lock/owner"
  printf '%s\n' "$RUN" > "$ROOT/lock/run"
  slot_pid=""
  # shellcheck disable=SC2317 # called by the trap
  slot_end() {
    if [[ -n "$slot_pid" ]]; then kill "$slot_pid" 2>/dev/null || true; fi
    release_measure_lock
    if [[ "$(cat "$ROOT/lock/pid" 2>/dev/null || true)" == "$$" ]]; then rm -rf "$ROOT/lock"; fi
    drop_ticket
  }
  trap slot_end EXIT
  trap 'echo "ended by a signal" > "$RUN/exit"; exit 143' TERM INT HUP
  take_measure_lock
  say "slot $id: the Mac is held for: $*"
  "$@" <&0 &
  slot_pid=$!
  began=$SECONDS
  while kill -0 "$slot_pid" 2>/dev/null; do
    if (( SECONDS - began >= limit )); then
      say "the slot's $limit s are over: its command (pid $slot_pid) is ended"
      kill "$slot_pid" 2>/dev/null || true
      code=124
      break
    fi
    sleep 1  # bounded by the limit
  done
  if (( code == 0 )); then wait "$slot_pid" || code=$?; else wait "$slot_pid" 2>/dev/null || true; fi
  slot_pid=""
  echo "$code" > "$RUN/exit"
  say "slot $id ended after $((SECONDS - began)) s (exit $code)"
  exit "$code"
}

# follow RUN: prints the run's log as it grows until its `exit` file is there; this command's exit code is the run's.
follow() {
  local run="$1" tail_pid code
  touch "$run/run.log"
  tail -n +1 -F "$run/run.log" 2>/dev/null &
  tail_pid=$!
  # The ssh connection going away ends only this follower: the job is launchd's and goes on.
  trap 'kill "$tail_pid" 2>/dev/null || true; exit 129' HUP
  trap 'kill "$tail_pid" 2>/dev/null || true; say "left running: --attach follows it, --stop ends it"; exit 130' INT TERM
  local gone=0
  while [[ ! -f "$run/exit" ]]; do
    # The job writes `exit` as its last act, and launchd takes a moment to start it (seconds on a busy Mac: a
    # follower that looked once called a run lost that had just printed its first lines, 2026-12-07). Lost is a job
    # launchd does not run in LOST_LOOKS looks in a row, with no `exit` file.
    if job_running; then gone=0; else gone=$((gone + 1)); fi
    if (( gone >= LOST_LOOKS )) && [[ ! -f "$run/exit" ]]; then
      echo "lost: the job ended without an exit code" > "$run/exit"
      break
    fi
    sleep 2  # bounded by the job's own end; nothing here polls a remote service
  done
  sleep 1
  kill "$tail_pid" 2>/dev/null || true
  wait "$tail_pid" 2>/dev/null || true
  code="$(tr -cd '0-9' < "$run/exit" | head -c 3)"
  exit "${code:-1}"
}

# ---------------------------------------------------------------- the job (runs in the console session)

# heavy_builds: the compilers and build tools at work on this Mac now, anybody's (one line each: pid, CPU %, name).
heavy_builds() {
  ps -axc -o pid=,pcpu=,command= | awk -v builds="$BUILD_NAMES" '{ gsub(/^[(]|[)]$/, "", $3) } $2 >= 5 && $3 ~ builds { print $1 " " $2 "% " $3 }'
}

# look_for_load SUITE APP TAG: one look at what runs on this Mac that is not the benchmark's own. One line each:
# `build PID CPU% NAME` for a compiler or build tool (5% CPU or more), `load PID CPU% NAME` for any other process at
# LOAD_CPU or more. The benchmark's own: this runner and what it started (the suite SUITE and its children: the
# suite's cargo build of the mock agent is the suite's work), every process whose executable or arguments name the
# app bundle APP, the terminal hosts and holders whose --owner names TAG, and everything those started.
look_for_load() {
  { ps -axo pid=,ppid=,pcpu=,comm= || true; echo "--arguments--"; ps -axo pid=,command= || true; } | awk \
    -v runner="$$" -v suite="${1:-0}" -v app="${2:-}" -v tag="${3:-}" -v least="$LOAD_CPU" -v builds="$BUILD_NAMES" -v spared="$SYSTEM_NAMES" -v home="${HOME%/}" '
    $0 == "--arguments--" { second = 1; next }
    !second { n++; pid[n] = $1; parent[$1] = $2; cpu[$1] = $3 + 0; p = $1; $1 = ""; $2 = ""; $3 = ""; sub(/^ +/, ""); exe[p] = $0; next }
    { p = $1; $1 = ""; line[p] = $0 }
    END {
      for (i = 1; i <= n; i++) {
        p = pid[i]
        if (p == runner || p == suite) own[p] = 1
        else if (app != "" && (index(exe[p], app) == 1 || index(line[p], app) > 0)) own[p] = 1
        else if (tag != "" && index(line[p], ":" tag "@") > 0) own[p] = 1
      }
      for (i = 1; i <= n; i++) {
        p = pid[i]
        mine = 0
        q = p
        for (hops = 0; q + 0 > 1 && hops < 64; hops++) {
          if (q in own) { mine = 1; break }
          q = (q in parent) ? parent[q] : 0
        }
        if (mine) continue
        name = exe[p]
        sub(/.*\//, "", name)
        gsub(/^[(]|[)]$/, "", name)  # ps prints (name) for a process that is starting or ending
        if (name ~ builds) {
          # Whose build: the folder of this account its command line names first (clang [~/warm-builds]), so a side
          # that was stopped says which build stopped it. Library holds the products of every build: it names nobody.
          where = ""
          at = (home != "") ? index(line[p], home "/") : 0
          if (at > 0) {
            where = substr(line[p], at + length(home) + 1)
            sub(/[\/ ].*/, "", where)
            if (where == "Library" || where ~ /^[.]/) where = ""
          }
          if (cpu[p] >= 5) print "build " p " " cpu[p] "% " name (where != "" ? " [~/" where "]" : "")
        }
        else if (cpu[p] >= least + 0 && name !~ spared) print "load " p " " cpu[p] "% " name
      }
    }'
}

# sims_now: the simulators that are up on this Mac, each by the PID of its launchd_sim (any account's), one a line.
# A simulator that boots while a side is timed takes cores for a minute or more and is nobody's busy process for
# long: it is seen as a launchd_sim that was not there at the look before.
sims_now() {
  ps -axo pid=,comm= 2>/dev/null | awk '{ p = $1; $1 = ""; sub(/^ +/, ""); gsub(/^[(]|[)]$/, ""); if ($0 ~ /(^|\/)launchd_sim$/) print p }' | LC_ALL=C sort
}

# sims_new BEFORE NOW: the PIDs of NOW that are not in BEFORE (each one a line), on one line.
sims_new() {
  local new
  new="$(comm -13 <(printf '%s\n' "$1" | sed '/^$/d' | LC_ALL=C sort) <(printf '%s\n' "$2" | sed '/^$/d' | LC_ALL=C sort) | tr '\n' ' ')"
  printf '%s\n' "${new% }"
}

# files_stamp: one line per watched file (WATCH_FILES), `MTIME PATH` (0: not there). A background builder writes its
# log when it builds and at no other time: a watched file that changed while a side was timed is that builder at work,
# whatever its processes are called and however little CPU the look caught.
files_stamp() {
  local path
  for path in $WATCH_FILES; do
    printf '%s %s\n' "$(stat -f %m "$path" 2>/dev/null || echo 0)" "$path"
  done
}

# files_changed BEFORE NOW: the paths whose line differs between two files_stamp outputs, on one line.
files_changed() {
  local new
  new="$(comm -13 <(printf '%s\n' "$1" | sed '/^$/d' | LC_ALL=C sort) <(printf '%s\n' "$2" | sed '/^$/d' | LC_ALL=C sort) | cut -d' ' -f2- | tr '\n' ' ')"
  printf '%s\n' "${new% }"
}

# label_loaded LABEL: whether launchd holds that job now (it runs, or will on its timer).
label_loaded() {
  local target="$1"
  [[ "$target" == */* ]] || target="$DOMAIN/$target"
  launchctl print "$target" >/dev/null 2>&1
}

# paused_loaded: the labels of PAUSED_LABELS that are loaded now, on one line (nothing: all are still paused).
paused_loaded() {
  local label found=""
  for label in $PAUSED_LABELS; do
    if label_loaded "$label"; then found="$found$label "; fi
  done
  printf '%s\n' "${found% }"
}

# census_start OUT SUITE_PID APP TAG: starts the census of a side (CENSUS_SECONDS > 0) and sets census_pid; census_stop
# OUT ends it, and it writes OUT/census.json then: per launchd job (its label; for a process no job of this session or
# of the system owns, its name and account) the runs seen (one per process launchd started), the CPU-seconds they
# used while the side was timed, and the looks (load-during.txt) in which one of its processes was busy. A process
# that lived less than CENSUS_SECONDS between two samples is not seen: every number is a floor. The benchmark's own
# (this runner, the suite, the app APP, the terminals of TAG) are summed as `(benchmark)`.
census_start() {
  census_pid=""
  [[ "$CENSUS_SECONDS" =~ ^[1-9][0-9]*$ ]] || return 0
  rm -f "$1/.census-stop" "$1/census.json"
  LS_CENSUS_EVERY="$CENSUS_SECONDS" python3 - "$1" "$$" "${2:-0}" "${3:-}" "${4:-}" <<'PY' &
import json, os, resource, subprocess, sys, time
out, runner, suite, app, tag = sys.argv[1], int(sys.argv[2]), int(sys.argv[3] or 0), sys.argv[4], sys.argv[5]
every = max(float(os.environ.get("LS_CENSUS_EVERY") or 1), 1.0)
stop, me = os.path.join(out, ".census-stop"), str(os.getuid())
def run(*command):
    try:
        return subprocess.run(list(command), capture_output=True, text=True, timeout=20).stdout
    except (OSError, subprocess.SubprocessError):
        return ""
def hundredths(text):  # [[dd-]hh:]mm:ss.ss
    try:
        days, _, rest = text.rpartition("-")
        total = 0.0
        for part in rest.split(":"):
            total = total * 60 + float(part.replace(",", "."))
        return int(round((total + (int(days) * 86400 if days else 0)) * 100))
    except ValueError:
        return 0
def session_labels():
    """PID -> label of this session's jobs (`launchctl list`: PID, last exit, label)."""
    found = {}
    for line in run("launchctl", "list").splitlines():
        part = line.split()
        if len(part) == 3 and part[0].isdigit():
            found[int(part[0])] = part[2]
    return found
def system_labels():
    """PID -> label of the system's jobs (`launchctl print system`, the rows of its services: PID, last exit, label)."""
    found = {}
    for line in run("launchctl", "print", "system").splitlines():
        part = line.split()
        if len(part) == 3 and part[0].isdigit() and int(part[0]) > 1 and "." in part[2]:
            found[int(part[0])] = "system/" + part[2]
    return found
OWN, OURS = "(benchmark)", -1
# Per top process (a child of launchd: one run of a job): its name, its account, the CPU time it and what it started
# used since the first sample. OURS stands for this runner and the suite with all they started.
group_of, uid_of, cpu_of, top_of = {OURS: OWN}, {}, {}, {}
used, first, samples, began, system_read, waiting = {}, True, 0, time.time(), 0.0, set()
while True:
    tick = time.time()
    now = {}
    for line in run("ps", "-axo", "pid=,ppid=,uid=,time=,comm=").splitlines():
        part = line.split(None, 4)
        if len(part) == 5 and part[0].isdigit() and part[1].isdigit():
            now[int(part[0])] = (int(part[1]), part[2], hundredths(part[3]), part[4])
    if now:
        samples += 1
        tops = {}
        for pid in now:
            top, hops, mine = pid, 0, pid in (runner, suite)
            while now[top][0] > 1 and now[top][0] in now and hops < 64:
                top, hops = now[top][0], hops + 1
                mine = mine or top in (runner, suite)
            tops[pid] = OURS if mine else top
        new = [top for top in set(tops.values()) if top not in group_of]
        if new:
            # One read of this session's jobs names the new ones of this account at once (a timer's run is short);
            # the system's jobs are read at most every ten seconds, and one that is gone by then keeps its name.
            labels = session_labels() if any(now[top][1] == me for top in new) else {}
            words = {}
            if any(now[top][1] == me and top not in labels for top in new):
                for line in run("ps", "-axww", "-o", "pid=,command=").splitlines():
                    part = line.split(None, 1)
                    if len(part) == 2 and part[0].isdigit():
                        words[int(part[0])] = part[1]
            for top in new:
                _, uid, _, name = now[top]
                line = words.get(top, "")
                if (app and (name.startswith(app) or app in line)) or (tag and f":{tag}@" in line):
                    group_of[top] = OWN
                elif top in labels:
                    group_of[top] = labels[top]
                else:
                    group_of[top] = f"({name.rsplit('/', 1)[-1].strip('()')}) of account {uid}"
                    if uid != me:
                        waiting.add(top)
                uid_of[top] = uid
        if waiting and tick - system_read >= 10:
            system_read, labels = tick, system_labels()
            for top in waiting:
                if top in labels and top in now:
                    group_of[top] = labels[top]
            waiting = set()
        for pid, (_, _, cpu, _) in now.items():
            before = used.get(pid)
            delta = (0 if first else cpu) if before is None else (cpu - before if cpu >= before else cpu)
            cpu_of[tops[pid]] = cpu_of.get(tops[pid], 0) + delta
            top_of[pid] = tops[pid]
        used, first = {pid: row[2] for pid, row in now.items()}, False
    if os.path.exists(stop) or os.getppid() != runner:
        break
    time.sleep(max(0.05, every - (time.time() - tick)))
groups = {}
for top, cpu in cpu_of.items():
    groups.setdefault(group_of.get(top, "?"), {})[top] = cpu
# The looks in which a process was busy (load-during.txt and builds-during.txt: `LOOK PID CPU% NAME`), per job.
busy = {}
for name in ("load-during.txt", "builds-during.txt"):
    try:
        with open(os.path.join(out, name)) as handle:
            for line in handle:
                part = line.split()
                if len(part) >= 3 and part[0].isdigit() and part[1].isdigit() and int(part[1]) in top_of:
                    busy.setdefault(group_of.get(top_of[int(part[1])], "?"), set()).add(int(part[0]))
    except OSError:
        pass
cost = resource.getrusage(resource.RUSAGE_SELF), resource.getrusage(resource.RUSAGE_CHILDREN)
table, rest = {}, 0.0
for name, runs in groups.items():
    total = sum(runs.values()) / 100
    if name != OWN and total < 0.2 and name not in busy:
        rest += total
        continue
    table[name] = {"account": next((uid_of[top] for top in runs if top in uid_of), None), "runs": len(runs), "cpu_s": round(total, 2),
                   "cpu_s_per_run": round(total / max(len(runs), 1), 2), "most_cpu_s_in_a_run": round(max(runs.values(), default=0) / 100, 2),
                   "busy_looks": len(busy.get(name, ()))}
others = sum(row["cpu_s"] for name, row in table.items() if name != OWN)
result = {"every_s": every, "seconds": round(time.time() - began, 1), "samples": samples,
          "cost_cpu_s": round(sum(use.ru_utime + use.ru_stime for use in cost), 2),
          "floor": "a process that lived less than every_s seconds between two samples is not seen",
          "benchmark_cpu_s": table.get(OWN, {}).get("cpu_s", 0.0), "others_cpu_s": round(others + rest, 2), "small_ones_cpu_s": round(rest, 2),
          "jobs": dict(sorted(((name, row) for name, row in table.items() if name != OWN), key=lambda item: -item[1]["cpu_s"]))}
with open(os.path.join(out, "census.json.part"), "w") as handle:
    json.dump(result, handle, indent=1)
os.replace(os.path.join(out, "census.json.part"), os.path.join(out, "census.json"))
PY
  census_pid=$!
}

census_stop() {
  [[ -n "${census_pid:-}" ]] || return 0
  touch "$1/.census-stop"
  wait "$census_pid" 2>/dev/null || true
  census_pid=""
}

# watched_step STATE: the CPU time the watched processes (WATCH_UIDS, WATCH_TREES) used since the look before, as
# `ACCOUNTS TREES` in hundredths of a second. The file STATE keeps each watched process's CPU time; the first look
# sets it and answers `0 0`. A process that is new since the look before counts with all it has used; one that ended
# takes with it what it used after the look before (so this is a floor, never too much).
watched_step() {
  if [[ -z "$WATCH_UIDS" && -z "$WATCH_TREES" ]]; then echo "0 0"; return 0; fi
  { ps -axo pid=,ppid=,uid=,time=,comm= || true; } | awk -v uids="$WATCH_UIDS" -v trees="$WATCH_TREES" -v state="$1" '
    function hundredths(t,   part, n) {  # [[dd-]hh:]mm:ss.ss
      n = split(t, part, /[-:]/)
      if (n == 2) return int((part[1] * 60 + part[2]) * 100 + 0.5)
      if (n == 3) return int(((part[1] * 60 + part[2]) * 60 + part[3]) * 100 + 0.5)
      if (n == 4) return int((((part[1] * 24 + part[2]) * 60 + part[3]) * 60 + part[4]) * 100 + 0.5)
      return 0
    }
    BEGIN {
      n = split(uids, list, /[ ,]+/); for (i = 1; i <= n; i++) if (list[i] != "") account[list[i]] = 1
      n = split(trees, list, /[ ,]+/); for (i = 1; i <= n; i++) if (list[i] != "") root[list[i]] = 1
      first = 1
      while ((getline row < state) > 0) { first = 0; split(row, part, " "); was[part[1]] = part[2] }
      close(state)
    }
    {
      count++; pid[count] = $1; parent[$1] = $2; owner[$1] = $3; used[$1] = hundredths($4)
      p = $1; $1 = ""; $2 = ""; $3 = ""; $4 = ""; sub(/^ +/, ""); name = $0; sub(/.*\//, "", name); gsub(/^[(]|[)]$/, "", name)
      if (name in root) top[p] = 1
    }
    END {
      print "looked", 0 > state
      for (i = 1; i <= count; i++) {
        p = pid[i]; in_tree = 0; q = p
        for (hops = 0; q + 0 > 1 && hops < 64; hops++) {
          if (q in top) { in_tree = 1; break }
          q = (q in parent) ? parent[q] : 0
        }
        in_account = (owner[p] in account)
        if (!in_tree && !in_account) continue
        print p, used[p] > state
        if (first) continue
        delta = (p in was) ? used[p] - was[p] : used[p]
        if (delta < 0) delta = used[p]  # the PID is another process now
        if (in_account) accounts += delta
        if (in_tree) tree += delta
      }
      print accounts + 0, tree + 0
    }'
}

# watched_over ACCOUNTS TREES SECONDS: whether the watched processes used more than WATCH_CPU_PER_MIN CPU-seconds a
# minute over SECONDS (ACCOUNTS and TREES in hundredths of a second; each is held to the limit by itself).
watched_over() {
  awk -v a="$1" -v t="$2" -v s="$3" -v limit="$WATCH_CPU_PER_MIN" 'BEGIN { exit !(s > 0 && (a * 0.6 / s > limit || t * 0.6 / s > limit)) }'
}

# per_minute HUNDREDTHS SECONDS: CPU-seconds a minute, one decimal.
per_minute() { awk -v c="$1" -v s="$2" 'BEGIN { printf "%.1f\n", (s > 0) ? c * 0.6 / s : 0 }'; }

# load_streak STATE: the lines of one look on stdin; the file STATE keeps, per PID of a `load` line, in how many looks
# in a row that process was busy. Prints the longest such row now (0: no process was busy in this look).
load_streak() {
  awk -v state="$1" '
    BEGIN { while ((getline row < state) > 0) { split(row, part, " "); was[part[1]] = part[2] }; close(state) }
    $1 == "load" { now[$2] = (($2 in was) ? was[$2] : 0) + 1; if (now[$2] > best) best = now[$2] }
    END { printf "" > state; for (p in now) print p, now[p] > state; print best + 0 }'
}

# descendants PID: every process that descends from PID, one a line: its PID, a bar, when it started.
descendants() {
  ps -ax -o pid=,ppid=,lstart= | awk -v root="$1" '
    { pid[NR] = $1; parent[$1] = $2; $1 = ""; $2 = ""; sub(/^ +/, ""); born[NR] = $0 }
    END {
      for (i = 1; i <= NR; i++) {
        p = parent[pid[i]]
        for (hops = 0; p + 0 > 1 && hops < 64; hops++) {
          if (p == root) { print pid[i] "|" born[i]; break }
          p = (p in parent) ? parent[p] : 0
        }
      }
    }'
}

# wait_lock_free: until no other task holds ~/measure.lock (a build must not start under somebody's timing).
wait_lock_free() {
  local deadline=$((SECONDS + LOCK_WAIT)) told=0
  while [[ -d "$MEASURE_LOCK" && "$(cat "$MEASURE_LOCK/large-session-run" 2>/dev/null || true)" != "$(basename "$RUN")" ]]; do
    (( told )) || say "waiting, before building, for the task that is timing (~/measure.lock): $(head -c 300 "$MEASURE_LOCK/owner" 2>/dev/null || echo '(no owner file)')"
    told=1
    (( SECONDS < deadline )) || die "~/measure.lock was still held after $LOCK_WAIT s: $(head -c 300 "$MEASURE_LOCK/owner" 2>/dev/null || true)" 75
    sleep 30  # the other task's end is the only thing waited for
  done
}

# take_measure_lock: this run holds ~/measure.lock from here until it ends (waits while another task holds it).
take_measure_lock() {
  local deadline=$((SECONDS + LOCK_WAIT)) told=0
  until mkdir "$MEASURE_LOCK" 2>/dev/null; do
    (( told )) || say "waiting for ~/measure.lock: $(head -c 300 "$MEASURE_LOCK/owner" 2>/dev/null || echo '(no owner file)')"
    told=1
    (( SECONDS < deadline )) || die "~/measure.lock was still held after $LOCK_WAIT s: $(head -c 300 "$MEASURE_LOCK/owner" 2>/dev/null || true)" 75
    sleep 30
  done
  printf 'large-session %s, run %s, %s\n' "$(head -c 200 "$RUN/owner" 2>/dev/null | cut -d, -f1)" "$(basename "$RUN")" "$(date)" > "$MEASURE_LOCK/owner"
  basename "$RUN" > "$MEASURE_LOCK/large-session-run"
  measure_lock_mine=1
  say "holding ~/measure.lock"
}

# release_measure_lock: removes ~/measure.lock only when this run made it.
release_measure_lock() {
  if [[ "${measure_lock_mine:-0}" == 1 && "$(cat "$MEASURE_LOCK/large-session-run" 2>/dev/null || true)" == "$(basename "$RUN")" ]]; then
    rm -rf "$MEASURE_LOCK"
  fi
  measure_lock_mine=0
}

# busy_now STATE: one look at what makes this Mac not quiet, by the rule that stops a side: somebody's build, or
# (unless LARGE_SESSION_VOID=builds|off) another process that is not this runner's and was busy in VOID_LOOKS looks
# in a row (the file STATE keeps the rows, as load_streak writes them). One line each, as look_for_load prints them.
# A process busy in one look alone (a `ps`, a `top`, a daemon's burst) is not work a side cannot be timed beside:
# it would not stop a side either, and a Mac with a menu bar monitor would never be quiet.
busy_now() {
  local state="$1" seen
  if [[ "$VOID_ON" != load ]]; then heavy_builds | sed 's/^/build /' || true; return 0; fi
  seen="$(look_for_load || true)"
  printf '%s\n' "$seen" | load_streak "$state" > /dev/null || true
  printf '%s\n' "$seen" | awk -v state="$state" -v rows="$VOID_LOOKS" '
    BEGIN { while ((getline row < state) > 0) { split(row, part, " "); streak[part[1]] = part[2] }; close(state) }
    $1 == "build" || ($1 == "load" && streak[$2] + 0 >= rows + 0)' || true
}

# quiet_pair STATE: VOID_LOOKS looks, LOOK_SECONDS apart. Quiet (exit 0, nothing printed) when none of them shows a
# build or a process busy in all of them; else exit 1 and the lines of the look that was not quiet.
quiet_pair() {
  local seen n began=$SECONDS used
  rm -f "$1.watched"
  watched_step "$1.watched" > /dev/null || true
  for (( n = 1; n <= VOID_LOOKS; n++ )); do
    (( n == 1 )) || sleep "$LOOK_SECONDS"
    seen="$(busy_now "$1")"
    [[ -z "$seen" ]] || { printf '%s\n' "$seen"; return 1; }
  done
  # The watched accounts and trees over the same stretch: quiet is under their limit too.
  used="$(watched_step "$1.watched" || echo "0 0")"
  if (( SECONDS > began )) && watched_over "${used%% *}" "${used##* }" "$((SECONDS - began))"; then
    printf 'watched - %s and %s CPU-seconds a minute (accounts %s, trees %s; the limit is %s)\n' "$(per_minute "${used%% *}" "$((SECONDS - began))")" \
      "$(per_minute "${used##* }" "$((SECONDS - began))")" "${WATCH_UIDS:-none}" "${WATCH_TREES:-none}" "$WATCH_CPU_PER_MIN"
    return 1
  fi
  return 0
}

# wait_quiet [soft]: until nothing of anybody's is busy on this Mac (quiet_pair). Past QUIET_WAIT it exits 75; with
# `soft` it returns 1 instead (a run that holds measured sides goes on, and marks the side it then times).
wait_quiet() {
  local deadline=$((SECONDS + QUIET_WAIT)) seen told=0 soft="${1:-}" state="${RUN:-${TMPDIR:-/tmp}}/.quiet-looks"
  rm -f "$state"
  while :; do
    if seen="$(quiet_pair "$state")"; then return 0; fi
    (( told )) || say "not timing yet: this Mac is busy with somebody's work ($(printf '%s' "$seen" | head -n 4 | tr '\n' ';'))"
    told=1
    if (( SECONDS >= deadline )); then
      if [[ "$soft" == soft ]]; then
        say "this Mac was still busy after $QUIET_WAIT s ($(printf '%s' "$seen" | head -n 4 | tr '\n' ';')): timing beside it, the side is marked contaminated"
        return 1
      fi
      die "refused to time: this Mac was still busy after $QUIET_WAIT s ($(printf '%s' "$seen" | head -n 4 | tr '\n' ';'))" 75
    fi
    sleep 30
  done
}

# record_host OUT SIDE SHA STATE TRY SECONDS TRIES: what the Mac did around one try of a side, written to
# OUT/side.json and, for a try that is kept, into OUT/report.json as `run_here`: the side, the commit, uptime and
# load average before and after, what of somebody else's was seen while it was timed (builds and other busy
# processes: lines, looks, the longest row of looks), whether that makes it `contaminated`, and the tries stopped
# before it. STATE is `kept` or `voided` (a stopped try: one line is added to the file TRIES, which the kept try
# reads back). The looks come in LS_LOOKS, LS_BUILD_LOOKS, LS_LOAD_LOOKS, LS_BUILD_ROW, LS_LOAD_ROW, LS_NOT_QUIET; the
# side's app, its switches and the kind of pair from the caller's `app`, `side_env` and `pair`.
record_host() {
  LS_VOID_LOOKS="$VOID_LOOKS" LS_LOOK_SECONDS="$LOOK_SECONDS" LS_VOID_RETRIES="$VOID_RETRIES" LS_LOADED_OK="${loaded_ok:-0}" \
    LS_VOID_ON="$VOID_ON" LS_LOAD_CPU="$LOAD_CPU" LS_RUNNER_VERSION="$RUNNER_VERSION" \
    LS_WATCH_UIDS="$WATCH_UIDS" LS_WATCH_NAMES="$WATCH_TREES" LS_WATCH_LIMIT="$WATCH_CPU_PER_MIN" LS_WATCH_AFTER="$WATCH_AFTER" LS_WATCH_SPAN="$WATCH_SPAN" \
    LS_SIDE_ENV="$(printf '%s\n' ${side_env[@]+"${side_env[@]}"})" LS_PAIR="${pair:-commits}" LS_APP="${app:-}" LS_WATCH_WHY="$WATCH_WHY" python3 - "$@" <<'PY' || true
import json, os, re, subprocess, sys
out, side, sha, state, attempt, seconds, tries = (sys.argv[1:8] + [""] * 7)[:7]
def lines(name):
    try:
        with open(os.path.join(out, name)) as handle:
            return [line.strip() for line in handle if line.strip()]
    except OSError:
        return []
def load(text):
    found = re.search(r"load averages?:\s*(\d+[.,]\d+),?\s+(\d+[.,]\d+),?\s+(\d+[.,]\d+)", text or "")
    return [float(value.replace(",", ".")) for value in found.groups()] if found else None
def whole(text, default=0):
    return int(text) if str(text or "").isdigit() else default
env = lambda name, default=0: whole(os.environ.get(name), default)
def tool(*command):
    try:
        return subprocess.run(list(command), capture_output=True, text=True).stdout.strip()
    except OSError:
        return ""
builds, others = lines("builds-during.txt"), lines("load-during.txt")
# `LOOK PID CPU% NAME`: the name is everything after the share of a core.
name_of = lambda row: row.split("% ", 1)[-1].strip()
rule = {"looks_in_a_row": env("LS_VOID_LOOKS", 2), "look_seconds": env("LS_LOOK_SECONDS", 10), "retries": env("LS_VOID_RETRIES", 2),
        "on": os.environ.get("LS_VOID_ON") or "load", "load_cpu_pct": env("LS_LOAD_CPU", 20)}
def by_name(rows):
    """What was seen, per name: the looks it was seen in and the seconds that is, the most one of its processes took
    of a core, and the most cores all its processes took together in one look."""
    found = {}
    for row in rows:
        part = row.split()
        try:
            look, cpu = part[0], float(part[2].rstrip("%").replace(",", "."))
        except (IndexError, ValueError):
            continue
        entry = found.setdefault(name_of(row), {"per_look": {}, "max_cpu": 0.0})
        entry["per_look"][look] = entry["per_look"].get(look, 0.0) + cpu
        entry["max_cpu"] = max(entry["max_cpu"], cpu)
    return {name: {"looks": len(entry["per_look"]), "seconds": len(entry["per_look"]) * rule["look_seconds"], "max_cpu_pct": entry["max_cpu"],
                   "max_cores": round(max(entry["per_look"].values()) / 100, 2)} for name, entry in sorted(found.items())}
seen, built = by_name(others), by_name(builds)
# The simulators: up when the side started (one launchd_sim each), and booted while it was timed (`LOOK PID`).
booted = [{"look": int(row.split()[0]), "pid": int(row.split()[1])} for row in lines("simulators-during.txt")
          if len(row.split()) >= 2 and all(v.isdigit() for v in row.split()[:2])]
simulators = {"up_before": len(lines("simulators-before.txt")), "booted_during": len(booted), "booted": booted}
# The files a background builder writes while it builds (`LOOK PATH` for one that changed), and the disk.
written = [{"look": int(row.split(" ", 1)[0]), "path": row.split(" ", 1)[1]} for row in lines("files-during.txt")
           if " " in row and row.split(" ", 1)[0].isdigit()]
files = {"paths": [row.split(" ", 1)[1] for row in lines("files-before.txt") if " " in row], "written_during": written}
disk = {"free_gib_before": whole((lines("disk-free-before.txt") or [""])[0], None), "free_gib_after": whole((lines("disk-free-after.txt") or [""])[0], None)}
looks, build_looks, load_looks = env("LS_LOOKS"), env("LS_BUILD_LOOKS"), env("LS_LOAD_LOOKS")
build_row, load_row = env("LS_BUILD_ROW"), env("LS_LOAD_ROW")
why = []
if build_row >= rule["looks_in_a_row"]:
    why.append(f"somebody's build ran while it was timed: {build_row} looks in a row, {build_looks} of {looks} in all "
               f"({', '.join(sorted({name_of(row) for row in builds})) or '?'})")
if load_row >= rule["looks_in_a_row"] and rule["on"] != "builds":
    why.append(f"a process that is not the benchmark's was busy while it was timed: {load_row} looks in a row, {load_looks} of {looks} in all "
               f"({', '.join(sorted(seen)) or '?'})")
if booted and rule["on"] != "builds":
    why.append(f"a simulator was booted on this Mac while it was timed: {len(booted)} (launchd_sim pid {', '.join(str(b['pid']) for b in booted)}, "
               f"{', '.join(str(b['look'] * rule['look_seconds']) for b in booted)} s in)")
if written and rule["on"] != "builds":
    why.append(f"a background builder of this Mac wrote while it was timed: {', '.join(sorted({w['path'] for w in written}))} "
               f"({min(w['look'] for w in written) * rule['look_seconds']} s in)")
if os.environ.get("LS_NOT_QUIET") == "1":
    why.append("the Mac was not quiet when it started (the wait for quiet ran out)")
# The agents this Mac keeps paused while it measures (paused.txt), and one that launchd had loaded again at a look
# (`LOOK LABEL`): the side began with all of them unloaded, or it would not have begun.
reloaded = [{"look": int(row.split()[0]), "label": row.split()[1]} for row in lines("paused-during.txt") if len(row.split()) == 2 and row.split()[0].isdigit()]
paused = {"labels": lines("paused.txt"), "unloaded_at_start": True, "loaded_during": reloaded}
if reloaded:
    why.append(f"an agent this Mac keeps paused while it measures was loaded again while it was timed: {', '.join(sorted({r['label'] for r in reloaded}))} "
               f"({min(r['look'] for r in reloaded) * rule['look_seconds']} s in)")
# The census (census_start): what every launchd job of this Mac used while the side was timed.
try:
    with open(os.path.join(out, "census.json")) as handle:
        census = json.load(handle)
except (OSError, ValueError):
    census = None
# The accounts and process trees this Mac is told to watch: the CPU time they used while the side was timed.
def limit_of(text):
    try:
        return float(text)
    except (TypeError, ValueError):
        return 5.0
took = max(whole(seconds), 1)
watched = {"accounts": (os.environ.get("LS_WATCH_UIDS") or "").replace(",", " ").split(), "trees": (os.environ.get("LS_WATCH_NAMES") or "").replace(",", " ").split(),
           "account_cpu_s": round(env("LS_WATCH_ACCOUNTS") / 100, 2), "tree_cpu_s": round(env("LS_WATCH_TREES") / 100, 2),
           "limit_cpu_s_per_min": limit_of(os.environ.get("LS_WATCH_LIMIT")), "limit_why": os.environ.get("LS_WATCH_WHY") or None,
           "judged_from_s": env("LS_WATCH_AFTER", 60), "judged_least_s": env("LS_WATCH_SPAN", 60)}
watched["account_cpu_s_per_min"] = round(watched["account_cpu_s"] * 60 / took, 2)
watched["tree_cpu_s_per_min"] = round(watched["tree_cpu_s"] * 60 / took, 2)
# Judged: what they used after the side's first `judged_from_s` seconds (the launch of the app under test is theirs
# to answer), over the seconds that were judged. The whole side's use stays above, written down and not judged.
span = env("LS_WATCH_JUDGED_S")
judged = {"seconds": span, "account_cpu_s": round(env("LS_WATCH_JUDGED_ACCOUNTS") / 100, 2), "tree_cpu_s": round(env("LS_WATCH_JUDGED_TREES") / 100, 2)}
judged["account_cpu_s_per_min"] = round(judged["account_cpu_s"] * 60 / span, 2) if span else None
judged["tree_cpu_s_per_min"] = round(judged["tree_cpu_s"] * 60 / span, 2) if span else None
watched["judged"] = judged
watched["over"] = bool((watched["accounts"] or watched["trees"]) and span and span >= watched["judged_least_s"]
                       and max(judged["account_cpu_s_per_min"], judged["tree_cpu_s_per_min"]) > watched["limit_cpu_s_per_min"])
if watched["over"] and rule["on"] == "load":
    why.append(f"the watched accounts and process trees were at work while it was timed: {judged['account_cpu_s_per_min']} CPU-seconds a minute by "
               f"accounts {' '.join(watched['accounts']) or 'none'}, {judged['tree_cpu_s_per_min']} by the trees of {' '.join(watched['trees']) or 'none'} "
               f"over {span} s from {watched['judged_from_s']} s in (the limit is {watched['limit_cpu_s_per_min']:g})")
before, after = (lines("uptime-before.txt") or [None])[0], (lines("uptime-after.txt") or [None])[0]
# The side's switches (--base-env, --head-env): what the suite was told to start the app with. `pair` is "switch" when
# both sides are one app and differ in these alone.
side_env = dict(pair.split("=", 1) for pair in (os.environ.get("LS_SIDE_ENV") or "").split("\n") if "=" in pair)
entry = {
    "side": side, "commit": sha, "host": os.uname().nodename,
    "app": os.environ.get("LS_APP") or None, "env": side_env, "pair": os.environ.get("LS_PAIR") or "commits",
    "memory_gib": whole(tool("sysctl", "-n", "hw.memsize")) >> 30, "macos": tool("sw_vers", "-productVersion"),
    "uptime_before": before, "uptime_after": after, "load_before": load(before), "load_after": load(after),
    "builds_before": lines("builds-before.txt"), "builds_after": lines("builds-after.txt"),
    "builds_during": sorted({name_of(row) for row in builds}), "build_samples_during": len(builds),
    "build_lines_during": len(builds), "load_lines_during": len(others),
    "looks": looks, "build_looks": build_looks, "load_looks": load_looks, "build_looks_in_a_row": build_row, "load_looks_in_a_row": load_row,
    "load_during": seen, "build_during": built, "simulators": simulators, "watched_files": files, "disk": disk,
    "watched": watched, "paused": paused, "census": census,
    "contaminated": bool(why), "contaminated_why": "; ".join(why) or None,
    "state": state or "kept", "try": whole(attempt, 1), "seconds": whole(seconds), "loaded_ok": os.environ.get("LS_LOADED_OK") == "1",
    "void_rule": rule, "runner_version": env("LS_RUNNER_VERSION")}
if state == "voided":
    brief = {key: entry[key] for key in ("try", "seconds", "looks", "build_looks", "load_looks", "build_looks_in_a_row", "load_looks_in_a_row",
                                         "build_lines_during", "load_lines_during", "builds_during", "load_during", "build_during", "simulators",
                                         "watched_files", "disk", "load_before", "load_after", "watched", "paused")}
    if tries:
        with open(tries, "a") as handle:
            handle.write(json.dumps(brief) + "\n")
else:
    stopped = []
    try:
        with open(tries) as handle:
            stopped = [json.loads(line) for line in handle if line.strip()]
    except (OSError, ValueError):
        pass
    entry["voided_tries"] = stopped
with open(os.path.join(out, "side.json"), "w") as handle:
    json.dump(entry, handle, indent=1)
if state == "voided":
    sys.exit(0)
path = os.path.join(out, "report.json")
try:
    with open(path) as handle:
        report = json.load(handle)
except (OSError, ValueError):
    sys.exit(0)
if not isinstance(report, dict):
    sys.exit(0)
report["run_here"] = entry
with open(path, "w") as handle:
    json.dump(report, handle, indent=1)
PY
}

# worktree SHA: a detached worktree of the commit at $ROOT/wt/SHA (made once).
worktree() {
  local sha="$1" path="$ROOT/wt/$1"
  if [[ ! -e "$path/.git" ]]; then
    git -C "$ROOT/src" worktree prune
    git -C "$ROOT/src" worktree add -q --detach "$path" "$sha"
  fi
  printf '%s\n' "$path"
}

# calm_clone: no automatic git maintenance in the runner's clone. A fetch ends by starting it, detached (its parent is
# pid 1, so no launchd job owns it): it repacked this clone, 1.3 GB, beside the first minute of the side that followed,
# about 200 CPU-seconds on eight cores, on two sides in a row that had just read a new bundle. Nothing but this runner
# reads the clone; `git -C ~/large-session/src gc` by hand, when the Mac times nothing, packs it.
calm_clone() {
  [[ -d "$ROOT/src" ]] || return 0
  [[ "$(git -C "$ROOT/src" config --get maintenance.auto 2>/dev/null)" == false ]] && return 0
  git -C "$ROOT/src" config maintenance.auto false && git -C "$ROOT/src" config gc.auto 0
}

# take_bundles: the commits of every git bundle in $ROOT/bundles (NAME.bundle) that was not read yet, or changed since,
# into the clone, under refs/bundles/NAME/. A bundle is how a commit that is on no branch of the repository yet gets
# here (`git bundle create NAME.bundle BASE..BRANCH`, BASE a commit the repository has): the commits it was cut from
# are fetched from the repository first when the clone lacks them. A bundle that cannot be read is said and left.
take_bundles() {
  local file name need
  calm_clone
  for file in "$ROOT"/bundles/*.bundle; do
    [[ -f "$file" ]] || continue
    name="$(basename "$file" .bundle)"
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || continue
    [[ "$ROOT/bundles/.read-$name" -nt "$file" ]] && continue
    # The header's lines `-COMMIT subject` name the commits the bundle was cut from.
    for need in $(LC_ALL=C sed -n -e '/^$/q' -e 's/^-\([0-9a-f]\{40\}\).*/\1/p' "$file" 2>/dev/null); do
      git -C "$ROOT/src" cat-file -e "$need^{commit}" 2>/dev/null || git -C "$ROOT/src" fetch -q --no-recurse-submodules origin "$need" 2>/dev/null || true
    done
    if git -C "$ROOT/src" fetch -q --no-recurse-submodules "$file" "+refs/*:refs/bundles/$name/*" 2>/dev/null; then
      touch "$ROOT/bundles/.read-$name"
    else
      say "the bundle $file could not be read into the clone (is the commit it was cut from in the repository?): left as it is" >&2
    fi
  done
}

# resolve REF: the full commit id of a commit or branch of the repository, fetched now; or, for a full commit id the
# repository does not have, of a commit a bundle brought (take_bundles).
resolve() {
  take_bundles
  if git -C "$ROOT/src" fetch -q --no-recurse-submodules origin "$1" 2>/dev/null; then
    git -C "$ROOT/src" rev-parse --verify -q 'FETCH_HEAD^{commit}'
    return
  fi
  [[ "$1" =~ ^[0-9a-f]{40}$ ]] && git -C "$ROOT/src" rev-parse --verify -q "$1^{commit}" 2>/dev/null
}

# app_key WORKTREE: the key of the app built there: the app's sources, which is every path but scripts/cmux-next and
# scripts/measure (the bench's own scripts build nothing), as split-spring.sh keys its cache.
app_key() {
  ( cd "$1" && printf '%s-bench\n' "$( { git ls-tree HEAD | grep -v $'\tscripts$'; git ls-tree HEAD:scripts | grep -v -E $'\t(cmux-next|measure)$'; } | git hash-object --stdin)" )
}

# link_build SHA KEY: $ROOT/builds/SHA is the commit's built app (a link into the cache), for any task on this Mac
# that needs the bench app of that commit: `builds/<sha>/cmux DEV <tag>.app`.
link_build() {
  mkdir -p "$ROOT/builds"
  ln -sfn "$ROOT/cache/apps/$2" "$ROOT/builds/$1"
}

# runner_version FILE: the RUNNER_VERSION a copy of this script states (nothing for one from before it had any).
runner_version() { sed -n 's/^RUNNER_VERSION=\([0-9][0-9]*\).*/\1/p' "$1" 2>/dev/null | head -n 1; }

# build_tag SHA: the tag a build of the commit by this task gets.
build_tag() { if [[ -n "${FIXED_TAG:-}" ]]; then printf '%s\n' "$FIXED_TAG"; else printf 'ls-%s-%s\n' "$TAG_WHO" "${1:0:8}"; fi; }

# cached_app KEY: the app kept under the key, whatever tag its builder gave it ("" when none).
cached_app() {
  local found
  found="$(find "$ROOT/cache/apps/$1" -maxdepth 1 -name 'cmux DEV *.app' -type d 2>/dev/null | head -n 1)"
  [[ -n "$found" && -f "$ROOT/cache/apps/$1/ok" ]] && printf '%s\n' "$found"
  return 0
}

# build SHA: builds (or finds) the bench app of the commit (reload.sh --config bench: Release optimization, the debug.*
# verbs kept), keeps it in $ROOT/cache/apps/<key>; prints its path as the last line.
build() {
  local sha="$1" tree key app built free log="$RUN/build-$1.log" sub tag
  tree="$(worktree "$sha")"
  key="$(app_key "$tree")"
  tag="$(build_tag "$sha")"
  app="$(cached_app "$key")"
  if [[ -n "$app" ]]; then
    touch "$ROOT/cache/apps/$key/ok"
    link_build "$sha" "$key"
    say "build ${sha:0:12}: cached (key $key)" >&2
    printf '%s\n' "$app"
    return 0
  fi
  # A Mac kept quiet for timing compiles nothing: the file $ROOT/no-build (its text says where apps are built) makes a
  # commit whose app is not in the cache a refusal, with the key to bring.
  if [[ -f "$ROOT/no-build" ]]; then
    say "build ${sha:0:12}: refused, this Mac does not build ($ROOT/no-build: $(head -c 400 "$ROOT/no-build" | tr '\n' ' ')). Its app is not in the cache: build it elsewhere (--build-only there) and copy that Mac's cache/apps/$key to $ROOT/cache/apps/, or pass --head-app / --base-app" >&2
    return 1
  fi
  free="$(df -Pk "$ROOT" | awk 'NR==2 { print int($4 / 1048576) }')"
  (( free >= MIN_FREE_GIB )) || { say "build ${sha:0:12}: only $free GiB free under $ROOT (needs $MIN_FREE_GIB): remove old folders of $ROOT/wt and $ROOT/cache/apps" >&2; return 1; }
  say "build ${sha:0:12}: building the bench app as tag $tag (log $log)" >&2
  # This Mac's architecture only (--native-arch: the Release configuration would compile an x86_64 slice too, about
  # twice the build): a Release-optimized build also asks for a universal acpmux, which is published for merged
  # commits alone, so the build of an unmerged commit stopped there (mini-cmux15, 2026-12-07).
  if ! ( cd "$tree"
         for sub in ghostty ghostty-next; do
           [[ -e "$sub/.git" ]] || git submodule update --init --depth 1 "$sub"
         done
         if [[ ! -f GhosttyKit.xcframework/Info.plist ]]; then
           rm -rf GhosttyKit.xcframework
           GHOSTTYKIT_ARCHIVE_CACHE_DIR="$ROOT/cache/ghosttykit-archives" ./scripts/download-prebuilt-ghosttykit.sh
         fi
         CMUX_DEV_BACKEND_MODE=local CMUX_NEXT_ACPMUX_ARCHS="${CMUX_NEXT_ACPMUX_ARCHS:-$(uname -m)}" \
           ./scripts/reload.sh --tag "$tag" --config bench --native-arch ) > "$log" 2>&1; then
    say "build ${sha:0:12}: FAILED; the errors of $log:" >&2
    { grep -E "error:|BUILD FAILED|reload FAILED" "$log" | head -n 30; tail -n 6 "$log"; } | cut -c1-400 >&2
    return 1
  fi
  built="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$log" | tail -n 1)"
  [[ -n "$built" && -d "$built" ]] || { say "build ${sha:0:12}: reload.sh printed no app path (see $log)" >&2; return 1; }
  rm -rf "${ROOT:?}/cache/apps/$key.tmp" "${ROOT:?}/cache/apps/$key"
  mkdir -p "$ROOT/cache/apps/$key.tmp"
  ditto "$built" "$ROOT/cache/apps/$key.tmp/$(basename "$built")"
  # The build's symbols, beside the app: the bench build's binaries carry no names (a stall's frame reads
  # `CmuxNextApp +0x1a557dc`), and the DerivedData that holds the dSYMs is removed below.
  mkdir -p "$ROOT/cache/apps/$key.tmp/symbols"
  find "$(dirname "$built")" -maxdepth 2 -name '*.dSYM' -type d -exec cp -R {} "$ROOT/cache/apps/$key.tmp/symbols/" \; 2>/dev/null || true
  say "build ${sha:0:12}: kept $(find "$ROOT/cache/apps/$key.tmp/symbols" -maxdepth 1 -name '*.dSYM' | wc -l | tr -d ' ') dSYMs of $(dirname "$built")" >&2
  mv "$ROOT/cache/apps/$key.tmp" "$ROOT/cache/apps/$key"
  touch "$ROOT/cache/apps/$key/ok"
  app="$(cached_app "$key")"
  # This build's own DerivedData (its tag is no other build's), now that the app is kept.
  if [[ "${LARGE_SESSION_KEEP_DERIVED:-0}" != 1 && "$built" == "$HOME/Library/Developer/Xcode/DerivedData/cmux-$tag/"* ]]; then
    rm -rf "$HOME/Library/Developer/Xcode/DerivedData/cmux-$tag"
  fi
  # The six apps used last stay; older ones go (a few GiB each).
  # shellcheck disable=SC2012 # the folder names are hashes
  ls -1t "$ROOT/cache/apps"/*/ok 2>/dev/null | tail -n +7 | while read -r old; do rm -rf "$(dirname "$old")"; done
  link_build "$sha" "$key"
  say "build ${sha:0:12}: built and kept (key $key)" >&2
  printf '%s\n' "$app"
}

# start_bench APP OUT: the suite on APP, in the background, its output in OUT/bench.log; sets bench_pid. The side's
# switches (side_env, NAME=VALUE each) go to the suite as --app-env: it starts the app with them.
start_bench() {
  local app="$1" out="$2" one env_args=()
  for one in ${side_env[@]+"${side_env[@]}"}; do env_args+=(--app-env "$one"); done
  ( cd "$harness" && CI_SHARED_CACHE_DIR="$ROOT/cache" exec python3 scripts/cmux-next/split-spring-terminal.py \
      --tag "$(basename "$app" .app | sed 's/^cmux DEV //')" --app "$app" --out "$out" --json "$out/report.json" --suite=large-session \
      --symbols "$(dirname "$app")/symbols" \
      ${env_args[@]+"${env_args[@]}"} \
      ${bench_args[@]+"${bench_args[@]}"} ) > "$out/bench.log" 2>&1 &
  bench_pid=$!
}

# pair_of BASE HEAD BASE_APP HEAD_APP SWITCHES: `switch` when the sides are one app of one commit and SWITCHES (how
# many NAME=VALUE the two sides were given) is not zero: they differ in the environment alone. Else `commits`.
pair_of() {
  if (( ${5:-0} > 0 )) && [[ "$1" == "$2" && "$3" == "$4" ]]; then echo switch; else echo commits; fi
}

# env_pair TEXT: is TEXT one NAME=VALUE (a name an environment can hold; the value may be empty)?
env_pair() { [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; }

# env_words PAIR...: the pairs in the order of their names, on one line (`(none)` for no pair): how a side is named.
env_words() {
  local words
  if (( ! $# )); then printf '(none)\n'; return 0; fi
  words="$(printf '%s\n' "$@" | LC_ALL=C sort | tr '\n' ' ')"
  printf '%s\n' "${words% }"
}

# env_one_sided BASE_PAIR... -- HEAD_PAIR...: the names one side sets and the other does not, on one line.
env_one_sided() {
  local base_names="" head_names="" seen_dash=0 pair
  for pair in "$@"; do
    if [[ "$pair" == -- ]]; then seen_dash=1; continue; fi
    if (( seen_dash )); then head_names+="${pair%%=*}"$'\n'; else base_names+="${pair%%=*}"$'\n'; fi
  done
  local names
  names="$({ comm -3 <(printf '%s' "$base_names" | LC_ALL=C sort -u) <(printf '%s' "$head_names" | LC_ALL=C sort -u) || true; } | tr -d '\t' | LC_ALL=C sort | tr '\n' ' ')"
  printf '%s\n' "${names% }"
}

# end_app APP: the tagged app and its daemons, ended (after the suite, or after a side that was stopped).
end_app() { python3 "$harness/scripts/cmux-next/tag_teardown.py" "$1" >/dev/null 2>&1 || true; }

# stop_bench APP: ends a suite that is being timed (its PID; its own handlers end what it started), then the tagged
# app, then whatever the suite had started that is still there (each by its PID and start time, never by a name).
stop_bench() {
  local app="$1" strays line pid born
  [[ -n "${bench_pid:-}" ]] || return 0
  strays="$(descendants "$bench_pid" || true)"
  kill -TERM "$bench_pid" 2>/dev/null || true
  # Its handlers end the app and the agents it started; one that does not end in STOP_WAIT seconds is killed.
  local waited=0
  while kill -0 "$bench_pid" 2>/dev/null && (( waited < ${LARGE_SESSION_STOP_WAIT:-180} )); do
    sleep 1
    waited=$((waited + 1))
  done
  if kill -0 "$bench_pid" 2>/dev/null; then
    say "the stopped suite (pid $bench_pid) did not end in $waited s: killed"
    kill -KILL "$bench_pid" 2>/dev/null || true
  fi
  wait "$bench_pid" 2>/dev/null || true
  bench_pid=""
  end_app "$app"
  while IFS= read -r line; do
    pid="${line%%|*}" born="${line#*|}"
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    if kill -0 "$pid" 2>/dev/null && [[ "$(born_of "$pid")" == "$born" ]]; then
      say "ending a process the stopped suite left: pid $pid ($(ps -o comm= -p "$pid" 2>/dev/null | cut -c1-80))"
      kill -TERM "$pid" 2>/dev/null || true
    fi
  done <<< "$strays"
}

# measure_side SIDE I APP SHA: one side of one run, timed. A side timed beside somebody else's work is void for
# timings: a build seen in VOID_LOOKS looks in a row while the suite runs, or one other process that is not the
# benchmark's busy in that many looks in a row, ends this try (the suite is stopped, what it wrote goes to
# $RUN/void/), the Mac is waited quiet and the side runs again, at most VOID_RETRIES times. The last try runs to its
# end whatever starts beside it and is kept, marked contaminated (record_host). --loaded-ok stops nothing.
measure_side() {
  local side="$1" i="$2" app="$3" sha="$4" out="$RUN/$1-$2" tries="$RUN/void/$1-$2.tries" tag
  local attempt=0 need_quiet=0 not_quiet looks build_looks load_looks build_row build_worst load_row load_worst seen builds loads stop began tick follow_pid
  local watched watch_accounts watch_trees watch_stop judged_accounts judged_trees judged_began sims sims_up sim_new sim_pid stamps stamps_now file_new file_path
  local paused_now paused_label census_pid=""
  tag="$(basename "$app" .app | sed 's/^cmux DEV //')"
  mkdir -p "$RUN/void"
  : > "$tries"
  while :; do
    attempt=$((attempt + 1))
    not_quiet=0
    # The agents this Mac keeps paused while it measures: one that is loaded again (a deploy, a restart) is not this
    # runner's to pause, and a side beside it is no measurement.
    paused_now="$(paused_loaded)"
    if [[ -n "$paused_now" ]]; then
      not_run="$side run $i (try $attempt): this Mac measures only with these agents paused, and launchd has them loaded again: $paused_now"
      printf '%s\n' "$not_run" >> "$RUN/not-run.txt"
      say "NOT RUN: $not_run. This runner pauses nothing: tell whoever paused them. The sides before this one stay as they are, and the run ends here (exit 69)"
      return 0
    fi
    if (( loaded_ok )); then
      say "--loaded-ok: timing beside whatever else runs on this Mac; counts hold, times do not"
    elif (( need_quiet )) || ! { rm -f "$RUN/.quiet-looks"; quiet_pair "$RUN/.quiet-looks" > /dev/null; }; then
      # Somebody's work started under the lock: the lock goes back while this run waits for it.
      release_measure_lock
      wait_quiet soft || not_quiet=1
      take_measure_lock
    fi
    mkdir -p "$out"
    uptime > "$out/uptime-before.txt"
    heavy_builds > "$out/builds-before.txt"
    : > "$out/builds-during.txt"
    : > "$out/load-during.txt"
    rm -f "$out/.load-rows"
    say "measuring $side ${sha:0:12}, run $i of $runs$(if (( attempt > 1 )); then printf ', try %d of %d' "$attempt" "$((VOID_RETRIES + 1))"; fi) (log $out/bench.log); uptime:$(cat "$out/uptime-before.txt")"
    app_running="$app"
    began=$SECONDS looks=0 build_looks=0 load_looks=0 build_row=0 build_worst=0 load_row=0 load_worst=0 stop=0 seen=""
    watch_accounts=0 watch_trees=0 watch_stop=0 judged_accounts=0 judged_trees=0 judged_began=0
    rm -f "$out/.watched"
    : > "$out/watched-during.txt"
    watched_step "$out/.watched" > /dev/null || true
    sims_up="$(sims_now || true)"
    printf '%s\n' "$sims_up" | sed '/^$/d' > "$out/simulators-before.txt"
    : > "$out/simulators-during.txt"
    stamps="$(files_stamp || true)"
    printf '%s\n' "$stamps" | sed '/^$/d' > "$out/files-before.txt"
    : > "$out/files-during.txt"
    printf '%s\n' $PAUSED_LABELS > "$out/paused.txt"
    : > "$out/paused-during.txt"
    df -g "$HOME" 2>/dev/null | awk 'NR == 2 { print $4 }' > "$out/disk-free-before.txt" || true
    start_bench "$app" "$out"
    census_start "$out" "$bench_pid" "$app" "$tag"
    # The suite's own lines, as they come, in the run's log.
    tail -n +1 -F "$out/bench.log" 2>/dev/null > >(grep --line-buffered -E '^(large-session|LARGE-SESSION)') &
    follow_pid=$!  # the tail; its grep ends with it
    # Somebody else's work that starts while this side is timed is seen here, every LOOK_SECONDS, and written down
    # (builds-during.txt: `PID CPU% NAME`; load-during.txt: `LOOK PID CPU% NAME`).
    while kill -0 "$bench_pid" 2>/dev/null; do
      for (( tick = 0; tick < LOOK_SECONDS; tick++ )); do
        kill -0 "$bench_pid" 2>/dev/null || break 2
        sleep 1
      done
      seen="$(look_for_load "$bench_pid" "$app" "$tag" || true)"
      looks=$((looks + 1))
      builds="$(printf '%s\n' "$seen" | sed -n 's/^build //p')"
      loads="$(printf '%s\n' "$seen" | sed -n 's/^load //p')"
      if [[ -n "$builds" ]]; then
        build_looks=$((build_looks + 1)) build_row=$((build_row + 1))
        printf '%s\n' "$builds" | sed "s/^/$looks /" >> "$out/builds-during.txt"
      else
        build_row=0
      fi
      if (( build_row > build_worst )); then build_worst=$build_row; fi
      if [[ -n "$loads" ]]; then
        load_looks=$((load_looks + 1))
        printf '%s\n' "$loads" | sed "s/^/$looks /" >> "$out/load-during.txt"
      fi
      load_row="$(printf '%s\n' "$seen" | load_streak "$out/.load-rows" || echo 0)"
      if (( load_row > load_worst )); then load_worst=$load_row; fi
      # The watched accounts and trees (watched-during.txt: `LOOK ACCOUNTS TREES`, hundredths of a CPU-second).
      watched="$(watched_step "$out/.watched" || echo "0 0")"
      watch_accounts=$((watch_accounts + ${watched%% *})) watch_trees=$((watch_trees + ${watched##* }))
      # Judged from WATCH_AFTER seconds in: the look that passes it starts the judged stretch, the next ones are in it.
      if (( judged_began )); then
        judged_accounts=$((judged_accounts + ${watched%% *})) judged_trees=$((judged_trees + ${watched##* }))
      elif (( SECONDS - began >= WATCH_AFTER )); then
        judged_began=$SECONDS
      fi
      echo "$looks $watched" >> "$out/watched-during.txt"
      # A simulator that came up since the look before (simulators-during.txt: `LOOK PID` of its launchd_sim), and a
      # watched file that was written since then (files-during.txt: `LOOK PATH`).
      sims="$(sims_now || true)"
      sim_new="$(sims_new "$sims_up" "$sims")"
      sims_up="$sims"
      for sim_pid in $sim_new; do echo "$looks $sim_pid" >> "$out/simulators-during.txt"; done
      stamps_now="$(files_stamp || true)"
      file_new="$(files_changed "$stamps" "$stamps_now")"
      stamps="$stamps_now"
      for file_path in $file_new; do echo "$looks $file_path" >> "$out/files-during.txt"; done
      # A paused agent that is loaded again (paused-during.txt: `LOOK LABEL`) stops the side whatever the rule: the
      # next try finds it loaded and ends the run.
      paused_now="$(paused_loaded)"
      for paused_label in $paused_now; do echo "$looks $paused_label" >> "$out/paused-during.txt"; done
      if [[ -n "$paused_now" ]] && (( ! loaded_ok )); then
        stop=1
        seen="agent - an agent this Mac keeps paused while it measures was loaded again ($paused_now)"
        break
      fi
      if (( loaded_ok || not_quiet || attempt > VOID_RETRIES )) || [[ "$VOID_ON" == off ]]; then continue; fi
      if (( build_row >= VOID_LOOKS )) || { [[ "$VOID_ON" == load ]] && (( load_row >= VOID_LOOKS )); }; then
        stop=1
        break
      fi
      if [[ "$VOID_ON" == load ]] && (( judged_began && SECONDS - judged_began >= WATCH_SPAN )) && watched_over "$judged_accounts" "$judged_trees" "$((SECONDS - judged_began))"; then
        stop=1 watch_stop=1
        seen="watched - $(per_minute "$judged_accounts" "$((SECONDS - judged_began))") and $(per_minute "$judged_trees" "$((SECONDS - judged_began))") CPU-seconds a minute by the watched accounts and trees over $((SECONDS - judged_began)) s (the limit is $WATCH_CPU_PER_MIN)"
        break
      fi
      if [[ "$VOID_ON" == load && -n "$sim_new" ]]; then
        stop=1
        seen="simulator - a simulator was booted on this Mac while it was timed (launchd_sim pid $sim_new)"
        break
      fi
      if [[ "$VOID_ON" == load && -n "$file_new" ]]; then
        stop=1
        seen="builder - a background builder of this Mac wrote $file_new while it was timed"
        break
      fi
    done
    if (( stop )); then
      say "VOID: $side run $i, try $attempt, $((SECONDS - began)) s in: somebody else's work ran while it was timed ($(printf '%s\n' "$seen" | awk '{ $2 = ""; print }' | tr -s ' ' | tr '\n' ';' | cut -c1-300)): this try is stopped and the side runs again when the Mac is quiet"
      uptime > "$out/uptime-after.txt"
      df -g "$HOME" 2>/dev/null | awk 'NR == 2 { print $4 }' > "$out/disk-free-after.txt" || true
      stop_bench "$app"
      app_running=""
      census_stop "$out"
      kill "$follow_pid" 2>/dev/null || true
      wait "$follow_pid" 2>/dev/null || true
      heavy_builds > "$out/builds-after.txt"
      LS_LOOKS="$looks" LS_BUILD_LOOKS="$build_looks" LS_LOAD_LOOKS="$load_looks" LS_BUILD_ROW="$build_worst" LS_LOAD_ROW="$load_worst" LS_NOT_QUIET="$not_quiet" \
        LS_WATCH_ACCOUNTS="$watch_accounts" LS_WATCH_TREES="$watch_trees" \
        LS_WATCH_JUDGED_ACCOUNTS="$judged_accounts" LS_WATCH_JUDGED_TREES="$judged_trees" LS_WATCH_JUDGED_S="$(( judged_began ? SECONDS - judged_began : 0 ))" \
        record_host "$out" "$side" "$sha" voided "$attempt" "$((SECONDS - began))" "$tries"
      rm -rf "${RUN:?}/void/$side-$i.try$attempt"
      mv "$out" "$RUN/void/$side-$i.try$attempt"
      need_quiet=1
      continue
    fi
    wait "$bench_pid" || code=$?
    bench_pid=""
    census_stop "$out"
    sleep 1
    kill "$follow_pid" 2>/dev/null || true
    wait "$follow_pid" 2>/dev/null || true
    end_app "$app"
    app_running=""
    uptime > "$out/uptime-after.txt"
    df -g "$HOME" 2>/dev/null | awk 'NR == 2 { print $4 }' > "$out/disk-free-after.txt" || true
    heavy_builds > "$out/builds-after.txt"
    watched="$(watched_step "$out/.watched" || echo "0 0")"  # what they used since the last look
    watch_accounts=$((watch_accounts + ${watched%% *})) watch_trees=$((watch_trees + ${watched##* }))
    if (( judged_began )); then judged_accounts=$((judged_accounts + ${watched%% *})) judged_trees=$((judged_trees + ${watched##* })); fi
    LS_LOOKS="$looks" LS_BUILD_LOOKS="$build_looks" LS_LOAD_LOOKS="$load_looks" LS_BUILD_ROW="$build_worst" LS_LOAD_ROW="$load_worst" LS_NOT_QUIET="$not_quiet" \
      LS_WATCH_ACCOUNTS="$watch_accounts" LS_WATCH_TREES="$watch_trees" \
      LS_WATCH_JUDGED_ACCOUNTS="$judged_accounts" LS_WATCH_JUDGED_TREES="$judged_trees" LS_WATCH_JUDGED_S="$(( judged_began ? SECONDS - judged_began : 0 ))" \
      record_host "$out" "$side" "$sha" kept "$attempt" "$((SECONDS - began))" "$tries"
    # side.json holds the verdict (record_host): one rule, written once.
    if grep -q '"contaminated": true' "$out/side.json" 2>/dev/null; then
      say "CONTAMINATED: $side run $i (try $attempt): a build in $build_looks and another busy process in $load_looks of $looks looks (in a row: $build_worst and $load_worst)$(if (( not_quiet )); then printf ', and the Mac was not quiet at its start'; fi): its counts are kept, its times are void (the summary leaves them out)"
    else
      say "quiet: $side run $i (try $attempt): a build in $build_looks and another busy process in $load_looks of $looks looks (in a row: $build_worst and $load_worst)"
    fi
    [[ -f "$out/report.json" ]] || say "NO REPORT from $side run $i (exit $code): the last lines of $out/bench.log: $(tail -n 5 "$out/bench.log" | tr '\n' ' ' | cut -c1-600)"
    return 0
  done
}

job() {
  RUN="$1"
  shift
  local base_ref="$1" head_ref="$2"
  shift 2
  local runs=1 harness_ref="" bench_args=() code=0 build_only=0 loaded_ok=0 fixture_sizes="" given_head_app="" given_base_app="" verify_pr="" verify_target="" base_from=""
  local base_env=() head_env=() side_env=() pair="commits"
  while (( $# )); do
    case "$1" in
      --runs) runs="$2"; shift 2 ;;
      --harness) harness_ref="$2"; shift 2 ;;
      --build-only) build_only=1; shift ;;
      --loaded-ok) loaded_ok=1; shift ;;
      --tag-who) TAG_WHO="$2"; shift 2 ;;
      --tag) FIXED_TAG="$2"; shift 2 ;;
      --fixture) fixture_sizes="$2"; shift 2 ;;
      --head-app) given_head_app="$2"; shift 2 ;;
      --verify-pr) verify_pr="$2"; shift 2 ;;
      --base-from) base_from="$2"; shift 2 ;;
      --target) verify_target="$2"; shift 2 ;;
      --base-app) given_base_app="$2"; shift 2 ;;
      --base-env) env_pair "$2" || die "--base-env $2: wanted NAME=VALUE" 2; base_env+=("$2"); shift 2 ;;
      --head-env) env_pair "$2" || die "--head-env $2: wanted NAME=VALUE" 2; head_env+=("$2"); shift 2 ;;
      --arms|--lanes|--only-lanes) bench_args+=("$1" "$2"); shift 2 ;;
      --) shift; bench_args+=("$@"); break ;;
      *) bench_args+=("$1"); shift ;;
    esac
  done
  bench_pid="" app_running="" measure_lock_mine=0
  # shellcheck disable=SC2329 # run by the trap
  finish() {
    local code=$?
    trap - EXIT TERM INT HUP
    if [[ -n "$bench_pid" ]] && kill -0 "$bench_pid" 2>/dev/null; then
      kill -TERM "$bench_pid" 2>/dev/null || true  # the bench this script started, by its PID
      wait "$bench_pid" 2>/dev/null || true
    fi
    if [[ -n "$app_running" && -n "${harness:-}" ]]; then
      python3 "$harness/scripts/cmux-next/tag_teardown.py" "$app_running" >/dev/null 2>&1 || true
    fi
    release_measure_lock
    echo "$code" > "$RUN/exit"
    rm -rf "$ROOT/lock"
    launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true  # the job's own label: launchd forgets it
  }
  trap finish EXIT
  trap 'say "stopped by a signal"; exit 143' TERM INT HUP

  touch "$RUN/started"  # crash reports newer than this are this run's
  say "run $(basename "$RUN") on $(hostname -s) (macOS $(sw_vers -productVersion), $(sysctl -n hw.ncpu) cores, $(( $(sysctl -n hw.memsize) / 1073741824 )) GiB), session $(launchctl managername)"
  [[ "$(launchctl managername)" == Aqua ]] || die "this job is not in the console session ($(launchctl managername)): is $(id -un) logged in on this Mac's screen?" 69
  mkdir -p "$ROOT/wt" "$ROOT/cache"
  if [[ ! -d "$ROOT/src/.git" ]]; then
    say "cloning $REPO_URL"
    git clone -q --filter=blob:none --no-checkout "$REPO_URL" "$ROOT/src"
  fi
  local base head harness_sha="" ref
  base="$(resolve "$base_ref")" || die "no commit or branch $base_ref in $REPO_URL"
  head="$(resolve "$head_ref")" || die "no commit or branch $head_ref in $REPO_URL"
  for ref in ${harness_ref:-$HARNESS_REFS}; do
    harness_sha="$(resolve "$ref")" || { harness_sha=""; continue; }
    git -C "$ROOT/src" cat-file -e "$harness_sha:$SUITE" 2>/dev/null && break
    harness_sha=""
  done
  [[ -n "$harness_sha" ]] || die "no harness: none of ${harness_ref:-$HARNESS_REFS} holds $SUITE"
  harness="$(worktree "$harness_sha")"
  say "base ${base:0:12}  head ${head:0:12}  harness ${harness_sha:0:12}  runs $runs  bench arguments: ${bench_args[*]-}"
  if (( ${#base_env[@]} + ${#head_env[@]} )); then
    # A suite from before --app-env takes the argument and does nothing with it: both sides would be the same app
    # with the same switches, compared as if they differed.
    grep -q -- '"--app-env"' "$harness/$SUITE" || die "refused: the harness ${harness_sha:0:12} cannot set the app's environment (its suite has no --app-env): --base-env and --head-env need a harness that has it" 64
    [[ -z "$base_from" ]] || die "refused: --base-from takes the base side from another run, and --base-env/--head-env time both sides here on one app" 64
  fi
  # The installed copy follows the default harness's own; a run on another harness (a task's branch, --harness)
  # leaves it alone (such a run put its older runner over the installed one, mini-cmux15 2026-12-07).
  if [[ -z "$harness_ref" ]] && ! cmp -s "$harness/scripts/cmux-next/large-session-run-here.sh" "$ROOT/run-here.sh" 2>/dev/null; then
    local theirs mine
    theirs="$(runner_version "$harness/scripts/cmux-next/large-session-run-here.sh")"
    mine="$(runner_version "$ROOT/run-here.sh")"
    if (( ${theirs:-0} >= ${mine:-0} )); then
      cp "$harness/scripts/cmux-next/large-session-run-here.sh" "$ROOT/run-here.sh.new" && chmod +x "$ROOT/run-here.sh.new" \
        && mv "$ROOT/run-here.sh.new" "$ROOT/run-here.sh" && say "installed this harness's runner as $ROOT/run-here.sh"
    else
      say "kept the installed runner (version ${mine:-0}): this harness's is older (version ${theirs:-0})"
    fi
  fi

  wait_lock_free
  local base_app head_app sides=(head) given
  for given in "$given_head_app" "$given_base_app"; do
    [[ -z "$given" || -d "$given/Contents/MacOS" ]] || die "no app bundle at $given" 66
  done
  if [[ -n "$given_head_app" ]]; then
    head_app="$given_head_app"
    say "head ${head:0:12}: the app given, $head_app (not built here; the commit is taken on the caller's word)"
  else
    head_app="$(build "$head" | tail -n 1)" || exit 70
  fi
  base_app="$head_app"
  if [[ "$base" != "$head" || -n "$given_base_app" ]]; then
    if [[ -n "$given_base_app" ]]; then
      base_app="$given_base_app"
      say "base ${base:0:12}: the app given, $base_app (not built here)"
    else
      base_app="$(build "$base" | tail -n 1)" || exit 70
    fi
    sides=(base head)
  fi
  if (( ${#base_env[@]} + ${#head_env[@]} )); then
    sides=(base head)
    pair="$(pair_of "$base" "$head" "$base_app" "$head_app" "$(( ${#base_env[@]} + ${#head_env[@]} ))")"
    if [[ "$pair" == switch ]]; then
      # One bundle, two environments: the same binary on both sides.
      [[ "$(env_words ${base_env[@]+"${base_env[@]}"})" != "$(env_words ${head_env[@]+"${head_env[@]}"})" ]] || die "refused: a switch pair whose sides have the same environment ($(env_words ${head_env[@]+"${head_env[@]}"})) is one side twice: give the same commit twice without --base-env and --head-env for that" 64
      say "SWITCH PAIR: one app ($(basename "$head_app"), commit ${head:0:12}), two environments: base $(env_words ${base_env[@]+"${base_env[@]}"}) | head $(env_words ${head_env[@]+"${head_env[@]}"})"
      local unset_names
      unset_names="$(env_one_sided ${base_env[@]+"${base_env[@]}"} -- ${head_env[@]+"${head_env[@]}"})"
      [[ -z "$unset_names" ]] || say "NOTE: set on one side only: $unset_names. The other side runs with this build's default for it, whatever that is; give 0 and 1 to say which"
    else
      say "environment per side: base $(env_words ${base_env[@]+"${base_env[@]}"}) | head $(env_words ${head_env[@]+"${head_env[@]}"}). NOT a switch pair: the sides are two commits or two apps, so they differ in more than the environment"
    fi
  fi

  if (( build_only )); then
    say "built: $head_app$([[ "$base" != "$head" ]] && printf ' and %s' "$base_app")"
    exit 0
  fi
  if [[ -n "$fixture_sizes" ]]; then
    # The saved-session fixtures (scripts/perf-bench/session_fixture.py): built once into the cache (thousands of
    # shells through a headless daemon), then the app launched on each, its memory and launch time read, and quit.
    (( loaded_ok )) || wait_quiet
    take_measure_lock
    local size out
    for size in ${fixture_sizes//,/ }; do
      out="$RUN/fixture-$size"
      mkdir -p "$out"
      say "fixture $size with $(basename "$head_app") (log $out/fixture.log); uptime:$(uptime)"
      app_running="$head_app"
      ( cd "$harness" && CI_SHARED_CACHE_DIR="$ROOT/cache" exec python3 scripts/perf-bench/session_fixture.py launch \
          --app "$head_app" --workspaces "$size" --out "$out" ) > "$out/fixture.log" 2>&1 &
      bench_pid=$!
      wait "$bench_pid" || code=$?
      bench_pid=""
      python3 "$harness/scripts/cmux-next/tag_teardown.py" "$head_app" >/dev/null 2>&1 || true
      app_running=""
      say "fixture $size: exit $code; $(grep -E '^SESSION-FIXTURE ' "$out/fixture.log" | tail -n 1 | cut -c1-1500 || true)"
      (( code == 0 )) || { tail -n 25 "$out/fixture.log" | cut -c1-400; break; }
    done
    release_measure_lock
    say "fixture tag: $(basename "$head_app" .app | sed 's/^cmux DEV //') (a fixture is its tag's: the suite's huge arm must run an app of this tag; --tag NAME pins it across commits)"
    say "fixture reports: $(hostname -s):$RUN/fixture-<size>/ ; cache: $ROOT/cache/session-fixtures ($(du -sh "$ROOT/cache/session-fixtures" 2>/dev/null | cut -f1))"
    exit "$code"
  fi
  # --base-from RUN[:SIDE]: the base side is not measured again; its reports are an earlier run's (SIDE `head` or `base`
  # of ~/large-session/runs/RUN, default head: a run of the tip alone). One measurement of a tip serves every pull
  # request verified against that tip; the page names the run they came from. Same app key or it is refused.
  if [[ -n "$base_from" ]]; then
    local from_run="${base_from%%:*}" from_side="head" n=0 d
    [[ "$base_from" == *:* ]] && from_side="${base_from##*:}"
    for d in "$ROOT/runs/$from_run/$from_side"-*; do
      [[ -f "$d/report.json" ]] || continue
      n=$((n + 1))
      mkdir -p "$RUN/base-$n"
      cp "$d/report.json" "$RUN/base-$n/report.json"
      [[ -f "$d/side.json" ]] && cp "$d/side.json" "$RUN/base-$n/side.json"
    done
    (( n > 0 )) || die "--base-from $base_from: no report under $ROOT/runs/$from_run/$from_side-*" 66
    grep -q "\"commit\": \"$base\"" "$RUN/base-1/report.json" || die "--base-from $base_from: those reports are not of the base commit ${base:0:12}" 66
    say "base ${base:0:12}: $n report(s) taken from run $from_run ($from_side), not measured again"
    echo "$from_run:$from_side" > "$RUN/base-from"
    sides=(head)
  fi
  # Quiet first, then the lock: a run that waits for somebody's build must not hold the lock while it waits.
  (( loaded_ok )) || wait_quiet
  take_measure_lock
  local i side app sha order not_run=""
  for (( i = 1; i <= runs; i++ )); do
    order=("${sides[@]}")
    # Interleaved: base, head, then head, base, so a drift of the Mac over the hour is not one side's.
    if (( ${#sides[@]} == 2 && i % 2 == 0 )); then order=(head base); fi
    for side in "${order[@]}"; do
      if [[ "$side" == base ]]; then
        app="$base_app" sha="$base" side_env=(${base_env[@]+"${base_env[@]}"})
      else
        app="$head_app" sha="$head" side_env=(${head_env[@]+"${head_env[@]}"})
      fi
      measure_side "$side" "$i" "$app" "$sha"
      [[ -z "$not_run" ]] || break 2
    done
  done
  release_measure_lock
  # The crash reports macOS wrote for a cmux process since this run started: a Release build that dies at launch (a
  # trap no Debug test hits) shows here within the run, not in a person's NIGHTLY.
  find "$HOME/Library/Logs/DiagnosticReports" -maxdepth 1 -name 'cmux*.ips' -newer "$RUN/started" 2>/dev/null | sort > "$RUN/crash-reports.txt" || true
  mkdir -p "$RUN/crash-reports"
  while read -r ips; do [[ -n "$ips" ]] && cp "$ips" "$RUN/crash-reports/" 2>/dev/null || true; done < "$RUN/crash-reports.txt"
  local verify_args=()
  [[ -n "$verify_pr" ]] && verify_args+=(--verify "$verify_pr")
  [[ -n "$verify_target" ]] && verify_args+=(--target "$verify_target")
  if (( ${#verify_args[@]} )); then verify_args+=(--stable "$ROOT/stable-metrics.json"); fi
  python3 "$harness/scripts/cmux-next/large_session_summary.py" --run "$RUN" --base "$base" --head "$head" \
    --harness "$harness_sha" --host "$(hostname -s)" ${verify_args[@]+"${verify_args[@]}"} || code=$?
  if [[ -n "$not_run" ]]; then code=69; fi  # a side was not run: the summary above is of the sides before it
  # A harness from before sides were voided has a summary that averages a contaminated side with the quiet ones.
  local dirty
  dirty="$(grep -l '"contaminated": true' "$RUN"/*-*/side.json 2>/dev/null | sed -e "s|^$RUN/||" -e 's|/side.json$||' | tr '\n' ' ' || true)"
  if [[ -n "$dirty" ]] && ! grep -q holds_under_load "$harness/scripts/cmux-next/large_session_summary.py" 2>/dev/null; then
    say "WARNING: contaminated: ${dirty% }. This harness's summary is from before sides were voided: its medians, ranges and verdict INCLUDE the times of those sides. Read the quiet sides' reports, or summarize the run again with a harness that has the rule"
  fi
  say "reports: $(hostname -s):$RUN (summary.html, summary.json, <side>-<n>/report.json, <side>-<n>/side.json)"
  printf 'LARGE-SESSION-RUN {"host": "%s", "run": "%s", "summary": "%s/summary.json", "html": "%s/summary.html", "base": "%s", "head": "%s", "harness": "%s", "exit": %d}\n' \
    "$(hostname -s)" "$RUN" "$RUN" "$RUN" "$base" "$head" "$harness_sha" "$code"
  exit "$code"
}

# ---------------------------------------------------------------- the command (an ssh shell)

# Sourced by its tests (LARGE_SESSION_LIB=1): the functions above, nothing run.
if [[ "${LARGE_SESSION_LIB:-}" == 1 ]]; then
  # shellcheck disable=SC2317 # reached when the file is run, not sourced
  return 0 2>/dev/null || exit 0
fi
# The command is one function, so bash has read all of it before any of it runs: a caller that waits in line for an
# hour goes on with the text it started with, whatever was installed over this file meanwhile (a copy put in place
# with cp over a waiting caller made that caller go on at its old offset in the new text). Install with mv all the same.
front() {
  if [[ "${1:-}" == "--job" ]]; then
    shift
    job "$@"
  fi
  case "${1:-}" in
    ""|-h|--help) awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    --status) status; exit $? ;;
    --attach)
      job_running || die "nothing is running here" 1
      follow "$(cat "$ROOT/lock/run")" ;;
    --stop)
      job_running || die "nothing is running here" 1
      say "stopping: $(holder)"
      launchctl bootout "$DOMAIN/$LABEL" || true  # SIGTERM to the job: its trap ends the bench and the tagged app
      exit 0 ;;
  esac
  # --slot: one command that is no run, in the line of the runs (slot).
  if [[ "${1:-}" == "--slot" ]]; then
    shift
    slot_who="${SSH_CLIENT:-local}" slot_wait=0 slot_limit=600 slot_usage="usage: $(basename "$0") --slot --who NAME [--limit SECONDS] [--wait] -- CMD [ARG...]"
    while (( $# )); do
      case "$1" in
        --who) slot_who="${2:-} (${SSH_CLIENT:-local})"; shift 2 || die "$slot_usage" 2 ;;
        --limit) slot_limit="${2:-}"; shift 2 || die "$slot_usage" 2 ;;
        --wait) slot_wait=1; shift ;;
        --) shift; break ;;
        *) die "$slot_usage" 2 ;;
      esac
    done
    (( $# )) && [[ "$slot_limit" =~ ^[0-9]+$ ]] || die "$slot_usage" 2
    slot "$slot_wait" "$slot_limit" "$slot_who" "$@"
  fi
  # --verify PR: one pull request against the tip it would merge into. BASE is feat-cmux-next, HEAD is GitHub's merge of the
  # pull request into it (refs/pull/PR/merge), both arms, one run, every lane; the summary gets the verdict page.
  if [[ "${1:-}" == "--verify" ]]; then
    [[ "${2:-}" =~ ^[0-9]+$ ]] || die "usage: $(basename "$0") --verify PR [--target METRIC] [--who NAME] [--runs N] [--arms A,B] [--head-app APP] [...]" 2
    pr="$2"
    shift 2
    set -- feat-cmux-next "refs/pull/$pr/merge" --verify-pr "$pr" "$@"
  fi
  (( $# >= 2 )) || die "usage: $(basename "$0") BASE HEAD [--runs N] [--arms A,B] [--lanes L] [--only-lanes L] [--harness REF] [--who NAME] [--wait] [--detach] [-- BENCH ARGUMENTS]" 2

  tag_who="" who="${SSH_CLIENT:-local}" wait_for_lock=0 detach=0 small_host_ok=0 passed=() arms="small,large" large_size=1500
  while (( $# )); do
    case "$1" in
      --who) who="$2 (${SSH_CLIENT:-local})"; tag_who="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9' | cut -c1-8)"; shift 2 ;;
      --wait) wait_for_lock=1; shift ;;
      --detach) detach=1; shift ;;
      --allow-small-host) small_host_ok=1; shift ;;
      --) passed+=("$@"); break ;;
      *) passed+=("$1"); shift ;;
    esac
  done
  for (( n = 0; n < ${#passed[@]}; n++ )); do
    case "${passed[n]}" in
      --arms) arms="${passed[n+1]:-}" ;;
      --arms=*) arms="${passed[n]#--arms=}" ;;
      --large-workspaces) large_size="${passed[n+1]:-1500}" ;;
      --large-workspaces=*) large_size="${passed[n]#--large-workspaces=}" ;;
      --base-env|--head-env) env_pair "${passed[n+1]:-}" || die "${passed[n]} ${passed[n+1]:-}: wanted NAME=VALUE (one switch of the app, with its value for this side)" 2 ;;
      --) break ;;
    esac
  done
  console="$(console_user)"
  [[ "$console" == "$(id -un)" ]] || die "refused: the console user of $(hostname -s) is $console, not $(id -un): an app started from this account gets no window here. Use a Mac whose screen is logged in as $(id -un)" 69
  memory_gib=$(( $(sysctl -n hw.memsize) / 1073741824 ))
  if (( memory_gib < 32 && ! small_host_ok )); then
    if [[ ",$arms," == *,huge,* ]] || { [[ ",$arms," == *,large,* ]] && (( large_size > 500 )); }; then
      die "refused: $(hostname -s) has $memory_gib GiB of memory; the $large_size-workspace arm and the huge arm need a Mac with 32 GiB or more (here: --arms small, or --large-workspaces 500 or fewer; --allow-small-host to measure it anyway)" 64
    fi
  fi
  launchctl print "$DOMAIN" >/dev/null 2>&1 || die "$(id -un) has no console session on this Mac ($DOMAIN): log it in on the screen (auto-login or Screen Sharing)" 69
  mkdir -p "$ROOT/runs"
  take_lock "$wait_for_lock" "$who" "${passed[@]}"
  launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true  # a dead run's label, if one was left
  id="$(date -u +%Y%m%dT%H%M%SZ)-$$"
  run="$ROOT/runs/$id"
  mkdir -p "$run"
  printf '%s, since %s, run %s: %s\n' "$who" "$(date -u +%Y-%m-%dT%H:%MZ)" "$id" "${passed[*]}" | tee "$run/owner" > "$ROOT/lock/owner"
  printf '%s\n' "$run" > "$ROOT/lock/run"
  cp "$0" "$run/runner.sh"
  {
    printf '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
    printf '<plist version="1.0"><dict>\n<key>Label</key><string>%s</string>\n<key>ProgramArguments</key><array>\n' "$LABEL"
    # A login zsh, for the account's PATH (cargo, the toolchain store, Homebrew), then this script as the job.
    printf '<string>/bin/zsh</string><string>-lc</string><string>exec /bin/bash "$0" --job "$@"</string>\n'
    for arg in "$run/runner.sh" "$run" "${passed[@]:0:2}" --tag-who "${tag_who:-run}" "${passed[@]:2}"; do
      printf '<string>%s</string>\n' "$(xml "$arg")"
    done
    printf '</array>\n<key>ProcessType</key><string>Interactive</string>\n<key>RunAtLoad</key><true/>\n'
    printf '<key>StandardOutPath</key><string>%s/run.log</string>\n<key>StandardErrorPath</key><string>%s/run.log</string>\n' "$run" "$run"
    # The job gets the caller's LARGE_SESSION_* settings (launchd gives it no environment of the caller's).
    printf '<key>EnvironmentVariables</key><dict><key>LARGE_SESSION_ROOT</key><string>%s</string>\n' "$(xml "$ROOT")"
    for name in $(compgen -A variable LARGE_SESSION_ || true); do
      if [[ "$name" == LARGE_SESSION_ROOT || "$name" == LARGE_SESSION_LIB ]]; then continue; fi
      printf '<key>%s</key><string>%s</string>\n' "$name" "$(xml "${!name}")"
    done
    printf '</dict>\n</dict></plist>\n'
  } > "$run/job.plist"
  if ! launchctl bootstrap "$DOMAIN" "$run/job.plist"; then
    rm -rf "$ROOT/lock"
    die "launchd did not take the job (another run started in the same second? --status says)" 75
  fi
  say "started run $id as $LABEL in the console session; log $run/run.log"
  if (( detach )); then
    say "detached: --attach follows it, --status says when it is done"
    exit 0
  fi
  follow "$run"
}
front "$@"
