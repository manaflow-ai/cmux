set -o pipefail
q=$(cut -d' ' -f1 /sys/fs/cgroup/cpu.max 2>/dev/null); p=$(cut -d' ' -f2 /sys/fs/cgroup/cpu.max 2>/dev/null)
if [ -n "$q" ] && [ "$q" != max ]; then cores=$(( q / p )); else cores=$(nproc); fi
hogn=$((cores*${HOGS_PER_CORE:-12})); echo "cores=$cores hogs=$hogn"
hogs=""
for i in $(seq $hogn); do timeout 1500 yes >/dev/null 2>&1 & hogs="$hogs $!"; done
fails=0
for r in $(seq 20); do
  pids=""; t0=$(date +%s)
  for j in $(seq ${PAR:-2}); do nice -n 19 python3 -I tests/test_ci_test_deadline.py ProcessTests.test_a_cancel_of_the_watchdog_reaches_the_test_process > /tmp/ld.$r.$j.log 2>&1 & pids="$pids $!"; done
  rf=0; for p in $pids; do wait $p || rf=$((rf+1)); done
  fails=$((fails+rf)); echo "round $r: $rf failed ($(( $(date +%s) - t0 ))s)"
done
grep -h -E "TimeoutExpired|AssertionError|Ran 1 test" /tmp/ld.*.log | sort | uniq -c | head
kill $hogs 2>/dev/null || true
echo TOTAL_FAILS=$fails of $((20*${PAR:-2}))
[ "$fails" -eq 0 ]
