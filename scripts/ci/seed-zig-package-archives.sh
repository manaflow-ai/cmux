#!/usr/bin/env bash
# Pre-downloads the hashed packages a Zig source's build.zig.zon files name,
# with curl, into Zig's global cache as p/<hash>.tar.gz, so `zig build
# --fetch=all` unpacks them with no network.
#
# First, from our CI cache or its release mirror: every package scripts/ci/zig-packages.lock tags with
# the source's name (ghostty-next, ghostty, or CMUX_ZIG_LOCK_TAG), transitive
# ones included, each checked against the sha256 the lock pins. No build
# fetches from a third-party host (scripts/ci/zig_package_mirror.py). With
# CMUX_ZIG_MIRROR_ONLY=1 (the default when CI=true; 0 turns it off) the seed
# stops there, and Zig, given no route out by its caller, fails by name on a
# package the mirror lacks. Otherwise the upstream rounds below fill the rest.
# Zig's own HTTP read has no retry,
# resume or speed floor: a mid-stream "ReadFailed" from deps.files.ghostty.org
# failed every attempt of a job (cmux-tui publisher run 40651931144, freetype).
# Zig 0.16 unpacks a cached p/<hash>.tar.gz before it fetches the URL and checks
# the package hash of what it unpacked, so a seeded archive cannot bring in
# other bytes than the build.zig.zon pins. A .tar.xz or .tar.zst download is
# re-compressed to gzip, the one format Zig reads from p/.
#
# Best effort: a package that cannot be seeded is left for Zig to fetch, and
# this script exits 0. Mirror only, Zig cannot fetch it: each locked package
# still missing is named in an ::error:: line, with why (the seed deadline cut
# its download, or every mirror download failed), and the script exits 3.
# Callers keep going (Zig then names the same packages); the gap is no longer
# only a count.
#
# Packages a package names: after each round, the build.zig.zon of every package
# seeded or already here (its archive in p/, or its zig-pkg/<hash>/) is read the
# same way, and what it names is seeded in the next round (at most
# CMUX_ZIG_SEED_DEPTH rounds, default 4). Zig's own fetch of a git+ dependency
# has no retry or mirror: translate_c's git+https://codeberg.org/ziglang/arocc
# failed every attempt while codeberg's git server was down (cmux#41132, run
# 43001525569, "unable to discover remote git server capabilities"). A
# git+https://HOST/PATH#COMMIT is seeded as HOST/PATH/archive/COMMIT.tar.gz (the
# archive URL GitHub, Codeberg and other Forgejo or Gitea hosts serve), then from
# each mirror below in order. Zig checks the package hash of what it unpacks, so
# a mirror cannot bring in other bytes than the pinned commit's tree.
#
# usage: seed-zig-package-archives.sh CACHE_DIR [SOURCE_DIR]
# CMUX_ZIG_SEED_MIRRORS: more "FROM=TO" URL prefix rewrites, space-separated,
# tried after ZIG_SEED_MIRRORS's (a test serves its own).
# CMUX_ZIG_SEED_PARALLEL (default 16) downloads run at once, and the whole seed
# stops after CMUX_ZIG_SEED_TIMEOUT seconds (default 300, or 900 mirror only),
# leaving the rest to Zig.
# A single archive uses CMUX_ZIG_SEED_RETRY_MAX_TIME (300),
# CMUX_ZIG_SEED_CONNECT_TIMEOUT (30), CMUX_ZIG_SEED_SPEED_LIMIT (1024 bytes/s),
# CMUX_ZIG_SEED_SPEED_TIME (60 seconds), and CMUX_ZIG_SEED_MAX_TIME (600 seconds).
# Mirror only, the seed is the only route a package has, so a deadline that cuts
# a download that is still arriving fails the build for certain. Nightly-next job
# 154323677595 (2026-12-17): on a site Mac behind the shared uplink the cache
# read of the 145 MB whole-lock archive used its 150 s half of the 300 s, the 13
# release downloads got the other 150 s, 9 were cut mid-download, and Zig failed
# on those 9 with ConnectionRefused; job 154364548177 an hour later the same way
# (the cache read's 150 s ran out, 1 of 2 release downloads cut). The release
# and the cache held every package both times. Zig's own download budget there
# is 1800 s (ZIG_DOWNLOAD_BUDGET_SECONDS).
set -euo pipefail

# The sha256 of a file, read through stdin: given a file name with a backslash (the
# Zig cache on a Windows runner, C:\Users\...), sha256sum and shasum put a "\" before
# the hash, and every mirror copy failed its check (cmux-tui job 130915587979).
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum < "$1" | cut -d' ' -f1
  else shasum -a 256 < "$1" | cut -d' ' -f1; fi
}

# Preserve occupied non-regular paths and existing nonempty archives. Only a
# zero-byte regular archive is newly treated as missing; replacement still
# goes through the normal verified temporary download and atomic rename.
archive_present() {
  [[ -e "$1" && ( ! -f "$1" || -L "$1" || -s "$1" ) ]]
}

if [[ "${1:-}" == --one ]]; then
  # One package: --one CACHE HASH URL. Written under a name with no archive
  # suffix, checked, then renamed into place, so a cut-short download never
  # takes the final name.
  # URLS is one URL or several joined by |, tried in order (a mirror after its origin).
  # SHA256, when given (a copy from our mirror), must match the downloaded bytes.
  cache="$2" hash="$3" urls="$4" want="${5:-}"
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  final="$cache/p/$hash.tar.gz"
  archive_present "$final" && exit 0
  part="$cache/p/.seed-$hash-$$"
  trap 'rm -f "$part" "$part.raw"' EXIT
  trap 'exit 143' TERM
  # GitHub release assets can spend tens of seconds below 50 KiB/s while still
  # making progress. Keep a low-speed abort for a dead connection, but let a
  # large archive use the seed's outer deadline instead of rejecting it early.
  seed_retry_max_time="${CMUX_ZIG_SEED_RETRY_MAX_TIME:-300}"
  seed_connect_timeout="${CMUX_ZIG_SEED_CONNECT_TIMEOUT:-30}"
  seed_speed_limit="${CMUX_ZIG_SEED_SPEED_LIMIT:-1024}"
  seed_speed_time="${CMUX_ZIG_SEED_SPEED_TIME:-60}"
  seed_max_time="${CMUX_ZIG_SEED_MAX_TIME:-600}"
  for value in "$seed_retry_max_time" "$seed_connect_timeout" "$seed_speed_limit" "$seed_speed_time" "$seed_max_time"; do
    [[ "$value" =~ ^[1-9][0-9]*$ ]] || exit 2
  done
  IFS='|' read -r -a candidates < <(printf '%s\n' "$urls")
  for url in "${candidates[@]}"; do
    rm -f "$part" "$part.raw"
    # --retry-max-time caps a server's Retry-After too (it can ask for an hour).
    # Our mirror is a github.com release: the NIGHTLY Macs get 403 from GitHub on an anonymous
    # download ("Seeded 0 of 40", run 45776501690), so with a token (GH_TOKEN) a release download
    # goes through the API's asset URL with it (github-release-download.sh), else as before.
    "$here/github-release-download.sh" "$url" "$part.raw" --proto '=http,https' \
      --retry 3 --retry-delay 3 --retry-all-errors --retry-max-time "$seed_retry_max_time" \
      --connect-timeout "$seed_connect_timeout" --speed-limit "$seed_speed_limit" \
      --speed-time "$seed_speed_time" --max-time "$seed_max_time" \
      2>/dev/null || { echo "seed: could not download $url" >&2; continue; }
    case "$url" in
      *.tar.gz|*.tgz) mv "$part.raw" "$part" ;;
      *.tar.xz) xz -dc "$part.raw" | gzip -n > "$part" || continue ;;
      *.tar.zst) zstd -dcq "$part.raw" | gzip -n > "$part" || continue ;;
      *) continue ;;
    esac
    # A whole tar with entries, not only whole gzip: a host can answer 200 with a
    # gzipped error page (GNU tar lists a short non-tar as an empty archive, exit 0).
    # Counted, not kept: a listing can be long. pipefail keeps tar's own status.
    # Through stdin: GNU tar reads a C:\... path (the Zig cache on a Windows runner)
    # as HOST:FILE and rejected every download there (cmux-tui job 130512447393).
    entries="$(tar -tzf - < "$part" 2>/dev/null | wc -l)" && (( entries > 0 )) \
      || { echo "seed: $url is not a whole tar archive" >&2; continue; }
    if [[ -n "$want" ]]; then
      got="$(sha256_of "$part")"
      [[ "$got" == "$want" ]] || { echo "seed: $url has sha256 $got, the lock pins $want" >&2; continue; }
    fi
    mv -f "$part" "$final"
    exit 0
  done
  exit 1
fi

cache="${1:?usage: seed-zig-package-archives.sh CACHE_DIR [SOURCE_DIR]}"
source_dir="${2:-.}"
lock="${CMUX_ZIG_LOCK:-$(cd "$(dirname "$0")" && pwd)/zig-packages.lock}"
lock_tag="${CMUX_ZIG_LOCK_TAG:-$(basename "$(cd "$source_dir" && pwd)")}"
mirror_only="${CMUX_ZIG_MIRROR_ONLY:-}"
[[ -n "$mirror_only" ]] || { [[ "${CI:-}" == true ]] && mirror_only=1 || mirror_only=0; }
parallel="${CMUX_ZIG_SEED_PARALLEL:-16}"
if [[ "$mirror_only" == 1 ]]; then
  seed_timeout="${CMUX_ZIG_SEED_TIMEOUT:-900}"
  after_deadline="mirror only, so Zig cannot fetch the rest"
else
  seed_timeout="${CMUX_ZIG_SEED_TIMEOUT:-300}"
  after_deadline="Zig fetches the rest"
fi
depth="${CMUX_ZIG_SEED_DEPTH:-4}"
for value in "$parallel" "$seed_timeout" "$depth"; do
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || { echo "error: CMUX_ZIG_SEED_PARALLEL, CMUX_ZIG_SEED_TIMEOUT and CMUX_ZIG_SEED_DEPTH must be positive whole numbers" >&2; exit 2; }
done
command -v curl >/dev/null 2>&1 || { echo "seed: no curl; Zig fetches every package"; exit 0; }
mkdir -p "$cache/p"

# Every `.url = "..."` followed by its `.hash = "..."` in the source's own
# build.zig.zon files, one "hash url" line each. A line that starts with //
# is a comment (a URL's own // is not).

# Every `.url = "..."` followed by its `.hash = "..."` in the build.zig.zon text
# on stdin, one "hash url" line each. A line that starts with // is a comment
# (a URL's own // is not).
zon_pairs() {
  awk '
    # The line with any // comment outside a quoted string removed.
    function code(line,    out, i, c, quoted) {
      out = ""; quoted = 0
      for (i = 1; i <= length(line); i++) {
        c = substr(line, i, 1)
        if (c == "\\" && quoted) { out = out c substr(line, i + 1, 1); i++; continue }
        if (c == "\"") quoted = !quoted
        if (!quoted && c == "/" && substr(line, i + 1, 1) == "/") break
        out = out c
      }
      return out
    }
    # Every .url or .hash value on the line, in order, as "name value" lines.
    {
      line = code($0)
      while (match(line, "\\.(url|hash)[[:space:]]*=[[:space:]]*\"[^\"]*\"")) {
        item = substr(line, RSTART, RLENGTH); line = substr(line, RSTART + RLENGTH)
        name = item; sub(/[[:space:]]*=.*/, "", name); sub(/^\./, "", name)
        value = item; sub(/^[^"]*"/, "", value); sub(/"$/, "", value)
        if (name == "url") u = value
        else if (u != "") { print value, u; u = "" }
      }
      if (line ~ /^[[:space:]]*\}/ || code($0) ~ /^[[:space:]]*\}/) u = ""
    }
  '
}

# Mirrors: "FROM=TO" URL prefixes; a URL starting with FROM is also tried as TO + the rest.
# Only a package whose commit the mirror holds belongs here (Zig checks the hash anyway).
ZIG_SEED_MIRRORS="https://codeberg.org/ziglang/arocc/=https://github.com/Vexu/arocc/"
# The URLs to try for one dependency URL, joined by |, or nothing when curl cannot fetch it.
seed_urls() {
  local url="$1" out="" rule from to
  case "$url" in
    git+http://*|git+https://*)
      # git+https://HOST/PATH[.git][?ref=REF]#COMMIT: the commit's archive. A URL with
      # no commit pins nothing curl can fetch.
      [[ "$url" == *"#"* ]] || return 0
      local repo="${url#git+}" commit="${url##*#}"
      repo="${repo%%#*}"; repo="${repo%%\?*}"; repo="${repo%.git}"
      [[ "$commit" =~ ^[0-9a-f]{7,64}$ ]] || return 0
      url="$repo/archive/$commit.tar.gz" ;;
  esac
  case "$url" in
    http://*.tar.gz|https://*.tar.gz|http://*.tgz|https://*.tgz) ;;
    http://*.tar.xz|https://*.tar.xz) command -v xz >/dev/null 2>&1 || return 0 ;;
    http://*.tar.zst|https://*.tar.zst) command -v zstd >/dev/null 2>&1 || return 0 ;;
    *) return 0 ;;
  esac
  out="$url"
  for rule in $ZIG_SEED_MIRRORS ${CMUX_ZIG_SEED_MIRRORS:-}; do
    from="${rule%%=*}" to="${rule#*=}"
    if [[ -n "$from" && "$rule" == *=* && "$url" == "$from"* ]]; then out="$out|$to${url#"$from"}"; fi
  done
  printf '%s' "$out"
}
# The build.zig.zon of package HASH that is here: zig-pkg/HASH/, else the top of its
# archive in p/ (one folder, as Zig strips it, or none). Nothing when neither is here.
package_manifest() {
  local hash="$1" archive="$cache/p/$1.tar.gz" name
  if [[ -f "$source_dir/zig-pkg/$hash/build.zig.zon" ]]; then cat "$source_dir/zig-pkg/$hash/build.zig.zon"; return 0; fi
  if [[ -f "$cache/p/$hash/build.zig.zon" ]]; then cat "$cache/p/$hash/build.zig.zon"; return 0; fi
  [[ -f "$archive" ]] || return 0
  # Through stdin, as in --one: a C:\... path is HOST:FILE to GNU tar.
  name="$(tar -tzf - < "$archive" 2>/dev/null | grep -E '^(\./)?([^/]+/)?build\.zig\.zon$' | head -n 1 || true)"
  [[ -n "$name" ]] && tar -xzOf - "$name" < "$archive" 2>/dev/null || true
}

# Only the upstream fallback consumes these pairs. Mirror-only CI uses the
# pinned lock below, and Zig still verifies the fetched packages.
if [[ "$mirror_only" != 1 ]]; then
  pairs="$(find "$source_dir" -name build.zig.zon -not -path '*/zig-pkg/*' -not -path '*/.zig-cache/*' -print \
    | while IFS= read -r zon; do zon_pairs < "$zon"; done | sort -u)"
fi

# Of the "hash url" PAIRS on stdin: the ones not here and fetchable become TODO
# ("hash urls" lines); total and present count them all.
plan_round() {
  local hash url urls
  todo=""
  while read -r hash url; do
    [[ -n "$hash" ]] || continue
    total=$((total + 1))
    if { [[ -e "$source_dir/zig-pkg/$hash" || -e "$cache/p/$hash" ]] || archive_present "$cache/p/$hash.tar.gz"; }; then
      present=$((present + 1)); continue
    fi
    urls="$(seed_urls "$url")"
    [[ -z "$urls" ]] || todo="$todo$hash $urls"$'\n'
  done
  return 0
}

pool="" watchdog="" list=""
# Cancelled (the fetch, or the job, was stopped): stop the downloads too. They
# run in a process group of their own that a signal to ours does not reach.
# xargs can exit before a worker it was stopping has run its EXIT trap, and a
# KILLed worker runs none: wait (bounded) for the group to go, then remove the
# partial downloads of workers that are gone. A live writer's file stays (another
# seed on a reused machine).
drain_pool() {
  local _ part pid
  for _ in 1 2 3 4 5; do kill -0 -- "-$1" 2>/dev/null || break; sleep 1; done
  kill -KILL -- "-$1" 2>/dev/null || true
  # A KILLed worker can still show for a moment (not yet reaped): give it 2 s.
  for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 -- "-$1" 2>/dev/null || break; sleep 0.2; done
  for part in "$cache"/p/.seed-*; do
    [[ -e "$part" ]] || continue
    pid="${part%.raw}"; pid="${pid##*-}"
    if [[ "$pid" =~ ^[0-9]+$ ]] && ! kill -0 "$pid" 2>/dev/null; then rm -f "$part"; fi
  done
}
stop_seed() {
  if [[ -n "$watchdog" ]]; then kill "$watchdog" 2>/dev/null || true; fi
  if [[ -n "$pool" ]]; then
    kill -TERM -- "-$pool" 2>/dev/null || true
    drain_pool "$pool"
  fi
  if [[ -n "$list" ]]; then rm -f "$list"; fi
}
trap stop_seed EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
# Downloads TODO, deadlined at DEADLINE (SECONDS), in a process group of its own.
run_round() {
  local list_left=$((deadline - SECONDS))
  (( list_left > 0 )) || { echo "seed: stopped after ${seed_timeout}s; $after_deadline" >&2; return 0; }
  # In a process group of its own, so the deadline stops every download.
  set -m
  list="$(mktemp "${TMPDIR:-/tmp}/zig-seed.XXXXXX")"
  printf '%s' "$todo" > "$list"
  # One process (not a pipeline), so its pid is the group's id.
  # One package per line: -L 1 keeps a mirror copy's sha256 with its package.
  xargs -L 1 -P "$parallel" "$0" --one "$cache" < "$list" &
  pool=$!
  set +m
  ( while kill -0 "$pool" 2>/dev/null; do
      if (( SECONDS >= deadline )); then
        # The message runs in a subshell that ignores SIGPIPE, and `|| true`: an echo to a stderr nobody reads
        # any more would otherwise end this watchdog (SIGPIPE, or set -e on the failed write) before its kills
        # (cmux#41832 review F1; tests/test_guard_logs_survive_closed_pipe.py).
        ( trap '' PIPE; echo "seed: stopped after ${seed_timeout}s; $after_deadline" >&2 ) || true
        kill -TERM -- "-$pool" 2>/dev/null; sleep 2; kill -KILL -- "-$pool" 2>/dev/null; exit 0
      fi
      sleep 1
    done ) &
  watchdog=$!
  wait "$pool" 2>/dev/null || true
  kill "$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true
  watchdog=""
  drain_pool "$pool"
  pool=""
  rm -f "$list"; list=""
}

deadline=$((SECONDS + seed_timeout))

# Our mirror's lock describes the packages tagged with this source. Try our
# shared cache before GitHub, then ask the release mirror only for leftovers.
todo="" mirror_wanted=0 mirror_total=0 mirror_seeded=0
if [[ -f "$lock" ]]; then
  mirror="$(awk '$1 == "mirror" { print $2; exit }' "$lock")"
  while read -r hash sha tags _upstream _deps; do
    # A line that starts with # is a comment (a git+ URL's #commit is not).
    [[ -n "$hash" && "$hash" != mirror && "$hash" != \#* ]] || continue
    [[ ",$tags," == *",$lock_tag,"* ]] || continue
    mirror_total=$((mirror_total + 1))
    { [[ -e "$source_dir/zig-pkg/$hash" || -e "$cache/p/$hash" ]] || archive_present "$cache/p/$hash.tar.gz"; } && continue
    todo="$todo$hash $mirror$hash.tar.gz $sha"$'\n'
    mirror_wanted=$((mirror_wanted + 1))
  done < "$lock"
fi
mirror_todo="$todo"
# Bound the speculative cache read to half the remaining fetch budget, so a
# stalled cache cannot consume the entire mirror fallback's download window.
r2_budget=$(((deadline - SECONDS) / 2))
configured_budget="${CI_CACHE_R2_RESTORE_FETCH_TIMEOUT_SECONDS:-}"
if [[ "$configured_budget" =~ ^[1-9][0-9]{0,8}$ ]] && ((configured_budget < r2_budget)); then
  r2_budget=$configured_budget
fi
if ((mirror_wanted > 0 && r2_budget > 0)); then
  requested_hashes="$(awk 'NF {print $1}' < <(printf '%s\n' "$mirror_todo"))"
  CMUX_ZIG_LOCK="$lock" ZIG_PACKAGES_R2_RESTORE_HASHES="$requested_hashes" CI_CACHE_R2_RESTORE_FETCH_TIMEOUT_SECONDS="$r2_budget" \
    bash "$(dirname "${BASH_SOURCE[0]}")/zig-packages-r2.sh" restore "$cache" || true
fi
todo="" mirror_fallback=0
while read -r hash package_url sha; do
  [[ -n "$hash" ]] || continue
  { [[ -e "$source_dir/zig-pkg/$hash" || -e "$cache/p/$hash" ]] || archive_present "$cache/p/$hash.tar.gz"; } && continue
  todo="$todo$hash $package_url $sha"$'\n'
  mirror_fallback=$((mirror_fallback + 1))
done < <(printf '%s\n' "$mirror_todo")
# One read of the mirror release's asset list before the parallel downloads, so they share it
# (github_release_asset.py caches it per job) instead of each asking the API.
if (( mirror_fallback > 0 )) && [[ "$mirror" == https://github.com/* ]] && command -v python3 >/dev/null 2>&1; then
  python3 -I "$(cd "$(dirname "$0")" && pwd)/github_release_asset.py" "$(awk 'NR == 1 { print $2 }' < <(printf '%s\n' "$todo"))" >/dev/null 2>&1 || true
fi
(( mirror_fallback > 0 )) && run_round
while read -r hash _url _sha; do
  [[ -n "$hash" ]] || continue
  if { [[ -e "$source_dir/zig-pkg/$hash" || -e "$cache/p/$hash" ]] || archive_present "$cache/p/$hash.tar.gz"; }; then
    mirror_seeded=$((mirror_seeded + 1))
  fi
done < <(printf '%s\n' "$mirror_todo")
# Preserve the existing mirror-corpus summary for downstream log readers.
echo "Seeded $mirror_seeded of $mirror_wanted Zig package archives from the mirror ($((mirror_total - mirror_wanted)) of $mirror_total tagged $lock_tag already here)."
echo "Zig package archive routing: before-release=$((mirror_wanted - mirror_fallback)) release-requested=$mirror_fallback"
if (( mirror_seeded < mirror_wanted )); then
  echo "seed: $((mirror_wanted - mirror_seeded)) mirrored package(s) could not be downloaded from $mirror" >&2
fi
if [[ "$mirror_only" == 1 ]]; then
  echo "Mirror only (CMUX_ZIG_MIRROR_ONLY): no package is fetched from its upstream host."
  (( mirror_seeded < mirror_wanted )) || exit 0
  # Zig names only the build.zig.zon line of a package it cannot fetch; name each one here, with
  # its upstream URL from the lock and why the seed missed it.
  if (( SECONDS >= deadline )); then
    why="the ${seed_timeout}s seed deadline (CMUX_ZIG_SEED_TIMEOUT) cut its download"
  else
    why="every download of it from the mirror failed (the seed: lines above say how)"
  fi
  while read -r hash _url _sha; do
    [[ -n "$hash" ]] || continue
    { [[ -e "$source_dir/zig-pkg/$hash" || -e "$cache/p/$hash" ]] || archive_present "$cache/p/$hash.tar.gz"; } && continue
    upstream="$(awk -v h="$hash" '$1 == h { print $4; exit }' "$lock")"
    echo "::error title=Zig package not seeded::$hash (${upstream:-no upstream in the lock}) is not in $cache/p: $why; mirror only, Zig cannot fetch it"
  done < <(printf '%s\n' "$mirror_todo")
  exit 3
fi

todo="" total=0 present=0 wanted=0 seeded=0 deep_wanted=0 deep_seeded=0
seen="$(printf '%s\n' "$pairs" | awk 'NF { print $1 }')"
plan_round < <(printf '%s\n' "$pairs")
round=1 top_total=$total top_present=$present round_set="$seen"
while :; do
  count="$(printf '%s' "$todo" | grep -c . || true)"
  (( round == 1 )) && wanted=$count || deep_wanted=$((deep_wanted + count))
  (( count > 0 )) && run_round
  while read -r hash _urls; do
    [[ -n "$hash" ]] && archive_present "$cache/p/$hash.tar.gz" || continue
    (( round == 1 )) && seeded=$((seeded + 1)) || deep_seeded=$((deep_seeded + 1))
  done < <(printf '%s\n' "$todo")
  (( round <= depth && SECONDS < deadline )) || break
  # What the packages of this round name (those here: seeded now or already), once each.
  named="$(while read -r hash; do [[ -z "$hash" ]] || package_manifest "$hash" | zon_pairs; done < <(printf '%s\n' "$round_set") | sort -u)"
  new="$(printf '%s\n' "$named" | SEEN="$seen" awk 'BEGIN { n = split(ENVIRON["SEEN"], s, "\n"); for (i = 1; i <= n; i++) known[s[i]] = 1 }
    NF && !($1 in known) && !($1 in done) { done[$1] = 1; print }')"
  [[ -n "$new" ]] || break
  round_set="$(printf '%s\n' "$new" | awk 'NF { print $1 }')"
  seen="$seen"$'\n'"$round_set"
  total=0 present=0
  plan_round < <(printf '%s\n' "$new")
  round=$((round + 1))
done
echo "Seeded $seeded of $wanted Zig package archives with curl ($top_present of $top_total already here)."
(( deep_wanted == 0 )) || echo "Seeded $deep_seeded of $deep_wanted Zig package archives that other packages name (git dependencies as archives)."
exit 0
