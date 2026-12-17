#!/usr/bin/env bash
# Repro: chat_size_sweep 1M baseline; samples stacks of any acpmux daemon that is stopping.
set -uo pipefail
out="${ARTIFACT_DIR:-$PWD/stophang-out}"; mkdir -p "$out"
command -v gdb >/dev/null || sudo -n apt-get install -y -qq gdb >/dev/null 2>&1 || true
echo "gdb: $(command -v gdb || echo none)"
cd cmux-tui
cargo test -p acpmux --release --test god_daemon --no-run 2>&1 | tail -3
(
  while sleep 1; do
    for pid in $(pgrep -f "daemon run --log" || true); do
      log=$(readlink /proc/$pid/fd/1 2>/dev/null) || continue
      tail -c 4000 "$log" 2>/dev/null | grep -q "stopping: SIGTERM" || continue
      last=$(tail -n 3 "$log" | grep -c "stopping: SIGTERM")
      ts=$(date -u +%H:%M:%S)
      { echo "=== $ts pid $pid"; for t in /proc/$pid/task/*; do echo "$(cat $t/comm 2>/dev/null) $(cat $t/wchan 2>/dev/null) $(awk "{print \$3}" $t/stat 2>/dev/null)"; done; } >> "$out/wchan-$pid.txt"
      if command -v gdb >/dev/null && [ "$last" -gt 0 ]; then
        sudo -n gdb -p "$pid" -batch -ex "thread apply all bt 30" >> "$out/gdb-$pid-$ts.txt" 2>&1 || gdb -p "$pid" -batch -ex "thread apply all bt 30" >> "$out/gdb-$pid-$ts.txt" 2>&1
      fi
    done
  done
) &
sampler=$!
ACPMUX_CHAT_SIZES=1M ACPMUX_GOD_DAEMON_LOG="info,acpmux=debug" cargo test -p acpmux --release --test god_daemon chat_size_sweep -- --ignored --nocapture --test-threads=1 > "$out/test.log" 2>&1
status=$?
kill $sampler 2>/dev/null
grep -n "did not stop\|test result\|panicked" "$out/test.log" | head
find /tmp "$PWD" -name daemon.log -path "*size-1M*" -newer "$out" 2>/dev/null | while read f; do cp "$f" "$out/$(echo "$f" | tr / _)"; done
ls -la "$out" | head -40
exit $status
