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
export ACPMUX_TEST_DISK_FAULT_FILE=/tmp/diag-disk.$$
for mode in quiet cpu slowsync; do
  # Load stays on two cores of this job, and slow syncs are the in-process fault: nothing shared is loaded.
  pin=(); rm -f "$ACPMUX_TEST_DISK_FAULT_FILE"
  case $mode in
    cpu) pin=(taskset -c "$cpus"); for _ in 1 2 3 4 5 6 7 8; do taskset -c "$cpus" bash -c 'while :; do :; done' & pids+=($!); done ;;
    slowsync) echo "slow-fsync 1500" > "$ACPMUX_TEST_DISK_FAULT_FILE" ;;
  esac
  ok=0 bad=0
  for i in $(seq "$n"); do
    export ACPMUX_HOME="$(mktemp -d /tmp/acpmux-home.XXXXXX)" ACPMUX_SOCKET=""
    s=$(date +%s.%N)
    if timeout 300 ${pin[@]+"${pin[@]}"} "$bin" "$@" --nocapture > run.log 2>&1; then ok=$((ok+1)); r=ok; else bad=$((bad+1)); r=FAIL; fi
    echo "RUN $mode $i $r $(python3 -c "import time;print(round(time.time()-$s,1))")s load=$(cut -d' ' -f1 /proc/loadavg)"
    rm -rf "$ACPMUX_HOME"
    grep -E "DIAG|panicked|timeout: |assertion|threads grew|daemon threads:" run.log | cut -c1-900 | sort | uniq -c | head -40
  done
  echo "TOTAL $mode ok=$ok fail=$bad"
  stopload
done
