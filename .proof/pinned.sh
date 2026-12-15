# CPU starvation, not just load: each test runs at nice 19 pinned to one core that HOGS busy `yes` loops share.
set -o pipefail
q=$(cut -d' ' -f1 /sys/fs/cgroup/cpu.max 2>/dev/null); p=$(cut -d' ' -f2 /sys/fs/cgroup/cpu.max 2>/dev/null)
if [ -n "$q" ] && [ "$q" != max ]; then quota=$(( q / p )); else quota=$(nproc); fi
mapfile -t cpus < <(python3 -c 'import os; print("\n".join(map(str, sorted(os.sched_getaffinity(0)))))')
slots=$(( quota < 8 ? quota : 8 )); HOGS=${HOGS:-4}; RUNS=${RUNS:-20}
echo "quota=$quota cpus=${#cpus[@]} slots=$slots hogs/slot=$HOGS runs=$RUNS"
hogs=""
for s in $(seq 0 $((slots-1))); do for h in $(seq $HOGS); do taskset -c ${cpus[$s]} timeout 1700 yes >/dev/null 2>&1 & hogs="$hogs $!"; done; done
fails=0; n=0
while [ $n -lt $RUNS ]; do
  pids=""; t0=$(date +%s); batch=0
  for s in $(seq 0 $((slots-1))); do
    [ $n -ge $RUNS ] && break
    n=$((n+1)); batch=$((batch+1))
    taskset -c ${cpus[$s]} nice -n 19 python3 -I tests/test_ci_test_deadline.py ProcessTests.test_a_cancel_of_the_watchdog_reaches_the_test_process > /tmp/pin.$n.log 2>&1 & pids="$pids $!"
  done
  bf=0; for p in $pids; do wait $p || bf=$((bf+1)); done
  fails=$((fails+bf)); echo "runs up to $n: $bf of $batch failed ($(( $(date +%s) - t0 ))s)"
done
grep -h -E "TimeoutExpired|AssertionError|^Ran 1 test" /tmp/pin.*.log | sed 's/Command.*timed/... timed/' | sort | uniq -c
kill $hogs 2>/dev/null || true
echo TOTAL_FAILS=$fails of $RUNS
[ "$fails" -eq 0 ]
