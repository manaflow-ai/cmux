#!/usr/bin/env bash
# Hydrates Zig's package cache for a Ghostty source (default ghostty-next)
# before cargo builds libghostty-vt, so a transient network failure is retried
# here instead of failing the build (cmux-tui-artifacts run 37401272899: the
# package host did not resolve, UnknownHostName). Zig verifies every package
# against the hash in its build.zig.zon, so a retry cannot accept other bytes.
#
# An attempt that stops making progress is stopped. A stalled download hung
# `zig build --fetch=all` for 58 minutes (cmux-tui publisher run 40630560459),
# past the job's timeout, while a healthy fetch on a slow runner takes up to
# 20 minutes (the same run's attempt 3), so the deadline is on progress: an
# attempt whose download (zig-pkg/ and the global cache's p/ and tmp/) has not
# grown, and whose processes used no CPU, for CMUX_ZIG_FETCH_STALL_TIMEOUT is stopped, as is one that runs past
# CMUX_ZIG_FETCH_ATTEMPT_TIMEOUT (a backstop well above the slowest healthy
# fetch). A stopped attempt's whole process group is killed, and so is anything
# zig leaves running when it exits or when this script is cancelled.
#
# Zig stages an unpack (zig-pkg/.tmp-* on 0.16) and moves a package into place
# only after its hash checks. But it keeps a copy of each download in
# <global cache>/p/<hash>.tar.gz and unpacks from it without checking it: one
# cut short (a cache restored or copied in part) makes every later fetch fail
# with "unable to unpack tarball to temporary directory: ReadFailed". After a
# failed attempt, the staging dirs of this checkout and every archive in p/ that
# fails its integrity check are removed before the retry; a whole archive,
# whoever wrote it, stays. Zig writes p/ archives atomically (a temp file in p/
# renamed into place, src/Package/Fetch.zig), so another job's archive is never
# partial under its final name, and a temp file has no archive suffix and stays.
#
# A second stall in a row sets the whole p/ aside (to p.set-aside/, one copy,
# replaced each time) and the next attempt seeds every package from the mirror
# again. Every attempt on fsr runners from 2026-11-24 16:19Z stalled with no output
# on a restored p/ (38 of 38 already here, jobs 138593249107, 138711282886),
# while a fresh seed on the same runners fetched in 2 minutes (job 138749208890)
# and the same restored key fetched in seconds on other runners (cmux#54715). A
# stalled attempt also prints what its processes were waiting on, first.
#
# usage: fetch-ghostty-zig-packages.sh [ghostty source dir]
# CMUX_ZIG_FETCH_ATTEMPTS (default 4), CMUX_ZIG_FETCH_STALL_TIMEOUT (seconds
# without progress, default 180), CMUX_ZIG_FETCH_ATTEMPT_TIMEOUT (seconds an
# attempt may run, default 1800), CMUX_ZIG_FETCH_RETRY_DELAY (seconds, default
# 20, multiplied by the attempt number: 20, 40 and 60 s, so the retries span 2
# minutes of a package-host outage; 3 attempts 20 and 40 s apart all got the
# same 504 on 2026-11-08) and CMUX_ZIG_FETCH_SAMPLE (seconds
# between progress checks, default 5) bound the retries. CMUX_ZIG_SEED=0 skips
# the curl pre-download (scripts/ci/seed-zig-package-archives.sh).
#
# The seed puts every package of the source from our mirror
# (scripts/ci/zig-packages.lock) into Zig's cache first. With
# CMUX_ZIG_MIRROR_ONLY=1 (the default when CI=true; 0 turns it off) Zig then
# runs with no route to any other host (a proxy that refuses), so a package
# missing from the mirror fails here, named, instead of being fetched from a
# third-party host: codeberg.org's outage on 2026-11-11 failed every cold build.
set -euo pipefail
source_dir="${1:-ghostty-next}"
attempts="${CMUX_ZIG_FETCH_ATTEMPTS:-4}"
stall_timeout="${CMUX_ZIG_FETCH_STALL_TIMEOUT:-180}"
attempt_timeout="${CMUX_ZIG_FETCH_ATTEMPT_TIMEOUT:-1800}"
delay="${CMUX_ZIG_FETCH_RETRY_DELAY:-20}"
sample="${CMUX_ZIG_FETCH_SAMPLE:-5}"
for value in "$attempts" "$stall_timeout" "$attempt_timeout" "$sample"; do
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || {
    echo "error: CMUX_ZIG_FETCH_ATTEMPTS, _STALL_TIMEOUT, _ATTEMPT_TIMEOUT and _SAMPLE must be positive whole numbers" >&2; exit 2; }
done
[[ "$delay" =~ ^[0-9]+$ ]] || { echo "error: CMUX_ZIG_FETCH_RETRY_DELAY must be a whole number" >&2; exit 2; }
[[ -f "$source_dir/build.zig.zon" ]] || { echo "error: $source_dir/build.zig.zon not found" >&2; exit 2; }
zig_bin="${CMUX_ZIG:-zig}"
script_dir="$(cd "$(dirname "$0")" && pwd)"
mirror_only="${CMUX_ZIG_MIRROR_ONLY:-}"
[[ -n "$mirror_only" ]] || { [[ "${CI:-}" == true ]] && mirror_only=1 || mirror_only=0; }
export CMUX_ZIG_MIRROR_ONLY="$mirror_only"
# Mirror only: Zig's HTTP client takes these proxies (std.http.Client
# initDefaultProxies), and nothing listens on port 9, so any fetch Zig itself
# makes fails at once. curl in the seed ran before, without them. An inherited
# NO_PROXY/no_proxy (`*`, or a host) would let Zig bypass that proxy, so both go.
zig_env=()
if [[ "$mirror_only" == 1 ]]; then
  zig_env=(-u NO_PROXY -u no_proxy)
  for name in http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY; do zig_env+=("$name=http://127.0.0.1:9"); done
fi
cd "$source_dir"

marker="$(mktemp "${TMPDIR:-/tmp}/zig-fetch-stopped.XXXXXX")"
# The running attempt's process group and watchdog, stopped if this script is.
fetch_pid="" watchdog_pid="" seed_pid=""

# Zig's global cache, where it keeps package archives (p/).
cache="${ZIG_GLOBAL_CACHE_DIR:-}"
if [[ -z "$cache" ]]; then
  # `zig env` prints ZON (0.15 and later: `.global_cache_dir = "..."`) or JSON (older).
  cache="$("$zig_bin" env 2>/dev/null | sed -n 's/.*global_cache_dir"\{0,1\} *[:=] *"\([^"]*\)".*/\1/p' | head -1)" || cache=""
fi
# Zig 0.16 writes a zip package to <cache>/tmp/ and does not make that directory
# ("failed to create temporary zip file: FileNotFound"): when every other package
# came from a restore or the curl seed, nothing else made it.
if [[ -n "$cache" ]]; then mkdir -p "$cache/p" "$cache/tmp"; fi

# A signature of the attempt's progress: it changes while bytes arrive, and while
# the attempt's processes (process group $1) use CPU. With every package already
# here, `zig build --fetch=all` compiles the build runner first and downloads
# nothing: on a slow runner that took over 180 s, so all 4 attempts were stopped
# as stalls while running on CPU (state Rl, writing maker_zcu.o; cmux_next_
# daemon tests job 140353209304, 28 min, 42 of 42 packages seeded). A hung
# download waits in the kernel and its CPU time stands still. `ps -o time` reads
# the same on Linux and macOS; where ps cannot, only the download counts.
progress() {
  local pgid=${1:-} dirs=(zig-pkg)
  [[ -n "$cache" ]] && dirs+=("$cache/p" "$cache/tmp")
  { du -sk "${dirs[@]}" 2>/dev/null || true; find "${dirs[@]}" 2>/dev/null | wc -l || true
    if [[ -n "$pgid" ]]; then ps -A -o pgid=,time= 2>/dev/null | awk -v g="$pgid" '$1 == g { print $2 }' || true; fi
  } | tr -s ' \t\n' ' '
}

# Whether an archive is whole. An unknown kind, or no tool to check it, counts
# as whole: only an archive shown to be cut short or not a tar with entries is
# removed (a gzipped error page passes gzip -t, GNU tar lists it as an empty
# archive, and Zig fails on it every attempt).
archive_ok() {
  case "$1" in
    # Through stdin: GNU tar reads a C:\... path (the Zig cache on a Windows
    # runner) as HOST:FILE, and every archive failed this check there.
    *.tar.gz|*.tgz) local entries; entries="$(tar -tzf - < "$1" 2>/dev/null | wc -l)" && (( entries > 0 )) ;;
    *.tar.xz) ! command -v xz >/dev/null 2>&1 || xz -t "$1" 2>/dev/null ;;
    *.tar.zst) ! command -v zstd >/dev/null 2>&1 || zstd -tq "$1" 2>/dev/null ;;
    *.zip) ! command -v unzip >/dev/null 2>&1 || unzip -tqq "$1" >/dev/null 2>&1 ;;
    *) return 0 ;;
  esac
}

# Whether archive_ok passes a whole .tar.gz written under the cache's own path
# (tmp/, which Zig never takes a package from).
checks_work() {
  local probe="$cache/tmp/.cmux-check-$$.tar.gz" ok=1
  mkdir -p "$cache/tmp" 2>/dev/null || return 1
  if printf 'whole\n' > "$probe.f" && tar -czf - -C "$(dirname "$probe")" "$(basename "$probe").f" > "$probe" 2>/dev/null \
    && archive_ok "$probe"; then ok=0; fi
  rm -f "$probe" "$probe.f"
  return "$ok"
}

# After a failed attempt: this checkout's unfinished unpacks, and any archive in
# p/ that is cut short (one a killed download left, here or in another job).
# The global cache's tmp/ is shared with other jobs on a reused machine, and
# Zig never takes anything there for a package: it is left alone.
clear_scratch() {
  local entry
  for entry in zig-pkg/.tmp-*; do
    if [[ -e "$entry" ]]; then rm -rf "$entry"; fi
  done
  [[ -n "$cache" ]] || return 0
  # Only an archive's own fault removes it: when the check fails on an archive
  # this script just wrote whole, at the cache's own path, the check is broken
  # here (a tool, a path form), and every archive in p/ would go.
  if ! checks_work; then
    echo "warning: the archive check fails on a whole archive under $cache; no archive in p/ is removed" >&2
    return 0
  fi
  for entry in "$cache"/p/*; do
    if [[ -f "$entry" ]] && ! archive_ok "$entry"; then
      echo "removing a cut-short Zig package archive: $entry" >&2
      rm -f "$entry"
    fi
  done
}

# What a stalled attempt's processes are doing, before they are stopped: each
# one's state, the kernel wait it sleeps in, and (Linux) the files it holds, so
# the next stall names its cause in the log. Best effort, bounded, never fails.
describe_group() {
  local pgid=$1 pid
  echo "the stalled attempt's processes (pid, state, wait channel, command):" >&2
  for pid in $(pgrep -g "$pgid" 2>/dev/null | head -20); do
    ps -o pid=,stat=,wchan=,args= -p "$pid" 2>/dev/null | cut -c1-200 >&2 || true
    if [[ -d "/proc/$pid/fd" ]]; then
      find "/proc/$pid/fd" -mindepth 1 -maxdepth 1 -printf '  fd %f -> %l\n' 2>/dev/null | head -20 >&2 || true
    fi
  done
}

# p/ as it came (a restore, or an earlier job) moves aside whole, so the next
# seed downloads every package fresh from the mirror. One copy is kept.
set_aside_cache() {
  [[ -n "$cache" && -d "$cache/p" ]] || return 0
  rm -rf "$cache/p.set-aside"
  if mv "$cache/p" "$cache/p.set-aside" 2>/dev/null; then
    mkdir -p "$cache/p"
    echo "two attempts in a row stalled on this cache's packages: set $cache/p aside to $cache/p.set-aside; the next attempt seeds every package from the mirror" >&2
  else
    echo "warning: could not set $cache/p aside after two stalls" >&2
  fi
}

# Signal the attempt's process group: TERM, up to 5 s to exit, then KILL.
stop_group() {
  local pgid=$1
  kill -0 -- "-$pgid" 2>/dev/null || return 0
  kill -TERM -- "-$pgid" 2>/dev/null || true
  for _ in 1 2 3 4 5; do
    kill -0 -- "-$pgid" 2>/dev/null || return 0
    sleep 1
  done
  kill -KILL -- "-$pgid" 2>/dev/null || true
}

# Cancelled (the job timed out or was cancelled): the fetch runs in a process
# group of its own, which a signal to this script's group does not reach.
on_exit() {
  # The seed stops its own downloads on TERM (its EXIT trap signals their group).
  if [[ -n "$seed_pid" ]]; then kill -TERM "$seed_pid" 2>/dev/null || true; wait "$seed_pid" 2>/dev/null || true; fi
  if [[ -n "$watchdog_pid" ]]; then kill "$watchdog_pid" 2>/dev/null || true; fi
  if [[ -n "$fetch_pid" ]]; then stop_group "$fetch_pid"; fi
  rm -f "$marker"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# One fetch under the deadlines. Returns zig's status, or 124 when a deadline
# stopped a fetch that had not succeeded (the reason is in $marker). A fetch
# that exits 0 succeeded even at a deadline: Zig checked what it moved in.
fetch_once() {
  : > "$marker"
  # Job control gives the background fetch a process group of its own, so a
  # deadline reaches zig and every child it started (bash on Linux and macOS).
  set -m
  env ${zig_env[@]+"${zig_env[@]}"} "$zig_bin" build --fetch=all &
  local pid=$!
  fetch_pid=$pid
  set +m
  (
    start=$SECONDS last_change=$SECONDS next_sample=$SECONDS last=""
    while kill -0 "$pid" 2>/dev/null; do
      now=$SECONDS
      if (( now >= next_sample )); then
        current="$(progress "$pid")"
        if [[ "$current" != "$last" ]]; then last=$current last_change=$now; fi
        next_sample=$((now + sample))
      fi
      if (( now - last_change >= stall_timeout )); then
        echo "made no download or CPU progress for ${stall_timeout}s" > "$marker"
      elif (( now - start >= attempt_timeout )); then
        echo "ran past its ${attempt_timeout}s limit" > "$marker"
      fi
      if [[ -s "$marker" ]]; then
        describe_group "$pid"
        stop_group "$pid"
        exit 0
      fi
      sleep 1
    done
  ) &
  local watchdog=$!
  watchdog_pid=$watchdog
  local status=0
  wait "$pid" || status=$?
  # The watchdog goes as soon as zig is reaped, so it never signals a reused pid.
  kill "$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true
  watchdog_pid=""
  # Anything zig left running in its group (a downloader that outlived it) would
  # hold the step's output open: stop it.
  stop_group "$pid"
  fetch_pid=""
  if (( status != 0 )) && [[ -s "$marker" ]]; then
    return 124
  fi
  return "$status"
}

# Download what curl can first, with retries and a speed floor that
# Zig's own HTTP read lacks; Zig then unpacks those from the cache offline.
# In the background with `wait`: Bash runs a trap only after a foreground command
# ends, so a TERM to this script would otherwise wait for the seed's deadline.
# Before every attempt, not only the first: under mirror only, Zig cannot reach
# an upstream host, so an archive the seed missed fails every later attempt the
# same way. The seed skips what is already in the cache, so a retry downloads
# only what is missing (cmux_next_ daemon tests job 137478621868, 2026-11-23:
# gettext and harfbuzz missed the seed's deadline once, and all 4 attempts
# failed with ConnectionRefused after the Zig package cache was evicted).
seed() {
  [[ -n "$cache" && "${CMUX_ZIG_SEED:-1}" != 0 ]] || return 0
  "$script_dir/seed-zig-package-archives.sh" "$cache" . &
  seed_pid=$!
  wait "$seed_pid" || true
  seed_pid=""
}

ghostty_zig_prism="$script_dir/ghostty_zig_pkgs_prism_cache.py"
if [[ -n "$cache" && -f "$ghostty_zig_prism" ]] && command -v python3 >/dev/null 2>&1; then
  python3 -I "$ghostty_zig_prism" restore --source-dir "$PWD" --zig-cache "$cache" >/dev/null 2>&1 || true
fi

attempt=1 stalls=0
while :; do
  seed
  status=0
  fetch_once || status=$?
  if (( status == 0 )); then
    if [[ -n "$cache" && -f "$ghostty_zig_prism" ]] && command -v python3 >/dev/null 2>&1; then
      python3 -I "$ghostty_zig_prism" store --source-dir "$PWD" --zig-cache "$cache" >/dev/null 2>&1 || true
    fi
    echo "fetched the Zig packages of $source_dir (attempt $attempt)"
    exit 0
  fi
  if (( status == 124 )); then
    why="was stopped: it $(cat "$marker")"
  else
    why="failed (exit $status)"
  fi
  clear_scratch
  if (( status == 124 )); then stalls=$((stalls + 1)); else stalls=0; fi
  if (( stalls == 2 && attempt < attempts )); then set_aside_cache; fi
  if (( attempt >= attempts )); then
    echo "error: could not fetch the Zig packages of $source_dir: attempt $attempt of $attempts $why; giving up" >&2
    if [[ "$mirror_only" == 1 ]]; then
      echo "next: mirror only: a package above is not in scripts/ci/zig-packages.lock's mirror; run scripts/ci/zig_package_mirror.py check, and mirror it (its docstring)" >&2
    fi
    exit 1
  fi
  echo "Zig package fetch attempt $attempt of $attempts $why; retrying in $((delay * attempt))s" >&2
  sleep "$((delay * attempt))"
  attempt=$((attempt + 1))
done
