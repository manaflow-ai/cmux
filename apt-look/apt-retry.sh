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
# A deadline can also cut dpkg itself. On 2026-12-05 ("Swift to Rust FFI on Linux") an install unpacked from 11:20:58
# to 11:30:16 on a slow disk and hit APT_RETRY_INSTALL_S mid-"Setting up". This script read the kill as an unreachable
# archive, and the next apt-get failed at once with "E: dpkg was interrupted, you must manually run 'dpkg --configure
# -a'", which it treated as fatal (exit 100). In another job the workflow's pre-checkout `timeout 40 apt-get install
# git` left dpkg in that state for this script's first try. So every try starts with a bounded `dpkg --configure -a`
# (nothing to do on a clean system); a try the deadline cut after dpkg started (every package had downloaded: the
# archive answered) installs again without moving the mirror; and "dpkg was interrupted" is retried.
#
# Two steps of one job can install at the same moment. DPkg::Lock::Timeout waits for dpkg's lock but not for the package
# lists' (/var/lib/apt/lists/lock): on 2026-12-26 a second `apt-get update` failed at once there and stopped its job. So
# a lock another process holds is waited for, up to APT_RETRY_LOCK_S in all, without using up a try.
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
# A stalled mirror answers the lists and then gives one "Ign:" package every 20-30 s: on 2026-12-08 that held
# "Install Linux build dependencies" past its 5-minute step limit (cmux#77041, #77030 twice) and the Playwright
# install 10 min (cmux#77548). The install deadline is short enough to reach a second mirror inside such a step; a
# deadline that cuts dpkg itself (a slow disk) is retried below without moving the mirror, so a big install still ends.
update_s="${APT_RETRY_UPDATE_S:-60}"
install_s="${APT_RETRY_INSTALL_S:-150}"
lock_s="${APT_RETRY_LOCK_S:-150}"
# Ubuntu mirrors outside Canonical's archive hosts, tried in order after the archive stops answering.
read -r -a mirrors < <(printf '%s\n' "${APT_RETRY_MIRRORS-http://azure.archive.ubuntu.com/ubuntu http://mirrors.edge.kernel.org/ubuntu}")
sources_dir="${APT_RETRY_SOURCES_DIR:-/etc/apt}"
bound=(bash "$(dirname "${BASH_SOURCE[0]}")/timeout.sh" --kill-after=10)
opts=(-o Acquire::Retries=2 -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o DPkg::Lock::Timeout=120)
mirror_sync='unexpected size|Mirror sync in progress|Hash Sum mismatch|File has unexpected size|Release file for .* is not valid yet|Some index files failed to download'
unreachable='Connection failed|Could not connect|Unable to connect|Could not resolve|Temporary failure resolving|Connection timed out|Network is unreachable|No route to host'
locked='Could not get lock|Unable to lock directory|Unable to acquire the dpkg frontend lock'
# dpkg's own lines: apt prints them only after every package was downloaded.
dpkg_ran='^(Preparing to unpack|Unpacking|Setting up) '
export DEBIAN_FRONTEND=noninteractive
log="$(mktemp)"
trap 'rm -f "$log"' EXIT

# A host that already carries every package needs no root. The owned elastic runners (cmux-fleet-linux, `-el-`) have
# no sudo by design: on 2026-12-09 "Swift packages on Linux" failed CmuxDeviceHub, CmuxConnectivityTelemetry and
# ios-kit there in under a second with "sudo: a password is required" (run 48213393579) while the same jobs passed on
# cmux-owned-ci. Only plain package names are checked; any other argument (`pkg=version`, a .deb path, an `-o`
# value) means installing as before.
all_installed() {
  command -v dpkg-query >/dev/null 2>&1 || return 1
  local arg status pkgs=()
  for arg in "$@"; do
    case "$arg" in
      -o|-t|-c) return 1 ;;
      -*) continue ;;
      *[=/:]*) return 1 ;;
    esac
    pkgs+=("$arg")
  done
  (( ${#pkgs[@]} > 0 )) || return 1
  for arg in "${pkgs[@]}"; do
    status="$(dpkg-query -W -f='${db:Status-Abbrev}' "$arg" 2>/dev/null)" || return 1
    [[ "$status" == ii* ]] || return 1
  done
}
if all_installed "$@"; then
  echo "apt-retry: every package is installed already; nothing to do" >&2
  exit 0
fi
# No root and something to install: say which runner cannot serve the step, once, instead of four sudo prompts.
if (( ${#as_root[@]} > 0 )) && ! sudo -n true 2>/dev/null; then
  echo "apt-retry: $(hostname) runs this job as $(id -un) with no passwordless sudo, and not every package of '$*' is installed; this runner cannot serve the step (handbook: root-step-on-a-no-sudo-runner)" >&2
  exit 1
fi

# Point every Ubuntu archive or security source (and any mirror an earlier try chose) at $1.
use_mirror() {
  # mirror+file:...: a runner image's own mirror list (Blacksmith's /etc/apt/blacksmith-ubuntu-mirrors.txt, whose
  # first entry is the regional EC2 archive that stalled on 2026-12-08).
  local to="$1" from='mirror\+file:[^[:space:]]+|https?://(([a-z0-9-]+\.)?archive\.ubuntu\.com|security\.ubuntu\.com)/ubuntu/?' m f
  for m in "${mirrors[@]}"; do from="$from|${m//./\\.}/?"; done
  for f in "$sources_dir"/sources.list "$sources_dir"/sources.list.d/*.list "$sources_dir"/sources.list.d/*.sources; do
    [ -f "$f" ] || continue
    ${as_root[@]+"${as_root[@]}"} sed -i -E "s#($from)([[:space:]]|\$)#${to%/}/\\4#g" "$f"
  done
  echo "apt-retry: the Ubuntu archive did not answer; using $to" >&2
}

# Finish a dpkg run a deadline (ours, or an earlier step's) cut, so apt-get does not refuse with "dpkg was
# interrupted". Not part of the try's log: its "Setting up" lines are not the install's.
finish_dpkg() {
  command -v dpkg >/dev/null 2>&1 || return 0
  ${as_root[@]+"${as_root[@]}"} "${bound[@]}" "$install_s" dpkg --configure -a >&2 ||
    echo "apt-retry: dpkg --configure -a failed (exit $?); trying apt-get anyway" >&2
}

next_mirror=0
lock_waited=0
for (( try = 1; try <= tries; try++ )); do
  rc=0
  finish_dpkg
  {
    ${as_root[@]+"${as_root[@]}"} "${bound[@]}" "$update_s" apt-get update -qq "${opts[@]}" &&
      ${as_root[@]+"${as_root[@]}"} "${bound[@]}" "$install_s" apt-get install "${opts[@]}" "$@"
  } 2>&1 | tee "$log"
  rc=${PIPESTATUS[0]}
  (( rc == 0 )) && exit 0
  if (( lock_waited < lock_s )) && grep -Eq "$locked" "$log"; then
    echo "apt-retry: another install holds apt's lock (waited ${lock_waited}s of ${lock_s}s); trying again in 5s" >&2
    sleep 5
    lock_waited=$(( lock_waited + 5 ))
    try=$(( try - 1 ))
    continue
  fi
  (( try < tries )) || break
  if (( rc == 124 || rc == 137 )) && grep -Eq "$dpkg_ran" "$log"; then
    echo "apt-retry: the ${install_s}s deadline cut dpkg mid-install (try $try of $tries); the archive answered, so finishing dpkg and installing again" >&2
    continue
  fi
  if grep -q 'dpkg was interrupted' "$log"; then
    echo "apt-retry: dpkg was left mid-run (try $try of $tries); finishing dpkg and installing again" >&2
    continue
  fi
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
