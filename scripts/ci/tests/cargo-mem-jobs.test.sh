#!/usr/bin/env bash
# cargo-mem-jobs.sh caps a single cargo build at the cores its cgroup's memory holds: a cold debug cmux-tui build at
# -j96 in a 24 GiB pool slot had its acpmux rustc SIGKILLed (repro-capsule journey job 140983092431, 2026-11-28),
# and so did -j4 in a 14 GiB cmux-linux slot (relay journey runs 46160737133, 46163835969): 6 GiB a job.
# A fake cgroup tree and getconf stand in.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../cargo-mem-jobs.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/cg/ci.slice/r2.service"
printf '#!/bin/sh\necho "${FAKE_NPROC:-96}"\n' > "$tmp/bin/getconf"; chmod +x "$tmp/bin/getconf"
echo "0::/ci.slice/r2.service" > "$tmp/proc-cgroup"
printf 'MemTotal:       %d kB\n' $((1024 * 1048576)) > "$tmp/meminfo"
echo max > "$tmp/cg/memory.max"
echo $((112 * 1073741824)) > "$tmp/cg/ci.slice/memory.max"
export PATH="$tmp/bin:$PATH" CARGO_GROUPS_CGROUP_ROOT="$tmp/cg" CARGO_GROUPS_PROC_CGROUP="$tmp/proc-cgroup" CARGO_GROUPS_MEMINFO="$tmp/meminfo"
unset CARGO_BUILD_JOBS || true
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
# 3. No limit anywhere, or no /proc cgroup, on a host whose MemTotal (1 TiB) holds every core: nothing.
echo max > "$tmp/cg/ci.slice/r2.service/memory.max"; echo max > "$tmp/cg/ci.slice/memory.max"
check "uncapped" "$(bash "$script" 2>/dev/null)" ""
check "no cgroup file" "$(CARGO_GROUPS_PROC_CGROUP="$tmp/none" bash "$script" 2>/dev/null)" ""
# 3b. No cgroup limit in a whole VM (a Freestyle runner): its MemTotal bounds it, 16 GiB on 8 cores: 2.
printf 'MemTotal:       %d kB\n' $((16 * 1048576)) > "$tmp/meminfo-vm"
check "VM, no cgroup limit" "$(CARGO_GROUPS_MEMINFO="$tmp/meminfo-vm" FAKE_NPROC=8 bash "$script" 2>/dev/null)" 2
check "VM, no cgroup file" "$(CARGO_GROUPS_PROC_CGROUP="$tmp/none" CARGO_GROUPS_MEMINFO="$tmp/meminfo-vm" FAKE_NPROC=8 bash "$script" 2>/dev/null)" 2
check "no meminfo either" "$(CARGO_GROUPS_PROC_CGROUP="$tmp/none" CARGO_GROUPS_MEMINFO="$tmp/none" bash "$script" 2>/dev/null)" ""
# 4. A tiny cap still gives one job; a caller's CARGO_BUILD_JOBS wins.
echo $((2 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
check "2 GiB" "$(bash "$script" 2>/dev/null)" 1
check "caller" "$(CARGO_BUILD_JOBS=5 bash "$script" 2>/dev/null)" 5

echo PASS
