#!/usr/bin/env bash
# `apt-get update && apt-get install ARGS`, retried when the Debian mirror is mid-sync.
#
# A mirror that is syncing serves an index or package whose size or hash is not the one its Release file
# names: "E: Failed to fetch ... File has unexpected size (N != M). Mirror sync in progress?" or "Hash Sum
# mismatch". Nothing in our job is wrong and a fresh `apt-get update` a few seconds later is fine, but the
# step failed and the job went red (10 false reds in 24 h on "Swift packages on Linux", 2026-11-27).
#
# So: Acquire::Retries for a flaky fetch, and when update or install still fails with one of those
# mirror-sync messages, wait and run BOTH again (the lists are what went stale), APT_RETRY_TRIES times in all.
# Any other failure (package not found, dpkg error, no network at all) exits at once with apt's status: a real
# failure stays red.
#
# An archive that does not answer is the other class. On 2026-11-30 13:02-14:02Z archive.ubuntu.com and
# security.ubuntu.com refused or stalled connections from the runner pools: one `apt-get update` sat ~20 min
# before "Connection failed", then the mirror-sync retry sat another 20, and "iOS link FFI on Linux" spent 15-39 of
# its 6-40 min in "Install build tools" (4 of 12 pair-skew runs hit the 40 min job timeout), 713 GCP-pool runner-min
# in that hour. So every apt-get call is bounded (APT_RETRY_UPDATE_S, APT_RETRY_INSTALL_S), and when a call hits
# its deadline or apt says it could not connect, the next try points the Ubuntu archive and security sources at
# the next mirror in APT_RETRY_MIRRORS. A mirror that is reachable but wrong still fails the install: red stays red.
#
# Usage: apt-retry.sh INSTALL_ARGS...   e.g. apt-retry.sh -y -qq --no-install-recommends python3 zlib1g-dev
# Runs as root directly, else through `sudo -n`.
set -uo pipefail

if [ "$#" -eq 0 ]; then
  echo "usage: apt-retry.sh INSTALL_ARGS..." >&2
  exit 2
fi

as_root=()
if [ "$(id -u)" -ne 0 ]; then as_root=(sudo -n); fi
tries="${APT_RETRY_TRIES:-4}"
pause="${APT_RETRY_PAUSE_S:-15}"
update_s="${APT_RETRY_UPDATE_S:-120}"
install_s="${APT_RETRY_INSTALL_S:-600}"
# Ubuntu mirrors outside Canonical's archive hosts, tried in order after the archive stops answering.
read -r -a mirrors < <(printf '%s\n' "${APT_RETRY_MIRRORS-http://azure.archive.ubuntu.com/ubuntu http://mirrors.edge.kernel.org/ubuntu}")
sources_dir="${APT_RETRY_SOURCES_DIR:-/etc/apt}"
bound=(bash "$(dirname "${BASH_SOURCE[0]}")/timeout.sh" --kill-after=10)
opts=(-o Acquire::Retries=3 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30)
mirror_sync='unexpected size|Mirror sync in progress|Hash Sum mismatch|File has unexpected size|Release file for .* is not valid yet|Some index files failed to download'
unreachable='Connection failed|Could not connect|Unable to connect|Could not resolve|Temporary failure resolving|Connection timed out|Network is unreachable|No route to host'
export DEBIAN_FRONTEND=noninteractive
log="$(mktemp)"
trap 'rm -f "$log"' EXIT

# Point every Ubuntu archive or security source (and any mirror an earlier try chose) at $1.
use_mirror() {
  local to="$1" from='https?://(([a-z0-9-]+\.)?archive\.ubuntu\.com|security\.ubuntu\.com)/ubuntu/?' m f
  for m in "${mirrors[@]}"; do from="$from|${m//./\\.}/?"; done
  for f in "$sources_dir"/sources.list "$sources_dir"/sources.list.d/*.list "$sources_dir"/sources.list.d/*.sources; do
    [ -f "$f" ] || continue
    ${as_root[@]+"${as_root[@]}"} sed -i -E "s#($from)([[:space:]]|\$)#${to%/}/\\4#g" "$f"
  done
  echo "apt-retry: the Ubuntu archive did not answer; using $to" >&2
}

next_mirror=0
for (( try = 1; try <= tries; try++ )); do
  rc=0
  {
    ${as_root[@]+"${as_root[@]}"} "${bound[@]}" "$update_s" apt-get update -qq "${opts[@]}" &&
      ${as_root[@]+"${as_root[@]}"} "${bound[@]}" "$install_s" apt-get install "${opts[@]}" "$@"
  } 2>&1 | tee "$log"
  rc=${PIPESTATUS[0]}
  (( rc == 0 )) && exit 0
  (( try < tries )) || break
  if (( rc == 124 || rc == 137 )) || grep -Eq "$unreachable" "$log"; then
    if (( next_mirror < ${#mirrors[@]} )); then
      use_mirror "${mirrors[next_mirror]}"
      next_mirror=$(( next_mirror + 1 ))
    else
      echo "apt-retry: no reachable mirror left (try $try of $tries failed); trying again in ${pause}s" >&2
      sleep "$pause"
    fi
    continue
  fi
  if grep -Eq "$mirror_sync" "$log"; then
    echo "apt-retry: the mirror is mid-sync (try $try of $tries failed); updating again in ${pause}s" >&2
    sleep "$pause"
    continue
  fi
  exit "$rc"
done
exit "${rc:-1}"
