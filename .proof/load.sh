set -o pipefail
uname -a; N=$(nproc 2>/dev/null || sysctl -n hw.ncpu); echo cpus=$N
hogs=""
for i in $(seq $((N*3))); do timeout 1200 yes >/dev/null 2>&1 & hogs="$hogs $!"; done
fails=0
for r in $(seq 20); do
  pids=""
  for j in $(seq 6); do python3 -I tests/test_ci_test_deadline.py ProcessTests.test_a_cancel_of_the_watchdog_reaches_the_test_process > /tmp/tdl.$r.$j.log 2>&1 & pids="$pids $!"; done
  for p in $pids; do wait $p || fails=$((fails+1)); done
  echo "round $r fails=$fails"
done
grep -h -B2 -A3 -E "Error|Timeout|assert" /tmp/tdl.*.log | head -40
kill $hogs 2>/dev/null || true
echo TOTAL_FAILS=$fails
[ "$fails" -eq 0 ]
