#!/usr/bin/env bash
# cargo-mem-jobs.sh caps a single cargo build at the cores its cgroup's memory holds: a cold debug cmux-tui build at
# -j96 in a 24 GiB pool slot had its acpmux rustc SIGKILLed (repro-capsule journey job 140983092431, 2026-11-28),
# and so did -j4 in a 14 GiB cmux-linux slot (relay journey runs 46160737133, 46163835969): 6 GiB a job.
# --gib-per-job/--max size the cmux_next_ daemon tests, whose acpmux and cmux-tui-core rustc were both SIGKILLed at a
# fixed -j2 in a 24 GiB slot (PR pipeline runs 46151362183 and 46159118214). A fake cgroup tree, meminfo and getconf
# stand in.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../cargo-mem-jobs.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/cg/ci.slice/r2.service"
printf '#!/bin/sh\necho "${FAKE_NPROC:-96}"\n' > "$tmp/bin/getconf"; chmod +x "$tmp/bin/getconf"
echo "0::/ci.slice/r2.service" > "$tmp/proc-cgroup"
echo max > "$tmp/cg/memory.max"
echo $((112 * 1073741824)) > "$tmp/cg/ci.slice/memory.max"
echo "MemTotal:       $((1024 * 1048576)) kB" > "$tmp/meminfo"
export PATH="$tmp/bin:$PATH" CARGO_GROUPS_CGROUP_ROOT="$tmp/cg" CARGO_GROUPS_PROC_CGROUP="$tmp/proc-cgroup"
export CARGO_GROUPS_MEMINFO="$tmp/meminfo"
unset CARGO_BUILD_JOBS CARGO_MEM_JOBS_GIB_PER_JOB || true
check() { [[ "$2" == "$3" ]] || { echo "FAIL: $1: got '$2', want '$3'"; exit 1; }; }

# 1. A 24 GiB slot under a 112 GiB slice on a 96-thread host: 4.
echo $((24 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
check "24 GiB slot" "$(bash "$script" 2>/dev/null)" 4
# 1b. A cmux-linux slot, 8 threads under 14 GiB: 2. At -j4 the kernel SIGKILLed acpmux's rustc
# (Cloudflare relay journey builds, runs 46160737133 and 46163835969).
echo $((14 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
check "14 GiB cmux-linux slot" "$(FAKE_NPROC=8 bash "$script" 2>/dev/null)" 2
# 2. Memory to spare (16 cores, 128 GiB): nothing, so cargo keeps every core.
echo $((128 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
check "memory to spare" "$(FAKE_NPROC=16 bash "$script" 2>/dev/null)" ""
# 3. No limit anywhere, or no /proc cgroup: nothing.
echo max > "$tmp/cg/ci.slice/r2.service/memory.max"; echo max > "$tmp/cg/ci.slice/memory.max"
check "uncapped" "$(bash "$script" 2>/dev/null)" ""
check "no cgroup file" "$(CARGO_GROUPS_PROC_CGROUP="$tmp/none" bash "$script" 2>/dev/null)" ""
# 4. A tiny cap still gives one job; a caller's CARGO_BUILD_JOBS wins.
echo $((2 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
check "2 GiB" "$(bash "$script" 2>/dev/null)" 1
check "caller" "$(CARGO_BUILD_JOBS=5 bash "$script" 2>/dev/null)" 5

# 5. No cgroup limit on a small VM: MemTotal caps it (16 GiB, 2 cores: 2 fit, so nothing; 4 GiB: 1).
echo max > "$tmp/cg/ci.slice/r2.service/memory.max"
echo "MemTotal:       $((16 * 1048576)) kB" > "$tmp/meminfo"
check "16 GiB VM" "$(FAKE_NPROC=2 bash "$script" 2>/dev/null)" ""
echo "MemTotal:       $((4 * 1048576)) kB" > "$tmp/meminfo"
check "4 GiB VM" "$(FAKE_NPROC=8 bash "$script" 2>/dev/null)" 1
echo "MemTotal:       $((1024 * 1048576)) kB" > "$tmp/meminfo"
# 6. --gib-per-job 16 --max 2 (the daemon tests): a 24 GiB slot gets 1, a 64 GiB slot 2 (the cap), a 2-core host
#    at most 2, and with no memory figure at all the cap.
echo $((24 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
check "daemon 24 GiB" "$(bash "$script" --gib-per-job 16 --max 2 2>/dev/null)" 1
echo $((64 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
check "daemon 64 GiB" "$(bash "$script" --gib-per-job 16 --max 2 2>/dev/null)" 2
check "daemon 1 core" "$(FAKE_NPROC=1 bash "$script" --gib-per-job 16 --max 2 2>/dev/null)" 1
check "daemon unknown" "$(CARGO_GROUPS_PROC_CGROUP="$tmp/none" CARGO_GROUPS_MEMINFO="$tmp/none" \
  bash "$script" --gib-per-job 16 --max 2 2>/dev/null)" 2
check "daemon caller" "$(CARGO_BUILD_JOBS=3 bash "$script" --gib-per-job 16 --max 2 2>/dev/null)" 3

# 7. --cpu-quota (the cmux-next CI guard group's workers): also at most one job per CPU of the tightest cgroup cpu.max
#    on the path, rounded up; off by default. An elastic slot sees its host's 96 threads under a few CPUs and ran 96
#    guard workers (job 143866347887).
echo $((8 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
echo "400000 100000" > "$tmp/cg/ci.slice/r2.service/cpu.max"
check "quota 4 CPUs" "$(bash "$script" --gib-per-job 1 --cpu-quota --max 96 2>/dev/null)" 4
check "quota flag off" "$(bash "$script" --gib-per-job 1 --max 96 2>/dev/null)" 8
check "quota without --max" "$(bash "$script" --gib-per-job 1 --cpu-quota 2>/dev/null)" 4
echo "720000 100000" > "$tmp/cg/ci.slice/r2.service/cpu.max"
check "quota rounds up" "$(bash "$script" --gib-per-job 1 --cpu-quota --max 96 2>/dev/null)" 8
echo "300000 100000" > "$tmp/cg/ci.slice/cpu.max"
check "tightest quota on the path" "$(bash "$script" --gib-per-job 1 --cpu-quota --max 96 2>/dev/null)" 3
echo "max 100000" > "$tmp/cg/ci.slice/r2.service/cpu.max"; echo "max 100000" > "$tmp/cg/ci.slice/cpu.max"
check "quota max" "$(bash "$script" --gib-per-job 1 --cpu-quota --max 96 2>/dev/null)" 8
echo "200000 100000" > "$tmp/cg/ci.slice/r2.service/cpu.max"; echo max > "$tmp/cg/ci.slice/r2.service/memory.max"
check "quota, no memory figure" "$(CARGO_GROUPS_MEMINFO="$tmp/none" bash "$script" --gib-per-job 1 --cpu-quota --max 96 \
  2>/dev/null)" 2

# 8. --mib-per-job (the release-notary guards' workers, 130-200 MiB each): a 2 GiB slot holds 8 at 256 MiB where
#    --gib-per-job 1 gives it 2, still capped by the cores and the quota.
rm -f "$tmp/cg/ci.slice/r2.service/cpu.max" "$tmp/cg/ci.slice/cpu.max"
echo $((2 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
check "256 MiB at 2 GiB" "$(bash "$script" --mib-per-job 256 --cpu-quota --max 96 2>/dev/null)" 8
check "1 GiB at 2 GiB" "$(bash "$script" --gib-per-job 1 --cpu-quota --max 96 2>/dev/null)" 2
check "256 MiB, 4 cores" "$(FAKE_NPROC=4 bash "$script" --mib-per-job 256 --max 4 2>/dev/null)" 4
echo "300000 100000" > "$tmp/cg/ci.slice/r2.service/cpu.max"
check "256 MiB under a 3-CPU quota" "$(bash "$script" --mib-per-job 256 --cpu-quota --max 96 2>/dev/null)" 3
rm -f "$tmp/cg/ci.slice/r2.service/cpu.max"
echo $((100 * 1048576)) > "$tmp/cg/ci.slice/r2.service/memory.max"
check "256 MiB at 100 MiB" "$(bash "$script" --mib-per-job 256 --max 96 2>/dev/null)" 1

# 9. --quota-floor F: a quota under F counts as F (a cpu.max can read 1 CPU for a tick, cmuxterm-hq#47481); memory and
#    the cores still cap the count. Bad sizes are refused (exit 2), so the workflow falls back to its own count.
echo $((2 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
echo "100000 100000" > "$tmp/cg/ci.slice/r2.service/cpu.max"
check "quota 1, floor 8" "$(bash "$script" --mib-per-job 256 --cpu-quota --quota-floor 8 --max 96 2>/dev/null)" 8
check "quota 1, no floor" "$(bash "$script" --mib-per-job 256 --cpu-quota --max 96 2>/dev/null)" 1
echo $((8 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
echo "300000 100000" > "$tmp/cg/ci.slice/r2.service/cpu.max"
check "quota 3, floor 4" "$(bash "$script" --gib-per-job 1 --cpu-quota --quota-floor 4 --max 96 2>/dev/null)" 4
echo "1200000 100000" > "$tmp/cg/ci.slice/r2.service/cpu.max"
check "quota 12, floor 4, 8 GiB" "$(bash "$script" --gib-per-job 1 --cpu-quota --quota-floor 4 --max 96 2>/dev/null)" 8
echo $((1 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
echo "100000 100000" > "$tmp/cg/ci.slice/r2.service/cpu.max"
check "floor over memory" "$(bash "$script" --mib-per-job 256 --cpu-quota --quota-floor 8 --max 96 2>/dev/null)" 4
rm -f "$tmp/cg/ci.slice/r2.service/cpu.max"
echo $((2 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
check "floor, no quota, 4 cores" "$(FAKE_NPROC=4 bash "$script" --mib-per-job 256 --cpu-quota --quota-floor 8 --max 96 \
  2>/dev/null)" 4
for bad in "--mib-per-job 0" "--mib-per-job x" "--gib-per-job 1 --mib-per-job 256" "--cpu-quota --quota-floor 0"; do
  rc=0; bash "$script" $bad --max 96 >/dev/null 2>&1 || rc=$?
  check "refused: $bad" "$rc" 2
done

echo PASS
