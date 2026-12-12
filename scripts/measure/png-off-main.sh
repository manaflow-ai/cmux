#!/usr/bin/env bash
# Fleet entry for png-off-main.swift (hang-watch 3cbda935f7): the longest main-thread block of a PNG encode
# on the main thread (before) and on a detached task (after), idle and under `memory_pressure -l warn`.
# No app and no build: one swift script, paired A/B in the same process, so it runs in a shared class:
#   scripts/bench/cmux-bench png-off-main --host fleet [--arg runs=20]
set -euo pipefail
cd "$(dirname "$0")/../.."
runs=20 size="2800 1800"
for a in "$@"; do case "$a" in runs=*) runs="${a#runs=}";; size=*) size="${a#size=}"; size="${size/x/ }";; esac; done
echo "PNG-OFF-MAIN-MACHINE $(sysctl -n hw.model) $(sysctl -n machdep.cpu.brand_string | tr ' ' '_') $(sw_vers -productVersion)"
swift scripts/measure/png-off-main.swift $size "$runs" idle
memory_pressure -l warn >/dev/null 2>&1 & mp=$!
trap 'kill "$mp" 2>/dev/null || true' EXIT
sleep 10
swift scripts/measure/png-off-main.swift $size "$runs" warn
