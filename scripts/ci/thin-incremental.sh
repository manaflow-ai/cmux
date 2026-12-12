#!/usr/bin/env bash
# thin-incremental.sh: prints "true" when a thin (machine channel) leg has the memory for rustc incremental, else
# "false"; the reason goes to stderr. The leg's budget is the smaller of its cgroup memory.max and the host's
# MemAvailable (as scripts/ci/cargo-groups.sh), and incremental needs THIN_INCREMENTAL_MIN_GIB (24) of it.
# Why: #65225 turned incremental off for every thin leg because a 14 GiB pool slot SIGKILLed acpmux's lib rustc,
# and that cost the merge build its warm reuse: acpmux recompiled in full (445 s vs 86 s incremental) on every
# merge. The nj pool legs have no memory.max and 29 GiB available (run 46223423911, job 141227249227: cargo group 1
# took 21m10s with the workspace delta hit), so they get incremental back; a 14 GiB slot keeps it off.
# Test: scripts/ci/tests/thin-incremental.test.sh. CARGO_GROUPS_CGROUP_ROOT, CARGO_GROUPS_PROC_CGROUP and
# CARGO_GROUPS_MEMINFO move the files read, as in cargo-groups.sh.
set -uo pipefail

need="${THIN_INCREMENTAL_MIN_GIB:-24}"

cgroup_mem_gib() {
  local root="${CARGO_GROUPS_CGROUP_ROOT:-/sys/fs/cgroup}" rel p v min=""
  rel=$(awk -F: '$1 == "0" { print $3; exit }' "${CARGO_GROUPS_PROC_CGROUP:-/proc/self/cgroup}" 2>/dev/null) || return 0
  [[ -n "$rel" ]] || return 0
  p="$root${rel%/}"
  while :; do
    v=$(cat "$p/memory.max" 2>/dev/null) || v=""
    if [[ "$v" =~ ^[0-9]+$ ]] && { [[ -z "$min" ]] || ((v < min)); }; then min=$v; fi
    [[ "$p" == "$root" || "$p" != */* ]] && break
    p="${p%/*}"; [[ -n "$p" ]] || p=/
    [[ "$p" == "$root"* ]] || break
  done
  [[ -z "$min" ]] || echo $((min / 1073741824))
}

meminfo_gib() {
  awk -v f="$1:" '$1 == f { print int($2 / 1048576); exit }' "${CARGO_GROUPS_MEMINFO:-/proc/meminfo}" 2>/dev/null || true
}

mem=$(cgroup_mem_gib) avail=$(meminfo_gib MemAvailable)
budget="$mem"
if [[ -n "$avail" ]] && { [[ -z "$budget" ]] || ((avail < budget)); }; then budget="$avail"; fi
if [[ -z "$budget" ]]; then
  echo "thin incremental: off (no memory.max and no MemAvailable to size it by)" >&2
  echo false
elif ((budget >= need)); then
  echo "thin incremental: on (memory.max ${mem:-none} GiB, MemAvailable ${avail:-?} GiB: ${budget} >= ${need} GiB)" >&2
  echo true
else
  echo "thin incremental: off (memory.max ${mem:-none} GiB, MemAvailable ${avail:-?} GiB: ${budget} < ${need} GiB, #65225)" >&2
  echo false
fi
