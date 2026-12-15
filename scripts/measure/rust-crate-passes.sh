#!/usr/bin/env bash
# rust-crate-passes.sh: where one workspace crate's rustc time goes (frontend passes, macro expansion size).
# Builds the crate's dependencies once (dev profile, no compiler cache), then recompiles only CRATE's lib with
# -Ztime-passes and -Zmacro-stats (RUSTC_BOOTSTRAP=1 on the pinned stable toolchain) and prints
# `RUST-PASS <crate> <pass> <seconds>` for the slowest passes and `RUST-MACRO <crate> ...` for the biggest
# macro expansions. Raw rustc output for each crate goes to $FAST_CHECKS_OUT/<crate>-passes.log.
# Needs the ghostty-next submodule (fetched here when missing).
# Run: cmux-ci test --not-tests --timeout 5400 --artifact /tmp/rp -- bash scripts/measure/rust-crate-passes.sh acpmux cmux-tui-lib cmux-tui-core
set -uo pipefail
CRATES=("${@:-acpmux}")
OUT=${FAST_CHECKS_OUT:-/tmp/rust-crate-passes}; mkdir -p "$OUT"
root=$(git rev-parse --show-toplevel)
[ -f "$root/ghostty-next/build.zig" ] || git -C "$root" submodule update --init --depth 1 ghostty-next || { echo "no ghostty-next"; exit 2; }
cd "$root/cmux-tui"
echo "MACHINE $(uname -sm) cores=$(nproc 2>/dev/null || sysctl -n hw.ncpu) load=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || sysctl -n vm.loadavg)"
rustc -V
export CARGO_TARGET_DIR="$root/target-rp" RUSTC_WRAPPER= CARGO_BUILD_RUSTC_WRAPPER= CARGO_INCREMENTAL=0 RUSTC_BOOTSTRAP=1
for c in "${CRATES[@]}"; do cargo build -q -p "$c" --lib 2>&1 | tail -3; done
for c in "${CRATES[@]}"; do
  log="$OUT/$c-passes.log"
  start=$(date +%s)
  cargo rustc -p "$c" --lib -- -Ztime-passes -Zmacro-stats >"$log" 2>&1
  echo "RUST-CRATE $c $(( $(date +%s) - start ))s rc=$?"
  grep -E '^time: ' "$log" | awk -v c="$c" '{t=$2; sub(/;.*/,"",t); n=$NF; print t, n}' | sort -rn | head -25 | while read -r t n; do echo "RUST-PASS $c $n $t"; done
  awk '/macro-stats/' "$log" | head -40 | sed "s/^/RUST-MACRO $c /"
done
rm -rf "$CARGO_TARGET_DIR"
