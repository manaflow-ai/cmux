#!/usr/bin/env bash
# Same-host A/B of the acpmux per-session slope. Builds acpmux at HEAD (A) and with PATCH applied (B), then runs
# scripts/measure/acpmux-session-slope-linux.sh alternately (A B A B ...) on this one host, so the gap between two
# runners (which moved a 25-session reading from 18.7% to 34% for the same code) cancels out. Order alternates
# each round (A B, then B A) so a drift across the job does not favour one side.
#
# usage: acpmux-ab-same-host.sh patch=PATH [rounds=3] [slope args: ns=1,5,25 seconds=90 claude=1000 ...]
# A patch that reverts a change measures what that change saves: B is "without it".
# Prints AB-SUMMARY with each variant's daemon CPU seconds per session count, its mean, and B-A; with the slope
# script's count=1 (default) also its user-space instructions and instructions per event or reader op, which a
# loaded host moves far less than CPU seconds.
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
patch=""; rounds=3; rest=()
for arg in "$@"; do case "$arg" in
  patch=*) patch="${arg#patch=}" ;; rounds=*) rounds="${arg#rounds=}" ;; *) rest+=("$arg") ;;
esac; done
[ -f "$patch" ] || { echo "AB: patch=PATH needed" >&2; exit 2; }
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
out="$(mktemp -d /tmp/acpmux-ab.XXXXXX)"
build() {
  (cd cmux-tui && CARGO_PROFILE_RELEASE_DEBUG=line-tables-only RUSTFLAGS="${RUSTFLAGS:-} -C force-frame-pointers=yes" \
    cargo build --locked --release -p acpmux --bin acpmux 2>&1 | tail -n 2)
}
target="$(cd cmux-tui && cargo metadata --locked --no-deps --format-version 1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
build; cp "$target/release/acpmux" "$out/acpmux-A"
git apply "$patch"
trap 'git apply -R "$patch" 2>/dev/null || true' EXIT
build; cp "$target/release/acpmux" "$out/acpmux-B"
git apply -R "$patch"; trap - EXIT
: >"$out/rows.tsv"
for r in $(seq 1 "$rounds"); do
  if (( r % 2 )); then order="A B"; else order="B A"; fi
  for v in $order; do
    echo "AB round=$r variant=$v"
    bash scripts/measure/acpmux-session-slope-linux.sh acpmux_bin="$out/acpmux-$v" ${rest[@]+"${rest[@]}"} >"$out/run-$v-$r.log" 2>&1 || true
    sed -E "s/^(SLOPE(-FIT)?) /\1 [$v r$r] /" "$out/run-$v-$r.log" | grep -E '^SLOPE|error' || true
    sed -n 's/^SLOPE {/{/p' "$out/run-$v-$r.log" | sed "s/^/$v\t$r\t/" >>"$out/rows.tsv"
  done
done
python3 -I - "$out/rows.tsv" <<'PY'
import json, sys, collections, statistics
rows = collections.defaultdict(list)
extra = collections.defaultdict(list)
for line in open(sys.argv[1]):
    v, r, js = line.rstrip("\n").split("\t", 2)
    d = json.loads(js)
    # daemon_cpu_s is the sampled /proc reading; run_json_cpu_s is coord-sim's own, kept when sampling missed.
    cpu = d.get("daemon_cpu_s") or d.get("run_json_cpu_s")
    if cpu: rows[(v, d["n"])].append(float(cpu))
    for k in ("instructions_u", "minstr_per_op"):
        if d.get(k) is not None: extra[(k, v, d["n"])].append(float(d[k]))
def side(a, b, digits):
    ma = statistics.mean(a) if a else None
    mb = statistics.mean(b) if b else None
    return {"A": a, "B": b, "A_mean": ma and round(ma, digits), "B_mean": mb and round(mb, digits),
            "B_minus_A_pct": round(100 * (mb - ma) / ma, 1) if ma and mb else None,
            # Rounds where A used less than B, pairing round i of A with round i of B.
            "A_wins": sum(1 for x, y in zip(a, b) if x < y), "rounds": min(len(a), len(b))}
summary = {}
for n in sorted({n for _, n in rows}):
    summary[n] = side(rows.get(("A", n), []), rows.get(("B", n), []), 2)
    for k, digits in (("instructions_u", 0), ("minstr_per_op", 4)):
        a, b = extra.get((k, "A", n), []), extra.get((k, "B", n), [])
        if a or b: summary[n][k] = side(a, b, digits)
print("AB-SUMMARY", json.dumps(summary), flush=True)
PY
