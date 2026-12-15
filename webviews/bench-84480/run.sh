#!/bin/bash
# Load the job's CPU share (cgroup cpu.max, else nproc) minus one core with busy loops, then run the
# interleaved base/head bench.
set -o pipefail
cd "$(dirname "$0")/.."
# The pool's job envelope is 6 cores (cpu.max on the host side; nproc inside shows the whole VM).
L=${LOAD:-5}
echo "$L busy loops for load in the 6-core envelope"
for i in $(seq "$L"); do (while :; do :; done) & done
trap 'kill $(jobs -p) 2>/dev/null' EXIT
bun --version
ROUNDS=6 bun run bench-84480/bench.ts
