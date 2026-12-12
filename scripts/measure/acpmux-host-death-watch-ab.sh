#!/usr/bin/env bash
# Before/after of the acpmux agent-host death watch (cmux-tui/crates/acpmux/src/agent_host/wait.rs) under N
# live hosts, on one host with one harness: the example host_death_watch_load (from this checkout, so both sides
# run the same driver) is built against BASE's acpmux sources (before) and this checkout's (after), then run
# alternately ROUNDS times. Each run waits on every live host every second, as hub/hosts.rs does for a host whose
# link closed, and prints its own thread count and CPU% per second; this prints each run and AB-SUMMARY with
# the medians per side. Runs on Linux and macOS.
#
# usage: scripts/measure/acpmux-host-death-watch-ab.sh base=SHA [n=60] [seconds=60] [rounds=2] [round_ms=1000]
# CI:    cmux-ci run --os macos --class isolated --measurement --label measure \
#          --script scripts/measure/acpmux-host-death-watch-ab.sh --ref PR_HEAD_SHA --arg base=BASE_SHA --arg n=60
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
base=""; n=60; seconds=60; rounds=2; round_ms=1000
for arg in "$@"; do case "$arg" in
  base=*) base="${arg#base=}" ;; n=*) n="${arg#n=}" ;; seconds=*) seconds="${arg#seconds=}" ;;
  rounds=*) rounds="${arg#rounds=}" ;; round_ms=*) round_ms="${arg#round_ms=}" ;;
  *) echo "DEATHWATCH-AB: unknown argument $arg" >&2; exit 2 ;;
esac; done
[ -n "$base" ] || { echo "DEATHWATCH-AB: base=SHA needed" >&2; exit 2; }
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
# A CI step checkout is shallow and has no origin remote: fetch BASE from the public repo by URL then.
if ! git cat-file -e "$base^{commit}" 2>/dev/null; then
  remote=origin; git remote get-url origin >/dev/null 2>&1 || remote=https://github.com/manaflow-ai/cmux.git
  git fetch --no-recurse-submodules -q --depth=1 "$remote" "$base"
fi
src=cmux-tui/crates/acpmux/src
out="$(mktemp -d "${RUNNER_TEMP:-/tmp}/acpmux-deathwatch.XXXXXX")"
patch="$out/after.patch"
git diff "$base" HEAD -- "$src" >"$patch"
restore() { [ -s "$patch" ] && git apply -R --check "$patch" 2>/dev/null && git apply -R "$patch"; true; }
build() {
  (cd cmux-tui && cargo build --locked --release -p acpmux --example host_death_watch_load 2>&1 | tail -n 2)
}
target="$(cd cmux-tui && cargo metadata --locked --no-deps --format-version 1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
echo "DEATHWATCH-AB host: $(uname -sm) cpus=$(getconf _NPROCESSORS_ONLN) base=$base head=$(git rev-parse HEAD) n=$n seconds=$seconds"
build; cp "$target/release/examples/host_death_watch_load" "$out/after"
# Before: BASE's acpmux sources under the same example. The patch is only acpmux/src, so the example stays.
if [ -s "$patch" ]; then
  trap 'restore' EXIT
  git apply -R "$patch"
  build; cp "$target/release/examples/host_death_watch_load" "$out/before"
  git apply "$patch"; trap - EXIT
else
  echo "DEATHWATCH-AB: base and HEAD have the same $src" >&2; cp "$out/after" "$out/before"
fi
: >"$out/rows.tsv"
for r in $(seq 1 "$rounds"); do
  if (( r % 2 )); then order="before after"; else order="after before"; fi
  for v in $order; do
    line="$("$out/$v" "$out/hosts-$v-$r" "$n" "$seconds" "$round_ms" | grep '^DEATHWATCH ' || true)"
    echo "DEATHWATCH [$v r$r] ${line#DEATHWATCH }"
    [ -n "$line" ] && printf '%s\t%s\n' "$v" "${line#DEATHWATCH }" >>"$out/rows.tsv"
  done
done
python3 -I - "$out/rows.tsv" <<'PY'
import json, sys, statistics, collections
rows = collections.defaultdict(list)
for line in open(sys.argv[1]):
    v, js = line.rstrip("\n").split("\t", 1)
    rows[v].append(json.loads(js))
summary = {}
for v, rs in rows.items():
    summary[v] = {k: statistics.median(r[k] for r in rs) for k in
                  ("cpu_pct_median", "cpu_pct_p90", "threads_median", "threads_max", "deaths_seen", "deaths_ms")}
    summary[v]["runs"] = len(rs)
print("AB-SUMMARY", json.dumps(summary), flush=True)
PY
