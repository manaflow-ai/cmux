#!/usr/bin/env bash
# cargo-mem-jobs.sh: print the cargo job count this runner's memory holds, or nothing when every visible core fits.
# A pool slot sees every host thread under a cgroup v2 memory.max (MemoryMax 24G on a 96-thread host); a cold debug
# `cargo build -p cmux-tui` at -j96 there had the kernel SIGKILL the acpmux and cmux-tui rustc (repro-capsule
# journey jobs 140974814625 and 140983092431, 2026-11-28). One job per CARGO_MEM_JOBS_GIB_PER_JOB (6) GiB of the
# smallest memory.max on this process's cgroup path, or of MemTotal when that is smaller. 3 GiB a job was not enough:
# a `cmux-linux` slot (8 threads, memory.max 14 GiB) at -j4 still had the kernel SIGKILL the acpmux rustc, because the
# acpmux and cmux-tui lib rustc each peak past 4 GiB and run side by side (Cloudflare relay journey builds, jobs of
# runs 46160737133 and 46163835969, 2026-11-28: production relay stayed undeployed). cargo-groups.sh keeps its own
# CARGO_GROUPS_GIB_PER_CORE. A caller's CARGO_BUILD_JOBS wins. A single cargo build step uses it as
#   CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-$(bash scripts/ci/cargo-mem-jobs.sh 2>/dev/null || true)}"
#
#   cargo-mem-jobs.sh --gib-per-job G --max N
#       always prints a count: the jobs at G GiB each that the memory holds, at most N and the visible cores, at least
#       1. For builds whose big crates each want far more than 6 GiB: the cmux_next_ daemon tests compile acpmux and
#       cmux-tui-core side by side, and at a fixed -j2 both rustc were SIGKILLed in a 24 GiB pool slot (PR pipeline
#       runs 46151362183 and 46159118214, 2026-11-28).
#   cargo-mem-jobs.sh ... --cpu-quota
#       also at most one job per CPU of the tightest cgroup v2 cpu.max quota on the same path, rounded up. An elastic
#       slot (ovh-N-el-wN, hetzner-N-el-wN) sees its host's 96 threads under a small memory.max, and its cpu.max is set
#       per job (cmuxterm-hq#47481: a Linux host's runner read cpu.max=1 at 19:25:45Z and 8 CPUs at 19:26:00Z, 2026-12-02); at a
#       worker per visible thread the cmux-next CI guard group ran 96 workers there and its steps timed out (job
#       143866347887). Off by default: a cargo caller keeps the count it had.
#   cargo-mem-jobs.sh ... --cpu-quota --quota-floor F
#       the quota caps the count at no fewer than F: a slot's cpu.max can read 1 CPU for a tick before it grows
#       (cmuxterm-hq#47481), and guard workers mostly wait (96 release-notary workers on 8 CPUs took 501 s, 8 took 485 s,
#       run 47023858390), so a quota under F still runs F. Memory and the visible cores still cap it.
#   cargo-mem-jobs.sh --mib-per-job M ...
#       as --gib-per-job, in MiB, for workers far smaller than a rustc: a release-notary guard worker uses 130-200 MiB
#       (about 1,054 MiB over idle at 8 workers, 398 MiB at 2), so a 2 GiB slot holds 8 of them at 256 MiB, not 2.
# CARGO_GROUPS_CGROUP_ROOT, CARGO_GROUPS_PROC_CGROUP and CARGO_GROUPS_MEMINFO move /sys/fs/cgroup, /proc/self/cgroup
# and /proc/meminfo for tests.
set -euo pipefail

gib="${CARGO_MEM_JOBS_GIB_PER_JOB:-6}" gib_set="" mib="" max="" cpu_quota="" quota_floor=""
usage() { echo "usage: $0 [--gib-per-job G | --mib-per-job M] [--max N] [--cpu-quota [--quota-floor F]]" >&2; exit 2; }
while (($#)); do
  case "$1" in
    --gib-per-job) gib="${2:?--gib-per-job needs G}"; gib_set=1; shift 2 ;;
    --mib-per-job) mib="${2:?--mib-per-job needs M}"; shift 2 ;;
    --max) max="${2:?--max needs N}"; shift 2 ;;
    --cpu-quota) cpu_quota=1; shift ;;
    --quota-floor) quota_floor="${2:?--quota-floor needs F}"; shift 2 ;;
    *) usage ;;
  esac
done
# One memory size a job, a positive whole number each.
[[ -z "$mib" || -z "$gib_set" ]] || usage
for n in "$gib" ${mib:+"$mib"} ${max:+"$max"} ${quota_floor:+"$quota_floor"}; do [[ "$n" =~ ^[1-9][0-9]*$ ]] || usage; done

if [[ -n "${CARGO_BUILD_JOBS:-}" ]]; then echo "$CARGO_BUILD_JOBS"; exit 0; fi

cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
cpus=""  # --cpu-quota: the tightest cpu.max on the path, in whole CPUs rounded up; empty when none is set
# With --max, a count always prints when no memory figure can be read: the cap, or the cores or CPU quota if fewer.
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
