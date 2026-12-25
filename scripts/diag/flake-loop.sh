#!/usr/bin/env bash
# Temporary: loop the named daemon tests quiet, under CPU load, and under disk-sync load.
set -uo pipefail
pkg="$1" test="$2" n="$3"; shift 3
root="$PWD"; cd cmux-tui
export TMPDIR=/tmp CMUX_GHOSTTY_SRC="" GHOSTTY_ZIG_SOURCE=ghostty-next CARGO_INCREMENTAL=0 CARGO_NET_RETRY=10
"$root/scripts/ci/cmux-tui-test-target.sh" restore || true
cargo test --profile fast-test --locked -p "$pkg" --test "$test" --no-run --message-format=json 2>build.err \
  | python3 -c 'import json,sys
for l in sys.stdin:
    try: d=json.loads(l)
    except ValueError: continue
    if d.get("executable") and d.get("target",{}).get("name")==sys.argv[1]: print(d["executable"])' "$test" > bin.txt
bin="$(tail -1 bin.txt)"; [ -x "$bin" ] || { tail -60 build.err; echo "BUILD FAILED"; exit 2; }
cd "crates/$pkg"
echo "HOST cpus=$(nproc) load=$(cut -d' ' -f1-3 /proc/loadavg) tmpfs=$(stat -f -c %T /tmp)"
pids=(); stopload(){ for p in "${pids[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done; wait 2>/dev/null; pids=(); }
trap stopload EXIT
cpus="$(python3 -c 'import os;c=sorted(os.sched_getaffinity(0));print(",".join(map(str,c[-2:])))')"
cc -shared -fPIC -O1 -o /tmp/diag-slowsync.$$.so "$root/scripts/diag/slowsync.c" -ldl || exit 2
for mode in ${DIAG_MODES:-quiet cpu sync300 sync1500}; do
  # Load stays on two cores of this job, and slow syncs are delayed in this job's processes only.
  pin=(); unset LD_PRELOAD DIAG_SYNC_MS DIAG_SYNC_LOG
  case $mode in
    cpu) pin=(taskset -c "$cpus"); for _ in 1 2 3 4 5 6 7 8; do taskset -c "$cpus" bash -c 'while :; do :; done' & pids+=($!); done ;;
    sync*) pre=(env LD_PRELOAD=/tmp/diag-slowsync.$$.so DIAG_SYNC_MS="${mode#sync}" DIAG_SYNC_LOG=/tmp/diag-sync.$$.log) ;;
  esac
  [[ $mode == sync* ]] || pre=()
  ok=0 bad=0
  for i in $(seq "$n"); do
    export ACPMUX_HOME="$(mktemp -d /tmp/acpmux-home.XXXXXX)" ACPMUX_SOCKET=""
    rm -f /tmp/diag-sync.$$.log; s=$(date +%s.%N)
    if timeout 900 ${pin[@]+"${pin[@]}"} ${pre[@]+"${pre[@]}"} "$bin" "$@" --nocapture > run.log 2>&1; then ok=$((ok+1)); r=ok; else bad=$((bad+1)); r=FAIL; fi
    echo "RUN $mode $i $r $(python3 -c "import time;print(round(time.time()-$s,1))")s load=$(cut -d' ' -f1 /proc/loadavg)"
    [ -e /tmp/diag-skip.log ] && { sed "s/^/DIAG /" /tmp/diag-skip.log | sort | uniq -c; rm -f /tmp/diag-skip.log; }
    rm -rf "$ACPMUX_HOME"
    grep -E "DIAG|panicked|timeout: |assertion|threads grew|daemon threads:" run.log | cut -c1-900 | sort | uniq -c | head -${DIAG_LINES:-40}
    if [[ $mode == sync* && $i == 1 ]]; then echo "SYNCS $(wc -l < /tmp/diag-sync.$$.log)"; sed -E 's/[0-9a-f]{8}-[0-9a-f-]{27}/UUID/g' /tmp/diag-sync.$$.log | head -60; fi
  done
  echo "TOTAL $mode ok=$ok fail=$bad"
  stopload
done
