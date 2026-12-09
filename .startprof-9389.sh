#!/bin/bash
set -uo pipefail
cd cmux-tui
if ! cargo build --locked --profile gate -p acpmux --bin acpmux >/tmp/sp-build.log 2>&1; then echo BUILD-FAILED; tail -40 /tmp/sp-build.log; exit 1; fi
B=$(cargo build --locked --profile gate -p acpmux --bin acpmux --message-format=json 2>/dev/null | python3 -c "import sys,json
for l in sys.stdin:
  m=json.loads(l)
  if m.get('executable'): print(m['executable'])" | tail -1); echo BIN=$B; ls -la "$B"; file "$B" | cut -c1-200
export HOME=$(mktemp -d)
python3 - "$B" <<'PY'
import subprocess, sys, time, statistics as st
b = sys.argv[1]
for argv in (["/bin/true"], [b, "--version"], [b, "--help"], [b, "ls", "--json"]):
    xs = []
    for _ in range(200):
        t = time.perf_counter(); subprocess.run(argv, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); xs.append((time.perf_counter()-t)*1000)
    xs.sort(); print("TIME", argv[-1], "p50 %.2f p90 %.2f p99 %.2f ms" % (xs[100], xs[180], xs[198]))
PY
command -v perf >/dev/null && perf stat -r 100 -e task-clock,page-faults,context-switches "$B" --version 2>&1 >/dev/null | tail -12
size -A "$B" | sort -k2 -n | tail -8; ldd "$B"; LD_DEBUG=statistics "$B" --version 2>&1 >/dev/null | head -12
command -v strace >/dev/null && strace -f -c "$B" --version 2>&1 >/dev/null | head -25
command -v strace >/dev/null && strace -f -tt -e trace=execve,clone,clone3,openat,mmap,read,futex "$B" --version 2>&1 >/dev/null | head -60
if command -v perf >/dev/null; then
  perf record -q -F 20000 -g -o /tmp/sp.data -- bash -c "for i in \$(seq 300); do $B --version; done" >/dev/null 2>&1
  perf report -i /tmp/sp.data --stdio --no-children --comm acpmux --sort sym 2>/dev/null | grep -v "^$" | grep -E "^ +[0-9]" | head -40
fi
echo SP-DONE
