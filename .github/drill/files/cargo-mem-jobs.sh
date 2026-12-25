#!/usr/bin/env bash
set -euo pipefail

gib="${CARGO_MEM_JOBS_GIB_PER_JOB:-6}" gib_set="" mib="" max="" reserve="" cpu_quota="" quota_floor=""
usage() { echo "usage: $0 [--gib-per-job G [--reserve-gib R] | --mib-per-job M] [--max N] [--cpu-quota [--quota-floor F]]" >&2; exit 2; }
while (($#)); do
  case "$1" in
    --gib-per-job) gib="${2:?--gib-per-job needs G}"; gib_set=1; shift 2 ;;
    --mib-per-job) mib="${2:?--mib-per-job needs M}"; shift 2 ;;
    --reserve-gib) reserve="${2:?--reserve-gib needs R}"; shift 2 ;;
    --max) max="${2:?--max needs N}"; shift 2 ;;
    --cpu-quota) cpu_quota=1; shift ;;
    --quota-floor) quota_floor="${2:?--quota-floor needs F}"; shift 2 ;;
    *) usage ;;
  esac
done
[[ -z "$mib" || -z "$gib_set$reserve" ]] || usage
for n in "$gib" ${mib:+"$mib"} ${max:+"$max"} ${reserve:+"$reserve"} ${quota_floor:+"$quota_floor"}; do [[ "$n" =~ ^[1-9][0-9]*$ ]] || usage; done

if [[ -n "${CARGO_BUILD_JOBS:-}" ]]; then echo "$CARGO_BUILD_JOBS"; exit 0; fi

cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
cpus=""  # --cpu-quota: the tightest cpu.max on the path, in whole CPUs rounded up; empty when none is set
fallback() {
  if [[ -n "$max" ]]; then
    local n=$((max < cores ? max : cores)); [[ -z "$cpus" ]] || ((n <= cpus)) || n=$cpus; echo "$n"
  fi
  exit 0
}

min=""
root="${CARGO_GROUPS_CGROUP_ROOT:-/sys/fs/cgroup}"
rel=$(awk -F: '$1 == "0" { print $3; exit }' "${CARGO_GROUPS_PROC_CGROUP:-/proc/self/cgroup}" 2>/dev/null) || rel=""
if [[ -n "$rel" ]]; then
  p="$root${rel%/}"
  while :; do
    v=$(cat "$p/memory.max" 2>/dev/null) || v=""
    if [[ "$v" =~ ^[0-9]+$ ]] && { [[ -z "$min" ]] || ((v < min)); }; then min=$v; fi
    if [[ -n "$cpu_quota" ]]; then
      read -r q per 2>/dev/null < "$p/cpu.max" || q=""
      if [[ "$q" =~ ^[0-9]+$ && "${per:-}" =~ ^[1-9][0-9]*$ ]]; then
        c=$(((q + per - 1) / per)); if [[ -z "$cpus" ]] || ((c < cpus)); then cpus=$c; fi
      fi
    fi
    [[ "$p" == "$root" || "$p" != */* ]] && break
    p="${p%/*}"; [[ -n "$p" ]] || p=/
    [[ "$p" == "$root"* ]] || break
  done
fi
if [[ -n "$cpus" && -n "$quota_floor" ]] && ((cpus < quota_floor)); then cpus=$quota_floor; fi
total=$(awk '$1 == "MemTotal:" { print $2 * 1024; exit }' "${CARGO_GROUPS_MEMINFO:-/proc/meminfo}" 2>/dev/null) || total=""
if [[ "$total" =~ ^[0-9]+$ ]] && { [[ -z "$min" ]] || ((total < min)); }; then min=$total; fi
[[ -n "$min" ]] || fallback

if [[ -n "$mib" ]]; then
  fit=$(((min / 1048576) / mib)); each="$mib MiB"; memory="$((min / 1048576)) MiB"
else
  fit=$(((min / 1073741824) / gib)); each="$gib GiB"; memory="$((min / 1073741824)) GiB"
  if [[ -n "$reserve" ]]; then
    fit=1; ((min / 1073741824 <= reserve)) || fit=$((1 + (min / 1073741824 - reserve) / gib))
    each="$gib GiB (and $reserve GiB for one)"
  fi
fi
((fit >= 1)) || fit=1
if [[ -n "$max" ]]; then
  jobs=$fit; ((jobs <= max)) || jobs=$max; ((jobs <= cores)) || jobs=$cores
  if [[ -n "$cpus" ]] && ((cpus < jobs)); then jobs=$cpus; fi
  echo "cargo-mem-jobs: memory $memory at $each a job holds $fit; $jobs of $cores cores (at most $max${cpus:+, cpu.max $cpus CPUs})" >&2
  echo "$jobs"
else
  if [[ -n "$cpus" ]] && ((cpus < fit)); then fit=$cpus; fi
  if ((fit < cores)); then
    echo "cargo-mem-jobs: memory $((min / 1073741824)) GiB holds $fit of $cores cores${cpus:+ (cpu.max $cpus CPUs)}" >&2
    echo "$fit"
  fi
fi
