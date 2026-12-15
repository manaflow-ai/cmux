set -o pipefail
N=$(nproc); echo cpus=$N
hogs=""
for i in $(seq $((N*3))); do timeout 1500 yes >/dev/null 2>&1 & hogs="$hogs $!"; done
fails=0
for r in $(seq 60); do
  pids=""
  for j in $(seq 16); do python3 -I .proof/diag.py > /tmp/diag.$r.$j.log 2>&1 & pids="$pids $!"; done
  for p in $pids; do wait $p || fails=$((fails+1)); done
done
grep -l MISS /tmp/diag.*.log | head -5 | xargs -r cat
grep -h "^ok" /tmp/diag.*.log | awk '{print $2}' | sort -n | tail -3
kill $hogs 2>/dev/null || true
echo TOTAL_FAILS=$fails of $((60*16))
[ "$fails" -eq 0 ]
