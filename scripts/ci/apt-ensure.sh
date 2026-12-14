#!/usr/bin/env bash
# Make Debian packages available on a CI Linux runner, installing only the
# ones that are missing.
#
# The cmux-tui tree jobs used to run `sudo apt-get update && sudo apt-get
# install -y ...` unconditionally. That works on Blacksmith and GitHub-hosted
# runners, where the runner user has passwordless sudo, but not on our own
# persistent GCP build lanes: there the runner user has no sudo and every
# package is already installed. Run 44363923089 (2026-11-18): all three build
# legs placed on the owned build pool failed in 15 s at "Install Linux build
# dependencies" with nothing missing.
#
# So: ask dpkg which packages are not installed; with none missing, do nothing.
# Otherwise install just those, with sudo only when the user is not root. When
# no install is possible, fail with an annotation naming the runner and the
# packages to provision on it.
#
# Usage: apt-ensure.sh PACKAGE [PACKAGE ...]
set -uo pipefail

if [ "$#" -eq 0 ]; then
  echo "usage: apt-ensure.sh PACKAGE [PACKAGE ...]" >&2
  exit 2
fi

fail() {
  echo "::error::[cmux-ci machine: apt-provision] ${RUNNER_NAME:-this runner} is missing $*"
  exit 1
}

missing_packages() {
  local package status
  for package in "$@"; do
    status="$(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null || true)"
    [ "$status" = "installed" ] || printf '%s\n' "$package"
  done
}

if ! command -v dpkg-query >/dev/null 2>&1; then
  fail "dpkg-query, so it cannot check for: $*; provision them on that machine"
fi

# One caller at a time on a runner, and each reads what is missing only once it holds the lock. Steps that run
# side by side call this for the same package: cmux-next-guards.yml's tooling-tests runs 4 steps at a time, and
# tt-remote-p10k and tt-cli-path-folder-access each install zsh. On a fresh runner without zsh, the second
# caller's apt-get update found /var/lib/apt/lists/lock held by the first one's, its install read the runner's
# empty lists ("Package 'zsh' has no installation candidate"), and the step failed while the other step installed
# zsh a few seconds later (cmux#75578, jobs 146025129491 and 146079193268, 2026-12-06). Behind the lock, the
# second caller finds zsh installed and runs no apt-get.
if command -v flock >/dev/null 2>&1; then
  lock="${APT_ENSURE_LOCK:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/apt-ensure.lock}"
  if ! { exec 9>>"$lock" && flock -w 900 9; }; then
    echo "apt-ensure: could not hold $lock within 900 s; going on without it" >&2
  fi
fi

missing=()
while IFS= read -r package; do missing+=("$package"); done < <(missing_packages "$@")
if [ "${#missing[@]}" -eq 0 ]; then
  echo "apt-ensure: already installed: $*"
  exit 0
fi

if [ "$(id -u)" -eq 0 ]; then
  as_root=()
elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
  as_root=(sudo -n)
else
  fail "${missing[*]} and $(id -un) has no passwordless sudo to install them; provision them on that machine (apt-get install -y ${missing[*]})"
fi

echo "apt-ensure: installing ${missing[*]}"
export DEBIAN_FRONTEND=noninteractive
# 9>&-: a service a package starts must not inherit the lock and hold it after this script ends.
# A mirror that stalls mid-download used to hang apt-get until the step's 5-minute timeout killed the job (cmux#77422,
# jobs 147536483084 and 147566106785, 2026-12-08: both stopped after the last index Get). Bound every apt-get: a
# 20 s network timeout, 3 retries, and a hard `timeout` per attempt, with a second attempt of each.
apt_opts=(-o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20 -o Acquire::Retries=3)
# Through scripts/ci/timeout.sh: a bare `timeout` is GNU's on Linux and missing on a Mac, so cmux's
# CiScriptsCallPortableTimeout guard refuses it (tests/test_cmux_next_fast_gates.py). A copy kept without timeout.sh
# beside it runs unbounded, still under apt's own network limits above.
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
bounded() {
  local limit="$1"; shift
  if [ -f "$here/timeout.sh" ]; then bash "$here/timeout.sh" --kill-after=5 "$limit" "$@"; else "$@"; fi
}
updated=0
for attempt in 1 2; do
  if bounded 50 ${as_root[@]+"${as_root[@]}"} apt-get "${apt_opts[@]}" update 9>&-; then updated=1; break; fi
  echo "apt-ensure: apt-get update attempt $attempt failed or timed out" >&2
done
[ "$updated" -eq 1 ] || echo "apt-ensure: apt-get update failed; trying the install with the current lists" >&2
# Only the download is bounded. The 80 s bound used to cover the whole install, and a 261 MB clang download took
# 76 s, so `timeout` killed dpkg mid-unpack: attempt 2 then read "dpkg was interrupted, you must manually run
# 'sudo dpkg --configure -a'", and the runner stayed broken for every later apt job on it (nightly rust helpers on
# feat-cmux-next 52171bd, job 151484925016, 2026-12-14). Unpacking reads no network (--no-download), so nothing can
# stall it, and it is never killed. After a failed attempt, `dpkg --configure -a` finishes an unpack this run or an
# earlier job left half done (apt-get refuses even a download until it is finished), and the retry starts clean.
installed=0
for attempt in 1 2; do
  if bounded 120 ${as_root[@]+"${as_root[@]}"} apt-get "${apt_opts[@]}" install --download-only -y "${missing[@]}" 9>&- &&
    ${as_root[@]+"${as_root[@]}"} apt-get "${apt_opts[@]}" install --no-download -y "${missing[@]}" 9>&-; then
    installed=1; break
  fi
  echo "apt-ensure: apt-get install attempt $attempt failed or timed out; finishing any interrupted dpkg run" >&2
  ${as_root[@]+"${as_root[@]}"} dpkg --configure -a 9>&- || echo "apt-ensure: dpkg --configure -a failed" >&2
done
[ "$installed" -eq 1 ] || true

still=()
while IFS= read -r package; do still+=("$package"); done < <(missing_packages "${missing[@]}")
if [ "${#still[@]}" -gt 0 ]; then
  fail "${still[*]} after apt-get install; provision them on that machine"
fi
echo "apt-ensure: installed ${missing[*]}"
