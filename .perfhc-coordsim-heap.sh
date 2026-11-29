set -u
out="${FAST_CHECKS_OUT:-/tmp/cs-out}"; mkdir -p "$out/heap"
root=$(git rev-parse --show-toplevel)
bash scripts/measure/coord-sim-linux.sh build-only
tgt=$(cd cmux-tui && cargo metadata --locked --no-deps --format-version 1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')
acp="$tgt/release/acpmux"
( bash scripts/measure/coord-sim-linux.sh fanin=0 > "$out/coord-sim.out" 2>&1; echo $? > "$out/cs.rc" ) &
sock=""
for i in $(seq 1 600); do sock=$(ls -t ${TMPDIR:-/tmp}/cs-*.sock 2>/dev/null | head -1); [ -n "$sock" ] && break; sleep 0.5; done
echo "socket: $sock"
sleep 5
dpid=$(pgrep -f "acpmux daemon run" | head -1)
export ACPMUX_HOME=$(tr '\0' '\n' < /proc/$dpid/environ | sed -n 's/^ACPMUX_HOME=//p')
export ACPMUX_SOCKET=$(tr '\0' '\n' < /proc/$dpid/environ | sed -n 's/^ACPMUX_SOCKET=//p')
echo "daemon $dpid home $ACPMUX_HOME socket $ACPMUX_SOCKET"
"$acp" daemon heap-dump --start 32768 --top 5 > "$out/heap/start.txt" 2>&1
for t in 60 120 180 240 290; do
  sleep 58
  "$acp" daemon heap-dump --top 40 > "$out/heap/t$t.txt" 2>&1
  pid=$(pgrep -f "acpmux daemon run" | head -1); [ -n "$pid" ] && grep -E "VmRSS|RssAnon|RssFile|RssShmem" /proc/$pid/status > "$out/heap/t$t.status" 2>&1
done
wait
tail -c 4000 "$out/coord-sim.out"
for f in "$out"/heap/t*.txt; do echo "== $f"; head -60 "$f"; done
