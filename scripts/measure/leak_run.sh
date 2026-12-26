#!/usr/bin/env bash
# proof only: leak_run.sh N [isolate]
set -uo pipefail
n="$1"; T="${RUNNER_TEMP:-/tmp}"; cd "$(git rev-parse --show-toplevel)"; O="$T/leak"; mkdir -p "$O"
export CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 CARGO_INCREMENTAL=0 CARGO_PROFILE_RELEASE_DEBUG=line-tables-only
ulimit -n 65536 || true
python3 scripts/measure/alloc_patch.py harness || exit 1
sed -i 's/-p cmux-tui --bin cmux-tui --bin cmux-tui-host 2>&1/-p cmux-tui --bin cmux-tui --bin cmux-tui-host --features cmux-tui\/dhat-heap 2>\&1/' scripts/measure/infinite-items-linux.sh
scripts/measure/infinite-items-linux.sh build-only > "$T/b.log" 2>&1 || { tail -60 "$T/b.log"; exit 1; }
bin="$(sed -n 's/^INFINITE-BUILD .*bin=//p' "$T/b.log" | tail -1)"; echo "LEAK built at $SECONDS s head=$(git rev-parse HEAD)"
run() { # tag marks args...
  local t="$1" m="$2"; shift 2; mkdir -p "$O/$t"
  CMUX_TUI_DHAT_OUT="$O/$t/heap.json" CMUX_TUI_DHAT_MARKS=1 python3 scripts/measure/infinite-items.py --acpmux "$bin/acpmux" --tui "$bin/cmux-tui" \
    --counts "$n" --days 10 --window 5 --dhat-mark-days "$m" "$@" > "$O/$t/log" 2>&1; echo "LEAK $t rc=$? at $SECONDS s: $(ls "$O/$t" | tr '\n' ' ')"
  grep -E "SELF-PARTS" "$O/$t/log" | python3 -c '
import json,sys
print("LEAK '"$t"' cmux-tui anon MB by sample", [round(json.loads(l[11:])["cmux-tui"]["pss_anon"]) for l in sys.stdin])'
  grep -E "INFINITE-ERRORS|Traceback" "$O/$t/log" | cut -c1-300 | head -5
}
run a 2,10 & run b 10 & wait
python3 scripts/measure/leak_sites.py "$O/a/heap.1" "$O/b/heap.1" "$O/a/heap.2" 30 | sed "s/^/n=$n /"
if [ "${2:-}" = isolate ]; then
  pairs() { run "$1-a" 2,10 "${@:2}" & run "$1-b" 10 "${@:2}" & wait; echo "== only without $1"; python3 scripts/measure/leak_sites.py "$O/$1-a/heap.1" "$O/$1-b/heap.1" "$O/$1-a/heap.2" 6; }
  pairs switches --switches 0; pairs tabcycles --tab-cycles 0; pairs turns --working 0 --revisits 0
fi
for f in "$O"/*/; do rm -f "$f/heap.json"; done
