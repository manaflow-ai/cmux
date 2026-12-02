#!/bin/bash
# Diagnostic: build the cli shard, run usage_first_read with a 15 min bound, dump thread stacks if it hangs.
set -uo pipefail
cd cmux-tui
source ../scripts/ci/cargo-mem-env.sh
export ACPMUX_TEST_SHARD=cli
cargo test --profile gate -p acpmux --lib --no-run 2>&1 | tail -3
cargo test --profile gate -p acpmux --lib v2_pr07b_usage_first_read -- --ignored --nocapture --test-threads=1 &
pid=$!
for i in $(seq 1 90); do sleep 10; kill -0 $pid 2>/dev/null || { wait $pid; echo "EXIT $?"; exit 0; }; done
echo "HUNG after 900 s; stacks:"
for t in $(pgrep -f 'deps/acpmux-.*usage_first_read'); do
  echo "pid $t"; top -b -H -n1 -p $t | head -20
  if command -v gdb >/dev/null; then gdb -p $t -batch -ex 'thread apply all bt 25' 2>/dev/null | grep -E '^#|^Thread' | head -300
  elif command -v eu-stack >/dev/null; then eu-stack -p $t | head -300
  else for k in /proc/$t/task/*; do echo "$k $(cat $k/comm) $(cat $k/wchan) $(awk '{print $3}' $k/stat)"; done; fi
done
kill $pid; exit 1
