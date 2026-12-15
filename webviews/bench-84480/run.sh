#!/bin/bash
# Load every core with a busy loop, then run the interleaved base/head bench.
set -o pipefail
cd "$(dirname "$0")/.."
N=$(nproc); echo "cores=$N; $N busy loops for load"
for i in $(seq "$N"); do (while :; do :; done) & done
trap 'kill $(jobs -p) 2>/dev/null' EXIT
bun --version
ROUNDS=6 bun run bench-84480/bench.ts
