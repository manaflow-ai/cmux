#!/usr/bin/env bash
# The acpmux daemon's heap under the agent pane's load, one dimension added at a time (cmux-session-cost-constant
# p7d). Builds acpmux (gate profile, opt-level 3, no LTO) at HEAD, then runs scripts/measure/acpmux-reconnect-heap.py
# once per configuration in parallel, each its own daemon(s): RSS lines, a RESULT line (RSS growth MB/h by a fit
# after the first minute, calls, daemon CPU) and the sampled heap profile's top stacks (HEAP lines).
# usage: acpmux-reconnect-heap.sh [secs=600] [rate=65536] [configs="base,live base,live,tail base,live,peer base,live,slow"]
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
secs=600; rate=65536; configs="base,live base,live,tail base,live,peer base,live,slow"
for arg in "$@"; do case "$arg" in secs=*) secs="${arg#secs=}" ;; rate=*) rate="${arg#rate=}" ;; configs=*) configs="${arg#configs=}" ;; esac; done
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
(cd cmux-tui && CARGO_PROFILE_GATE_DEBUG=line-tables-only cargo build --locked --profile gate -p acpmux --bin acpmux 2>&1 | tail -n 2)
target="$(cd cmux-tui && cargo metadata --locked --no-deps --format-version 1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
fake="$root/cmux-tui/crates/acpmux/tests/fake_agent.py"
base="$(mktemp -d /tmp/acpmux-heap.XXXXXX)"
pids=()
for c in $configs; do
  w="$base/${c//,/-}"; mkdir -m 700 "$w"
  python3 -I scripts/measure/acpmux-reconnect-heap.py "$target/gate/acpmux" "$fake" "$w" "$secs" "$rate" "$c" >"$w/out.log" 2>&1 &
  pids+=($!)
done
for p in "${pids[@]}"; do wait "$p" || true; done
for c in $configs; do
  w="$base/${c//,/-}"
  echo "=== $c"
  grep -E '^(LIVE|PEER)' "$w/out.log" || true
  grep '^RSS' "$w/out.log" | awk 'NR%6==1' || true
  grep -E '^(RESULT|HEAP)' "$w/out.log" || tail -n 30 "$w/out.log"
  tail -n 5 "$w/main/daemon.err" 2>/dev/null || true
done
