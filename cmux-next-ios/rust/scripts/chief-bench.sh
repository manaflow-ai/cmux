#!/usr/bin/env bash
# Chief over shaped links (link_chief_bench): one `CELL profile {json}` line per profile and policy.
# Run from the repo root. POLICIES (default "before trips deflate lanes"), RUNS (default 1),
# CELLS (a regex of profile names), CELL_LIMIT (seconds per run, default 240),
# EXTRA (more flags for every run, such as "--images 0").
set -uo pipefail
(cd cmux-next-ios/rust && cargo build --release -p cmux-mobile-link --features testing --example link_chief_bench 2>&1 | tail -3) || exit 1
bench="$(find cmux-next-ios/rust/target "${CARGO_TARGET_DIR:-/nonexistent}" -name link_chief_bench -path '*release/examples*' -type f 2>/dev/null | head -1)"
[ -x "$bench" ] || { echo "no bench binary"; exit 1; }
read -r -a policies <<<"${POLICIES:-before trips deflate lanes}"
read -r -a extra <<<"${EXTRA:-}"
cell() { # name flags...
  local name="$1"; shift
  [[ "$name" =~ ^(${CELLS:-.*})$ ]] || return 0
  for _ in $(seq 1 "${RUNS:-1}"); do
    for policy in "${policies[@]}"; do
      out="$(timeout "${CELL_LIMIT:-240}" "$bench" --policy "$policy" "$@" "${extra[@]}" 2>/tmp/chief-bench.err | tail -1)" || true
      [ -n "$out" ] || out="{\"policy\":\"$policy\",\"failed\":true}"
      echo "CELL $name $out" | tee -a "${OUT:-/dev/null}"
    done
  done
}
cell wifi          --row lan
cell cellular      --row turn --relay-rtt 60 --mbit 8
cell relay         --row turn-tls --relay-rtt 300 --mbit 1.5
# Measured on the street (2026-12-10): 65 ms over the relay, about 1.25 Mbit, a chat streaming 140 KB/s.
cell measured-bad  --row turn --relay-rtt 65 --mbit 1.25 --chat-kbs 140
cell measured-bad-loss2 --row turn --relay-rtt 65 --mbit 1.25 --chat-kbs 140 --loss 0.02
