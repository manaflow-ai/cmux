#!/bin/bash
for d in .infra0 .infra .infra2; do
  echo "=== $d"
  python3 $d/run_guards.py --cmux . --jobs 8 --timeout 600 --only $(cat .infra-files.txt) > /tmp/guards-$d.log 2>&1
  grep -E "guard files passed" /tmp/guards-$d.log
  grep -E "^(FAIL|ERROR):|Error:|^tests/.*(FAIL|red)" /tmp/guards-$d.log | sort | uniq -c | sort -rn | head -150 | cut -c1-300
done
