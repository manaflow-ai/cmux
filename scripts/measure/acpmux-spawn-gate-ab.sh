#!/usr/bin/env bash
# Same-host A/B of the time from an acpmux daemon start to its first answered turn, idle and under CPU load
# (scripts/measure/acpmux-spawn-gate-bench.py). A: acpmux with cmux-tui/crates/acpmux at BASE (default HEAD~1);
# B: at HEAD. Both are debug builds of one checkout on this host; rounds alternate A B, B A.
#
# Run: cmux-ci test --ref SHA --not-tests -- bash -c 'set -o pipefail; scripts/measure/acpmux-spawn-gate-ab.sh [base=REV] [rounds=2] [reps=2] [load=2]'
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
base="HEAD~1"; rounds=2; reps=2; load=2
for arg in "$@"; do case "$arg" in
  base=*) base="${arg#base=}" ;; rounds=*) rounds="${arg#rounds=}" ;; reps=*) reps="${arg#reps=}" ;;
  load=*) load="${arg#load=}" ;; *) echo "unknown argument $arg" >&2; exit 2 ;;
esac; done
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
out="$(mktemp -d /tmp/acpmux-spawn-gate.XXXXXX)"
target="$(cd cmux-tui && cargo metadata --locked --no-deps --format-version 1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
build() { (cd cmux-tui && cargo build --locked -p acpmux --bin acpmux 2>&1 | tail -n 2); }
build; cp "$target/debug/acpmux" "$out/acpmux-B"
git fetch -q origin "$base" 2>/dev/null || true
trap 'git checkout -q HEAD -- cmux-tui/crates/acpmux' EXIT
git checkout -q "$base" -- cmux-tui/crates/acpmux
build; cp "$target/debug/acpmux" "$out/acpmux-A"
git checkout -q HEAD -- cmux-tui/crates/acpmux; trap - EXIT
echo "host: $(uname -sm), $(getconf _NPROCESSORS_ONLN) cores"
for r in $(seq 1 "$rounds"); do
  if (( r % 2 )); then order="A B"; else order="B A"; fi
  for v in $order; do
    python3 -I scripts/measure/acpmux-spawn-gate-bench.py --acpmux "$out/acpmux-$v" --label "$v" --reps "$reps" \
      --load-factor "$load" | tee -a "$out/rows.jsonl"
  done
done
python3 -I - "$out/rows.jsonl" <<'PY'
import json, sys, collections, statistics
rows = collections.defaultdict(list)
for line in open(sys.argv[1]):
    d = json.loads(line)
    rows[(d["label"], d["mode"], d["start"])].append(max(d["first_turn_s"]))
for key in sorted(rows):
    v = rows[key]
    print("SPAWN-GATE", *key, "slowest first turn s: median", round(statistics.median(v), 2), "max", max(v), "n", len(v))
PY
