#!/usr/bin/env bash
# large-session-run-here.sh: the large-session check on this Mac, one commit against another, with no build fleet.
#
#   large-session-run-here.sh BASE HEAD [--runs N] [--arms small,large] [--lanes LIST] [--only-lanes LIST]
#                             [--harness REF] [--who NAME] [--wait] [--detach] [-- BENCH ARGUMENTS...]
#   large-session-run-here.sh --status | --attach | --stop
#
# BASE and HEAD are commits or branches of manaflow-ai/cmux (the same one twice: that commit alone, N times, for a
# repro or a noise measurement). For each side it builds the app in the bench configuration (Release optimization, the
# debug.* verbs kept; scripts/measure/split-spring.sh --build-only, cached by the app's sources, so two commits that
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
# One run at a time on one Mac: the job's label is the lock, and ~/large-session/lock says who holds it. A second
# call prints the holder and exits 75 (--wait: waits for it instead).
#
# Everything lives under ~/large-session (LARGE_SESSION_ROOT): src (one blobless clone), wt/<sha> (a worktree per
# built commit), cache (the built apps, the mock agent's cargo target), runs/<id> (reports, logs). It ends only
# processes it started, by their PIDs, and the tagged bench app (scripts/cmux-next/tag_teardown.py); never a process
# found by a name. Never on a person's Mac: the large arm opens 1,500 workspaces.
set -euo pipefail

ROOT="${LARGE_SESSION_ROOT:-$HOME/large-session}"
REPO_URL="${LARGE_SESSION_REPO:-https://github.com/manaflow-ai/cmux.git}"
LABEL="ai.manaflow.large-session.run"
TAG="split-spring"
UID_NOW="$(id -u)"
DOMAIN="gui/$UID_NOW"
SUITE="scripts/cmux-next/large-session-bench.py"
# Tried in order for --harness when none is given: the first that fetches and holds the suite.
HARNESS_REFS="${LARGE_SESSION_HARNESS:-feat-cmux-next-large-session-stress feat-cmux-next}"
MIN_FREE_GIB="${LARGE_SESSION_MIN_FREE_GIB:-12}"

say() { printf 'large-session-run: %s\n' "$*"; }
die() { printf 'large-session-run: %s\n' "$*" >&2; exit "${2:-1}"; }

# A job launchd holds whose process is alive. One whose process is gone (it was killed before it could clean up) is
# no run: its label is taken away before the next start.
job_running() { launchctl print "$DOMAIN/$LABEL" 2>/dev/null | grep -q 'state = running'; }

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
  git -C "$ROOT/src" fetch -q origin "$1" 2>/dev/null || return 1
  git -C "$ROOT/src" rev-parse --verify -q 'FETCH_HEAD^{commit}'
}

# app_key WORKTREE: split-spring.sh's cache key of the app built there in the bench configuration (the app's sources:
# every path but scripts/cmux-next and scripts/measure). Kept equal to that script's `key=` line.
app_key() {
  ( cd "$1" && printf '%s-bench\n' "$( { git ls-tree HEAD | grep -v $'\tscripts$'; git ls-tree HEAD:scripts | grep -v -E $'\t(cmux-next|measure)$'; } | git hash-object --stdin)" )
}

# build SHA: builds (or finds) the bench app of the commit; prints its path as the last line.
build() {
  local sha="$1" tree key app free log="$RUN/build-$1.log"
  tree="$(worktree "$sha")"
  key="$(app_key "$tree")"
  app="$ROOT/cache/split-spring-apps/$key/cmux DEV $TAG.app"
  if [[ -f "$ROOT/cache/split-spring-apps/$key/ok" && -d "$app" ]]; then
    touch "$ROOT/cache/split-spring-apps/$key/pin"
    say "build ${sha:0:12}: cached (key $key)" >&2
    printf '%s\n' "$app"
    return 0
  fi
  free="$(df -Pk "$ROOT" | awk 'NR==2 { print int($4 / 1048576) }')"
  (( free >= MIN_FREE_GIB )) || { say "build ${sha:0:12}: only $free GiB free under $ROOT (needs $MIN_FREE_GIB): remove old folders of $ROOT/wt and $ROOT/cache/split-spring-apps" >&2; return 1; }
  say "build ${sha:0:12}: building the bench app (log $log)" >&2
  # --build-only keeps the app in the cache and pins it for 13 h; the free-space floor is this script's, not the fleet's.
  if ! ( cd "$tree" && CI_SHARED_CACHE_DIR="$ROOT/cache" SPLIT_SPRING_CACHE_MIN_FREE_GIB=0 BUILD_HEARTBEAT_EVERY=300 \
         ./scripts/measure/split-spring.sh --build-only --config=bench ) > "$log" 2>&1; then
    say "build ${sha:0:12}: FAILED; the last lines of $log:" >&2
    tail -n 40 "$log" >&2
    return 1
  fi
  [[ -d "$app" ]] || { say "build ${sha:0:12}: split-spring.sh left no app at $app (its cache key changed?)" >&2; return 1; }
  say "build ${sha:0:12}: built ($(grep -o '"seconds": [0-9]*' "$log" | tail -n 1 || true))" >&2
  printf '%s\n' "$app"
}

job() {
  RUN="$1"
  shift
  local base_ref="$1" head_ref="$2"
  shift 2
  local runs=1 harness_ref="" bench_args=() code=0
  while (( $# )); do
    case "$1" in
      --runs) runs="$2"; shift 2 ;;
      --harness) harness_ref="$2"; shift 2 ;;
      --arms|--lanes|--only-lanes) bench_args+=("$1" "$2"); shift 2 ;;
      --) shift; bench_args+=("$@"); break ;;
      *) bench_args+=("$1"); shift ;;
    esac
  done
  bench_pid="" app_running=""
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
    echo "$code" > "$RUN/exit"
    rm -rf "$ROOT/lock"
    launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true  # the job's own label: launchd forgets it
  }
  trap finish EXIT
  trap 'say "stopped by a signal"; exit 143' TERM INT HUP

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
  # The installed copy follows the harness's own.
  if ! cmp -s "$harness/scripts/cmux-next/large-session-run-here.sh" "$ROOT/run-here.sh" 2>/dev/null; then
    cp "$harness/scripts/cmux-next/large-session-run-here.sh" "$ROOT/run-here.sh.new" && chmod +x "$ROOT/run-here.sh.new" \
      && mv "$ROOT/run-here.sh.new" "$ROOT/run-here.sh" && say "installed this harness's runner as $ROOT/run-here.sh"
  fi

  local base_app head_app sides=(head)
  head_app="$(build "$head" | tail -n 1)" || exit 70
  base_app="$head_app"
  if [[ "$base" != "$head" ]]; then
    base_app="$(build "$base" | tail -n 1)" || exit 70
    sides=(base head)
  fi

  local i side app sha out order
  for (( i = 1; i <= runs; i++ )); do
    order=("${sides[@]}")
    # Interleaved: base, head, then head, base, so a drift of the Mac over the hour is not one side's.
    if (( ${#sides[@]} == 2 && i % 2 == 0 )); then order=(head base); fi
    for side in "${order[@]}"; do
      if [[ "$side" == base ]]; then app="$base_app" sha="$base"; else app="$head_app" sha="$head"; fi
      out="$RUN/$side-$i"
      mkdir -p "$out"
      say "measuring $side ${sha:0:12}, run $i of $runs (log $out/bench.log)"
      app_running="$app"
      ( cd "$harness" && CI_SHARED_CACHE_DIR="$ROOT/cache" exec python3 scripts/cmux-next/split-spring-terminal.py \
          --tag "$TAG" --app "$app" --out "$out" --json "$out/report.json" --suite=large-session \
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
      [[ -f "$out/report.json" ]] || say "NO REPORT from $side run $i (exit $code): the last lines of $out/bench.log: $(tail -n 5 "$out/bench.log" | tr '\n' ' ' | cut -c1-600)"
    done
  done
  python3 "$harness/scripts/cmux-next/large_session_summary.py" --run "$RUN" --base "$base" --head "$head" \
    --harness "$harness_sha" --host "$(hostname -s)" || code=$?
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
  ""|-h|--help) sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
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
(( $# >= 2 )) || die "usage: $(basename "$0") BASE HEAD [--runs N] [--arms A,B] [--lanes L] [--only-lanes L] [--harness REF] [--who NAME] [--wait] [--detach] [-- BENCH ARGUMENTS]" 2

who="${SSH_CLIENT:-local}" wait_for_lock=0 detach=0 passed=()
while (( $# )); do
  case "$1" in
    --who) who="$2 (${SSH_CLIENT:-local})"; shift 2 ;;
    --wait) wait_for_lock=1; shift ;;
    --detach) detach=1; shift ;;
    --) passed+=("$@"); break ;;
    *) passed+=("$1"); shift ;;
  esac
done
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
  for arg in "$run/runner.sh" "$run" "${passed[@]}"; do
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
