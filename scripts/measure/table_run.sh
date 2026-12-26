#!/usr/bin/env bash
# proof only: table_run.sh build ARM OUT | mem ROOT ROUND | speed ROOT ROUNDS
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"; T="${RUNNER_TEMP:-/tmp}"; ulimit -n 65536 || true
export CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 CARGO_INCREMENTAL=0
echo "TABLE thp=$(cat /sys/kernel/mm/transparent_hugepage/enabled) kernel=$(uname -r) cpu=$(nproc)"
arms=(mi332 mi332-nothp mi373-nothp glibc jemalloc)
prep() { chmod +x "$1"/*/*; mkdir -p "$1/mi332-nothp"; for f in acpmux cmux-tui; do printf '#!/bin/sh\nexec env MIMALLOC_ALLOW_THP=0 "%s" "$@"\n' "$1/mi332/$f" > "$1/mi332-nothp/$f"; chmod +x "$1/mi332-nothp/$f"; done; }
case "$1" in
build)
  case "$2" in
    glibc) x=() ;; mi332) x=(musl=1) ;;
    mi373-nothp) x=(musl=1); python3 scripts/measure/mi373_patch.py || exit 1; sed -i 's/ --locked / /g' scripts/measure/infinite-items-linux.sh ;;
    jemalloc) x=(musl=1); python3 scripts/measure/alloc_patch.py jemalloc || exit 1; sed -i 's/ --locked / /g' scripts/measure/infinite-items-linux.sh ;;
  esac
  scripts/measure/infinite-items-linux.sh build-only ${x[@]+"${x[@]}"} > "$T/b.log" 2>&1 || { tail -70 "$T/b.log"; exit 1; }
  b="$(sed -n 's/^INFINITE-BUILD .*bin=//p' "$T/b.log" | tail -1)"; mkdir -p "$3/$2"; cp "$b/acpmux" "$b/cmux-tui" "$b/cmux-tui-host" "$3/$2/"
  strip "$3/$2"/*; for f in acpmux cmux-tui cmux-tui-host; do echo "TABLE size $2 $f $(stat -c %s "$3/$2/$f")"; done
  grep -A1 -E 'name = "(lib)?mimalloc(-sys)?"' cmux-tui/Cargo.lock | tr '\n' ' '; echo ;;
mem)
  python3 scripts/measure/alloc_patch.py harness || exit 1; prep "$2"; export JE_STATS="$T/je"
  for a in "${arms[@]}"; do ( python3 scripts/measure/infinite-items.py --acpmux "$2/$a/acpmux" --tui "$2/$a/cmux-tui" --counts 50,200 --days 10 > "$T/$a.log" 2>&1; grep -E "SELF-|INFINITE-ERRORS|Traceback|mb_per_item" "$T/$a.log" | sed "s/^/MEM $a r$3 /" > "$T/$a.out" ) & done; wait
  cat "$T"/*.out ;;
speed) prep "$2"; python3 scripts/measure/alloc_speed.py "$2" "$3" "${arms[@]}" 2>"$T/err" || tail -30 "$T/err" ;;
esac
