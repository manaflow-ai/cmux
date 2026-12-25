#!/usr/bin/env bash
# Tests scripts/ci/thin-incremental.sh against fake cgroup and meminfo files.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../thin-incremental.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
gib=1073741824

# case NAME MEMORY_MAX MEMAVAILABLE_GIB EXPECTED
case_() {
  local name="$1" max="$2" avail="$3" want="$4" d="$tmp/$1" got
  mkdir -p "$d/cg/slot"
  echo "0::/slot" > "$d/cgroup"
  echo "$max" > "$d/cg/slot/memory.max"
  if [[ -n "$avail" ]]; then
    printf 'MemTotal:       %d kB\nMemAvailable:   %d kB\n' $((64 * 1048576)) $((avail * 1048576)) > "$d/meminfo"
  else
    : > "$d/meminfo"
  fi
  got="$(CARGO_GROUPS_CGROUP_ROOT="$d/cg" CARGO_GROUPS_PROC_CGROUP="$d/cgroup" CARGO_GROUPS_MEMINFO="$d/meminfo" \
    bash "$script" 2>/dev/null)"
  if [[ "$got" != "$want" ]]; then echo "FAIL $name: got $got, want $want" >&2; exit 1; fi
  echo "ok $name"
}

case_ nj-pool-no-cap max 29 true            # job 141227249227: no memory.max, 29 GiB available
case_ slot-14g $((14 * gib)) 29 false       # the #65225 kill: a 14 GiB slot
case_ slot-25g $((25 * gib)) 40 true        # hq#38140's 25 GiB slot
case_ host-busy max 13 false                # a busy host: MemAvailable decides
case_ cap-above-avail $((32 * gib)) 20 false
case_ nothing max "" false                  # nothing to size by: off, as before
echo "thin-incremental: all ok"
