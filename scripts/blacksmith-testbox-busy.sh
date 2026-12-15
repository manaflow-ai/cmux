#!/usr/bin/env bash
# Usage: blacksmith-testbox-busy.sh <checkout> <exclude-pid>
# Exits 0 when a process other than <exclude-pid>, its children and its
# ancestors has its working directory inside <checkout>: a command the agent
# runs on the Testbox (cargo test, a build), even after the SSH session that
# started it is gone. The keepalive passes its own pid. On a match it prints
# the holder ("pid N (comm) in DIR") on stdout. Linux /proc only; with
# no /proc it reports not busy.
# bash32-parse: skip (Linux /proc only: the Blacksmith Testbox and ci-guards' Linux job run it; declare -A)
set -euo pipefail
checkout="$(cd "${1:?checkout}" && pwd -P)"
exclude="${2:?exclude pid}"
[[ -d /proc/self ]] || exit 1

ppid_of() { awk '{print $4}' "/proc/$1/stat" 2>/dev/null || echo 0; }

# Ancestors of the excluded process (the runner that runs the keepalive).
declare -A skip=()
pid="$exclude"
while [[ -n "$pid" && "$pid" != 0 ]]; do
  skip[$pid]=1
  pid="$(ppid_of "$pid")"
  [[ -n "${skip[$pid]:-}" ]] && break
done

for dir in /proc/[0-9]*; do
  pid="${dir#/proc/}"
  [[ -n "${skip[$pid]:-}" ]] && continue
  [[ "$(ppid_of "$pid")" == "$exclude" ]] && continue   # the keepalive's sleep
  cwd="$(readlink "$dir/cwd" 2>/dev/null)" || continue
  if [[ "$cwd" == "$checkout" || "$cwd" == "$checkout"/* ]]; then
    # Name the holder, so the keepalive's log shows what kept the box.
    printf 'pid %s (%s) in %s\n' "$pid" "$(cat "$dir/comm" 2>/dev/null || echo '?')" "$cwd"
    exit 0
  fi
done
exit 1
