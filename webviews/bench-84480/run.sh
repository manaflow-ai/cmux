#!/bin/bash
# Load the job's CPU share (cgroup cpu.max, else nproc) minus one core with busy loops, then run the
# interleaved base/head bench.
set -o pipefail
cd "$(dirname "$0")/.."
read -r quota period < /sys/fs/cgroup/cpu.max 2>/dev/null || quota=max
if [ "$quota" != max ]; then N=$(( quota / period )); else N=$(nproc); fi
L=$(( N > 1 ? N - 1 : 1 ))
echo "cpu share=$N cores; $L busy loops for load"
for i in $(seq "$L"); do (while :; do :; done) & done
trap 'kill $(jobs -p) 2>/dev/null' EXIT
bun --version
ROUNDS=6 bun run bench-84480/bench.ts
