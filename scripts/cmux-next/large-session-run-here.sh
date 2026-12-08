#!/usr/bin/env bash
# large-session-run-here.sh: the large-session check on this Mac, one commit against another, with no build fleet.
#
#   large-session-run-here.sh BASE HEAD [--runs N] [--arms small,large] [--lanes LIST] [--only-lanes LIST]
#                             [--harness REF] [--who NAME] [--wait] [--detach] [--allow-small-host] [--build-only]
#                             [--loaded-ok] [--tag TAG] [--fixture 1500,15000] [--head-app APP] [--base-app APP]
#                             [--base-from RUN[:SIDE]]
#                             [-- BENCH ARGUMENTS...]
#   large-session-run-here.sh --verify PR [--target METRIC] [--who NAME] [--runs N] [--arms A,B] [--head-app APP] ...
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
# --head-app and --base-app take a built `cmux DEV <tag>.app` for that side instead of building it (a commit this Mac
# cannot build, such as a side branch with no published cmux-tui); HEAD or BASE still names the commit in the report.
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
# It refuses a Mac whose console user is not this account (the app would get no window), and the 1,500-workspace arm
# or the huge arm on a Mac with under 32 GiB of memory (--allow-small-host overrides: it would measure swapping).
#
# Everything lives under ~/large-session (LARGE_SESSION_ROOT): src (one blobless clone), wt/<sha> (a worktree per
# built commit), cache (the built apps, the mock agent's cargo target), runs/<id> (reports, logs). It ends only
# processes it started, by their PIDs, and the tagged bench app (scripts/cmux-next/tag_teardown.py); never a process
# found by a name. Never on a person's Mac: the large arm opens 1,500 workspaces.
set -euo pipefail

ROOT="${LARGE_SESSION_ROOT:-$HOME/large-session}"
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

say() { printf 'large-session-run: %s\n' "$*"; }
die() { printf 'large-session-run: %s\n' "$1" >&2; exit "${2:-1}"; }

# A job launchd holds whose process is alive. One whose process is gone (it was killed before it could clean up) is
# no run: its label is taken away before the next start.
job_running() {
  local printed
  printed="$(launchctl print "$DOMAIN/$LABEL" 2>/dev/null || true)"  # read whole: a pipe into grep -q fails under pipefail
  [[ "$printed" == *"state = running"* ]]
}

holder() {
  if [[ -f "$ROOT/lock/owner" ]]; then cat "$ROOT/lock/owner"; else echo "(no owner file)"; fi
}

status() {
  if job_running; then
    say "RUNNING on $(hostname -s): $(holder)"
    [[ -f "$ROOT/lock/run" ]] && say "log: $(cat "$ROOT/lock/run")/run.log"
    return 0
  fi
  say "idle on $(hostname -s)"
  # shellcheck disable=SC2012 # run ids are timestamps
  ls -1t "$ROOT/runs" 2>/dev/null | head -n 5 | while read -r id; do
    say "  run $id: $(cat "$ROOT/runs/$id/exit" 2>/dev/null || echo unfinished) $(head -c 200 "$ROOT/runs/$id/owner" 2>/dev/null || true)"
  done
  return 1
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
  while [[ ! -f "$run/exit" ]]; do
    if ! job_running && [[ ! -f "$run/exit" ]]; then
      sleep 2  # the job writes `exit` as its last act: one more look before calling it lost
      [[ -f "$run/exit" ]] || { echo "lost: the job ended without an exit code" > "$run/exit"; break; }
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
  ps -axc -o pid=,pcpu=,command= | awk '$2 >= 5 && $3 ~ /^(xcodebuild|swift-frontend|swift-build|swiftc|clang|clang\+\+|rustc|cargo|ld|zig|ibtool|actool|esbuild)$/ { print $1 " " $2 "% " $3 }'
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

# wait_quiet: until no compiler or build runs on this Mac (two looks 10 s apart); exits 75 past QUIET_WAIT.
wait_quiet() {
  local deadline=$((SECONDS + QUIET_WAIT)) seen told=0
  while :; do
    seen="$(heavy_builds)"
    if [[ -z "$seen" ]]; then
      sleep 10
      seen="$(heavy_builds)"
      [[ -z "$seen" ]] && return 0
    fi
    (( told )) || say "not timing yet: a build is running on this Mac ($(printf '%s' "$seen" | head -n 4 | tr '\n' ';'))"
    told=1
    (( SECONDS < deadline )) || die "refused to time: a build was still running after $QUIET_WAIT s ($(printf '%s' "$seen" | head -n 4 | tr '\n' ';'))" 75
    sleep 30
  done
}

# record_host OUT SIDE SHA: adds `run_here` to OUT/report.json: the side, the commit, uptime and builds around the run.
record_host() {
  python3 - "$1" "$2" "$3" <<'PY' || true
import json, os, subprocess, sys
out, side, sha = sys.argv[1:4]
def lines(name):
    try:
        with open(os.path.join(out, name)) as handle:
            return [line.strip() for line in handle if line.strip()]
    except OSError:
        return []
path = os.path.join(out, "report.json")
try:
    with open(path) as handle:
        report = json.load(handle)
except (OSError, ValueError):
    sys.exit(0)
if not isinstance(report, dict):
    sys.exit(0)
names = lambda rows: sorted({row.split()[-1] for row in rows})
report["run_here"] = {
    "side": side, "commit": sha, "host": os.uname().nodename,
    "memory_gib": int(subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True).stdout or 0) >> 30,
    "macos": subprocess.run(["sw_vers", "-productVersion"], capture_output=True, text=True).stdout.strip(),
    "uptime_before": (lines("uptime-before.txt") or [None])[0], "uptime_after": (lines("uptime-after.txt") or [None])[0],
    "builds_before": lines("builds-before.txt"), "builds_after": lines("builds-after.txt"),
    "builds_during": names(lines("builds-during.txt")), "build_samples_during": len(lines("builds-during.txt"))}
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

# resolve REF: the full commit id of a commit or branch of the repository, fetched now.
resolve() {
  git -C "$ROOT/src" fetch -q --no-recurse-submodules origin "$1" 2>/dev/null || return 1
  git -C "$ROOT/src" rev-parse --verify -q 'FETCH_HEAD^{commit}'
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

job() {
  RUN="$1"
  shift
  local base_ref="$1" head_ref="$2"
  shift 2
  local runs=1 harness_ref="" bench_args=() code=0 build_only=0 loaded_ok=0 fixture_sizes="" given_head_app="" given_base_app="" verify_pr="" verify_target="" base_from=""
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
      --arms|--lanes|--only-lanes) bench_args+=("$1" "$2"); shift 2 ;;
      --) shift; bench_args+=("$@"); break ;;
      *) bench_args+=("$1"); shift ;;
    esac
  done
  bench_pid="" app_running="" sampler_pid="" measure_lock_mine=0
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
    if [[ -n "${sampler_pid:-}" ]]; then kill "$sampler_pid" 2>/dev/null || true; fi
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
  # The installed copy follows the default harness's own; a run on another harness (a task's branch, --harness)
  # leaves it alone (such a run put its older runner over the installed one, mini-cmux15 2026-12-07).
  if [[ -z "$harness_ref" ]] && ! cmp -s "$harness/scripts/cmux-next/large-session-run-here.sh" "$ROOT/run-here.sh" 2>/dev/null; then
    cp "$harness/scripts/cmux-next/large-session-run-here.sh" "$ROOT/run-here.sh.new" && chmod +x "$ROOT/run-here.sh.new" \
      && mv "$ROOT/run-here.sh.new" "$ROOT/run-here.sh" && say "installed this harness's runner as $ROOT/run-here.sh"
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

  if (( build_only )); then
    say "built: $head_app$([[ "$base" != "$head" ]] && printf ' and %s' "$base_app")"
    exit 0
  fi
  if [[ -n "$fixture_sizes" ]]; then
    # The saved-session fixtures (scripts/perf-bench/session_fixture.py): built once into the cache (thousands of
    # shells through a headless daemon), then the app launched on each, its memory and launch time read, and quit.
    (( loaded_ok )) || wait_quiet
    take_measure_lock
    local size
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
  local i side app sha out order
  for (( i = 1; i <= runs; i++ )); do
    order=("${sides[@]}")
    # Interleaved: base, head, then head, base, so a drift of the Mac over the hour is not one side's.
    if (( ${#sides[@]} == 2 && i % 2 == 0 )); then order=(head base); fi
    for side in "${order[@]}"; do
      if [[ "$side" == base ]]; then app="$base_app" sha="$base"; else app="$head_app" sha="$head"; fi
      out="$RUN/$side-$i"
      mkdir -p "$out"
      if (( loaded_ok )); then
        say "--loaded-ok: timing beside whatever builds run on this Mac; counts hold, times do not"
      elif [[ -n "$(heavy_builds)" ]]; then
        # A build started under the lock: the lock goes back while this run waits for it.
        release_measure_lock
        wait_quiet
        take_measure_lock
      fi
      uptime > "$out/uptime-before.txt"
      heavy_builds > "$out/builds-before.txt"
      say "measuring $side ${sha:0:12}, run $i of $runs (log $out/bench.log); uptime:$(cat "$out/uptime-before.txt")"
      # Other builds that start while this run is timed are written down every 30 s (the suite's own cargo build of
      # the mock agent is one of them, once per harness).
      ( while :; do sleep 30; heavy_builds; done ) > "$out/builds-during.txt" 2>/dev/null &
      sampler_pid=$!
      app_running="$app"
      ( cd "$harness" && CI_SHARED_CACHE_DIR="$ROOT/cache" exec python3 scripts/cmux-next/split-spring-terminal.py \
          --tag "$(basename "$app" .app | sed 's/^cmux DEV //')" --app "$app" --out "$out" --json "$out/report.json" --suite=large-session \
          --symbols "$(dirname "$app")/symbols" \
          ${bench_args[@]+"${bench_args[@]}"} ) > "$out/bench.log" 2>&1 &
      bench_pid=$!
      # The suite's own lines, as they come, in the run's log.
      tail -n +1 -F "$out/bench.log" 2>/dev/null > >(grep --line-buffered -E '^(large-session|LARGE-SESSION)') &
      local follow_pid=$!  # the tail; its grep ends with it
      wait "$bench_pid" || code=$?
      bench_pid=""
      sleep 1
      kill "$follow_pid" 2>/dev/null || true
      wait "$follow_pid" 2>/dev/null || true
      python3 "$harness/scripts/cmux-next/tag_teardown.py" "$app" >/dev/null 2>&1 || true
      app_running=""
      kill "$sampler_pid" 2>/dev/null || true
      wait "$sampler_pid" 2>/dev/null || true
      sampler_pid=""
      uptime > "$out/uptime-after.txt"
      heavy_builds > "$out/builds-after.txt"
      record_host "$out" "$side" "$sha"
      [[ -f "$out/report.json" ]] || say "NO REPORT from $side run $i (exit $code): the last lines of $out/bench.log: $(tail -n 5 "$out/bench.log" | tr '\n' ' ' | cut -c1-600)"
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
  say "reports: $(hostname -s):$RUN (summary.html, summary.json, <side>-<n>/report.json)"
  printf 'LARGE-SESSION-RUN {"host": "%s", "run": "%s", "summary": "%s/summary.json", "html": "%s/summary.html", "base": "%s", "head": "%s", "harness": "%s", "exit": %d}\n' \
    "$(hostname -s)" "$RUN" "$RUN" "$RUN" "$base" "$head" "$harness_sha" "$code"
  exit "$code"
}

# ---------------------------------------------------------------- the command (an ssh shell)

if [[ "${1:-}" == "--job" ]]; then
  shift
  job "$@"
fi
case "${1:-}" in
  ""|-h|--help) sed -n '2,64p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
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
  esac
done
console="$(stat -f %Su /dev/console 2>/dev/null || echo '?')"
[[ "$console" == "$(id -un)" ]] || die "refused: the console user of $(hostname -s) is $console, not $(id -un): an app started from this account gets no window here. Use a Mac whose screen is logged in as $(id -un)" 69
memory_gib=$(( $(sysctl -n hw.memsize) / 1073741824 ))
if (( memory_gib < 32 && ! small_host_ok )); then
  if [[ ",$arms," == *,huge,* ]] || { [[ ",$arms," == *,large,* ]] && (( large_size > 500 )); }; then
    die "refused: $(hostname -s) has $memory_gib GiB of memory; the $large_size-workspace arm and the huge arm need a Mac with 32 GiB or more (here: --arms small, or --large-workspaces 500 or fewer; --allow-small-host to measure it anyway)" 64
  fi
fi
launchctl print "$DOMAIN" >/dev/null 2>&1 || die "$(id -un) has no console session on this Mac ($DOMAIN): log it in on the screen (auto-login or Screen Sharing)" 69
mkdir -p "$ROOT/runs"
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
while :; do
  if mkdir "$ROOT/lock" 2>/dev/null; then
    echo "$$" > "$ROOT/lock/pid"
    break
  fi
  if ! lock_held; then
    rm -rf "$ROOT/lock"  # left by a run that was killed: nobody holds it
    continue
  fi
  if (( ! wait_for_lock )); then
    say "BUSY on $(hostname -s): $(holder)"
    say "one run at a time: wait for it (--wait), follow it (--attach), or take another Mac"
    exit 75
  fi
  say "waiting for: $(holder)"
  sleep 60  # the other run's end is the only thing waited for
done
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
    printf '<string>%s</string>\n' "$(printf '%s' "$arg" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')"
  done
  printf '</array>\n<key>ProcessType</key><string>Interactive</string>\n<key>RunAtLoad</key><true/>\n'
  printf '<key>StandardOutPath</key><string>%s/run.log</string>\n<key>StandardErrorPath</key><string>%s/run.log</string>\n' "$run" "$run"
  printf '<key>EnvironmentVariables</key><dict><key>LARGE_SESSION_ROOT</key><string>%s</string></dict>\n</dict></plist>\n' "$ROOT"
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
