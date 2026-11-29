#!/usr/bin/env bash
# What it measures: cmux processes, total RSS and CPU seconds for N Cloud machine links, 15 s after they open,
# before (one `carrier supervise` per machine, each with its `carrier serve` child) and after (one
# `carrier supervise-hub` with N opens, serves in its process). No real VM: the API URL is unreachable, so
# each serve sits where an idle link does. Run: cmux-ci test --setup rust -- "N=90 bash scripts/measure/carrier-processes.sh"
set -u
N=${N:-90}
cd cmux-tui
cargo build -q --release -p cmux-tui 2>&1 | tail -3
BIN=$(pwd)/target/release/cmux-tui
[ -x "$BIN" ] || BIN=$(ls -1 target/release/cmux-tui* 2>/dev/null | head -1)
export CMUX_CLOUD_API_URL=http://127.0.0.1:9 CMUX_CLOUD_ACCESS_TOKEN=bench CMUX_CLOUD_TEAM=bench
W=$(mktemp -d); export CMUX_TUI_STATE_DIR=$W/state
sample() { # $1 label, $2 root pid(s)
  sleep 15
  local pids; pids=$(for p in $2; do echo $p; pgrep -P $p; for c in $(pgrep -P $p); do pgrep -P $c; done; done | sort -u)
  local n=0 rss=0 cpu=0
  for p in $pids; do read r c < <(ps -o rss=,time= -p $p | awk '{split($2,t,":"); s=0; for(i=1;i<=length(t);i++) s=s*60+t[i]; print $1, s}') || continue; n=$((n+1)); rss=$((rss+r)); cpu=$(echo "$cpu+$c"|bc); done
  ps -o pid=,args= -p $(echo $pids | tr ' ' ',') | awk '{print $3,$4}' | sort | uniq -c | sed "s/^/[$1] /"
  echo "RESULT $1 N=$N procs=$n rss_mb=$((rss/1024)) cpu_s=$cpu"
}
# before
roots=""
for i in $(seq 1 $N); do
  mkfifo $W/in$i; (sleep 3600 > $W/in$i) & 
  CMUX_CARRIER_SUPERVISE_HUB=0 $BIN carrier supervise --machine vm_bench$i --socket $W/cmux-link-b$i.sock < $W/in$i 2>/dev/null &
  roots="$roots $!"
done
sample before "$roots"
kill $roots 2>/dev/null; sleep 3; pkill -P $$ sleep 2>/dev/null
for r in $roots; do pkill -9 -P $r 2>/dev/null; done; sleep 1
# after
mkfifo $W/hub; (for i in $(seq 1 $N); do echo "{\"open\":\"s$i\",\"machine\":\"vm_bench$i\",\"socket\":\"$W/cmux-link-h$i.sock\"}"; done; sleep 3600) > $W/hub &
$BIN carrier supervise-hub < $W/hub 2>$W/hub.err &
hub=$!
sample after "$hub"
head -c 600 $W/hub.err; echo
kill $hub; sleep 2; pkill -9 -P $hub 2>/dev/null; true
