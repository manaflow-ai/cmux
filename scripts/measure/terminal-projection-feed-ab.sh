#!/usr/bin/env bash
# Same-host A/B of what the terminal projection costs per MiB of program output. Builds the
# cmux-terminal-projection bench binaries (tests/feed_throughput.rs, tests/instant_perf.rs) with the crate's
# src/ at base=REF (A) and as checked out (B), then runs them alternately on this one host (A B, then B A), so
# the host's load lands on both sides. feed_throughput prints the median of 7 runs per stream; this prints each
# round's line for both sides.
#
# usage: terminal-projection-feed-ab.sh [base=REF] [rounds=3]      (REF defaults to HEAD: the uncommitted change)
# Fleet: cmux-ci test --route fleet -- scripts/measure/terminal-projection-feed-ab.sh base=SHA  (a commit on origin)
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
base=HEAD; rounds=3
for arg in "$@"; do case "$arg" in
  base=*) base="${arg#base=}" ;; rounds=*) rounds="${arg#rounds=}" ;; *) echo "AB: unknown $arg" >&2; exit 2 ;;
esac; done
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
# The benches compare against Ghostty VT (a dev-dependency), built from the ghostty-next submodule.
[ -f ghostty-next/build.zig ] || git submodule update --init ghostty-next
export PATH="$HOME/.cargo/bin:$PATH"
crate=cmux-tui/crates/cmux-terminal-projection
out="$(mktemp -d /tmp/projection-ab.XXXXXX)"
cp -R "$crate/src" "$out/src-B"
restore() { rm -rf "$crate/src" && cp -R "$out/src-B" "$crate/src"; }
build() { # $1: A or B
  for t in feed_throughput instant_perf; do
    (cd cmux-tui && cargo test --locked --release -p cmux-terminal-projection --test "$t" --no-run \
      --message-format=short >/dev/null 2>"$out/build-$1-$t.log") || { tail -n 30 "$out/build-$1-$t.log" >&2; exit 1; }
    (cd cmux-tui && cargo test --locked --release -p cmux-terminal-projection --test "$t" --no-run \
      --message-format=json 2>/dev/null) | python3 -c '
import json, sys
for line in sys.stdin:
    try:
        m = json.loads(line)
    except ValueError:
        continue
    if m.get("reason") == "compiler-artifact" and m.get("executable") and m["target"]["name"] == sys.argv[1]:
        print(m["executable"])' "$t" | tail -n 1 | xargs -I{} cp {} "$out/$1-$t"
  done
}
# Limit the fetch only in a shallow checkout. A full clone must keep its history.
if ! git cat-file -e "$base^{commit}" 2>/dev/null; then
  remote=origin
  git remote get-url origin >/dev/null 2>&1 || remote=https://github.com/manaflow-ai/cmux.git
  if [[ "$(git rev-parse --is-shallow-repository)" == true ]]; then
    git fetch --no-recurse-submodules -q --depth 1 "$remote" "$base"
  else
    git fetch --no-recurse-submodules -q "$remote" "$base"
  fi
fi
base="$(git rev-parse "$base^{commit}" 2>/dev/null || git rev-parse FETCH_HEAD)"
build B
trap restore EXIT
rm -rf "$crate/src" && git archive "$base" "$crate/src" | tar -x -C "$root"
# git archive stamps files with the commit time, older than the build just made: cargo would call
# them fresh and reuse the B build as A. Fresh mtimes make it rebuild.
find "$crate/src" -type f -exec touch {} +
build A
restore; trap - EXIT
if cmp -s "$out/A-feed_throughput" "$out/B-feed_throughput"; then echo "AB: A and B built the same binary" >&2; exit 1; fi
echo "AB: base=$(git rev-parse --short "$base") head=working tree; $(nproc 2>/dev/null || sysctl -n hw.ncpu) cpus; $(uptime)"
for round in $(seq 1 "$rounds"); do
  order="A B"; [ $((round % 2)) -eq 0 ] && order="B A"
  for side in $order; do
    "$out/$side-feed_throughput" --ignored --nocapture 2>&1 | grep FEEDBENCH | sed "s/^/AB $side round$round /"
    "$out/$side-instant_perf" --nocapture 2>&1 | grep -E '^INSTANTPERF \{' | sed "s/^/AB $side round$round /" || true
  done
done
