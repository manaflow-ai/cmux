#!/usr/bin/env bash
# cargo-mem-jobs.sh: print the cargo job count this runner's memory holds, or nothing when every visible core fits.
# A pool slot sees every host thread under a cgroup v2 memory.max (MemoryMax 24G on a 96-thread host); a cold debug
# `cargo build -p cmux-tui` at -j96 there had the kernel SIGKILL the acpmux and cmux-tui rustc (repro-capsule
# journey jobs 140974814625 and 140983092431, 2026-11-28). One job per CARGO_MEM_JOBS_GIB_PER_JOB (6) GiB of the
# smallest memory.max on this process's cgroup path. 3 GiB a job was not enough: a `cmux-linux` slot (8 threads,
# memory.max 14 GiB) at -j4 still had the kernel SIGKILL the acpmux rustc, because the acpmux and cmux-tui lib
# rustc each peak past 4 GiB and run side by side (Cloudflare relay journey builds, jobs of runs 46160737133 and
# 46163835969, 2026-11-28: production relay stayed undeployed). cargo-groups.sh keeps its own
# CARGO_GROUPS_GIB_PER_CORE. A caller's CARGO_BUILD_JOBS wins. A single cargo build step uses it as
#   CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-$(bash scripts/ci/cargo-mem-jobs.sh 2>/dev/null || true)}"
# With no cgroup limit (a whole VM, as a Freestyle runner is), the VM's MemTotal is the bound: session move tests
# on Freestyle VMs ran into their 30 min timeout still compiling acpmux at cargo's default -j (12 jobs in 11-28 18Z..
# 23:41Z, e.g. job 141150505925, while the same build on a pool slot took 8 min).
# CARGO_GROUPS_CGROUP_ROOT, CARGO_GROUPS_PROC_CGROUP and CARGO_GROUPS_MEMINFO move /sys/fs/cgroup, /proc/self/cgroup
# and /proc/meminfo for tests.
set -euo pipefail

if [[ -n "${CARGO_BUILD_JOBS:-}" ]]; then echo "$CARGO_BUILD_JOBS"; exit 0; fi

root="${CARGO_GROUPS_CGROUP_ROOT:-/sys/fs/cgroup}"
rel=$(awk -F: '$1 == "0" { print $3; exit }' "${CARGO_GROUPS_PROC_CGROUP:-/proc/self/cgroup}" 2>/dev/null) || rel=""
min=""
[[ -n "$rel" ]] && p="$root${rel%/}"
while [[ -n "$rel" ]]; do
  v=$(cat "$p/memory.max" 2>/dev/null) || v=""
  if [[ "$v" =~ ^[0-9]+$ ]] && { [[ -z "$min" ]] || ((v < min)); }; then min=$v; fi
  [[ "$p" == "$root" || "$p" != */* ]] && break
  p="${p%/*}"; [[ -n "$p" ]] || p=/
  [[ "$p" == "$root"* ]] || break
done
if [[ -z "$min" ]]; then
  kib=$(awk '$1 == "MemTotal:" { print $2; exit }' "${CARGO_GROUPS_MEMINFO:-/proc/meminfo}" 2>/dev/null) || kib=""
  [[ "$kib" =~ ^[0-9]+$ ]] || exit 0
  min=$((kib * 1024))
fi
cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
fit=$(((min / 1073741824) / ${CARGO_MEM_JOBS_GIB_PER_JOB:-6})); ((fit >= 1)) || fit=1
if ((fit < cores)); then
  echo "cargo-mem-jobs: memory.max $((min / 1073741824)) GiB holds $fit of $cores cores" >&2
  echo "$fit"
fi
