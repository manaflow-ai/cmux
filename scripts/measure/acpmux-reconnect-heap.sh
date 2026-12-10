#!/usr/bin/env bash
# The acpmux daemon's heap under the agent pane's call mix (cmux-session-cost-constant p7d): reconnect +
# initialize + status + an events page in a loop on 6 clients, 2 status pollers. Builds acpmux (gate profile,
# opt-level 3, no LTO) at HEAD, runs scripts/measure/acpmux-reconnect-heap.py for secs= seconds with the sampled
# heap profile on (rate=), and prints RSS lines, a RESULT line (RSS growth MB/h by a fit after the first minute,
# calls, daemon CPU) and the heap profile's top sites (HEAP lines).
# usage: acpmux-reconnect-heap.sh [secs=600] [rate=65536]
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
secs=600; rate=65536
for arg in "$@"; do case "$arg" in secs=*) secs="${arg#secs=}" ;; rate=*) rate="${arg#rate=}" ;; esac; done
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
(cd cmux-tui && CARGO_PROFILE_GATE_DEBUG=line-tables-only cargo build --locked --profile gate -p acpmux --bin acpmux 2>&1 | tail -n 2)
target="$(cd cmux-tui && cargo metadata --locked --no-deps --format-version 1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
work="$(mktemp -d /tmp/acpmux-heap.XXXXXX)"
# The daemon's home, socket and heap profile go on every exit (mktemp-trap.test.py); what the run found is on stdout.
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
python3 -I scripts/measure/acpmux-reconnect-heap.py "$target/gate/acpmux" "$work" "$secs" "$rate"
python3 -I - "$work/heap.json" <<'PY' || cat "$work/heap.json" | head -c 4000
import json, sys
d = json.load(open(sys.argv[1]))
for s in (d.get("stacks") or d.get("sites") or [])[:25]:
    print("HEAP", json.dumps(s)[:1500])
print("HEAP-META", json.dumps({k: v for k, v in d.items() if k not in ("stacks", "sites")})[:2000])
PY
