#!/usr/bin/env bash
# Usage: blacksmith-testbox-busy.sh <checkout> <exclude-pid>
# Exits 0 when a process other than <exclude-pid>, its children and its
# ancestors has its working directory inside <checkout>: a command the agent
# runs on the Testbox (cargo test, a build), even after the SSH session that
# started it is gone. The keepalive passes its own pid. On a match it prints
# the holder ("pid N (comm) in DIR") on stdout. Linux /proc only; with
# no /proc it reports not busy.
#
# One find lists the processes working in the checkout; the old loop forked a
# readlink and an awk for every pid, and on a CI runner with thousands of
# processes one scan took minutes, so a short command could exit before the
# scan reached it (fast guards run 47659692518, 2026-12-06: the keepalive test
# failed after 351 s).
set -euo pipefail
checkout="$(cd "${1:?checkout}" && pwd -P)"
exclude="${2:?exclude pid}"
[[ -d /proc/self ]] || exit 1

# The parent pid of $1, read with builtins (no fork per process), in PPID_OF.
ppid_of() {
  local stat=""
  PPID_OF=0
  { read -r stat < "/proc/$1/stat"; } 2>/dev/null || return 0
  stat="${stat##*) }"            # past "pid (comm) ": comm may hold spaces
  read -r _ PPID_OF _ <<< "$stat"
}

# Ancestors of the excluded process (the runner that runs the keepalive).
declare -A skip=()
pid="$exclude"
while [[ -n "$pid" && "$pid" != 0 ]]; do
  skip[$pid]=1
  ppid_of "$pid"
  pid="$PPID_OF"
  [[ -n "${skip[$pid]:-}" ]] && break
done

# find -lname takes a glob: escape the checkout's glob characters.
pattern="$(printf '%s' "$checkout" | sed 's/[][*?\\]/\\&/g')"
while IFS= read -r dir; do
  pid="${dir#/proc/}"
  [[ "$pid" =~ ^[0-9]+$ ]] || continue
  [[ -n "${skip[$pid]:-}" ]] && continue
  ppid_of "$pid"
  [[ "$PPID_OF" == "$exclude" ]] && continue   # the keepalive's sleep
  cwd="$(readlink "$dir/cwd" 2>/dev/null)" || continue
  if [[ "$cwd" == "$checkout" || "$cwd" == "$checkout"/* ]]; then
    # Name the holder, so the keepalive's log shows what kept the box.
    comm="?"
    { read -r comm < "$dir/comm"; } 2>/dev/null || comm="?"
    printf 'pid %s (%s) in %s\n' "$pid" "$comm" "$cwd"
    exit 0
  fi
done < <(find /proc -mindepth 2 -maxdepth 2 -name cwd \
  \( -lname "$pattern" -o -lname "$pattern/*" \) -printf '%h\n' 2>/dev/null || true)
exit 1
