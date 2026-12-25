#!/usr/bin/env bash
# rust-crate-passes.sh: where one workspace crate's rustc time goes (frontend passes, macro expansion size).
# Builds the crate's dependencies once (dev profile, no compiler cache), then recompiles only CRATE's lib with
# -Ztime-passes and -Zmacro-stats (RUSTC_BOOTSTRAP=1 on the pinned stable toolchain) and prints
# `RUST-PASS <crate> <pass> <seconds>` for the slowest passes and `RUST-MACRO <crate> ...` for the biggest
# macro expansions. Raw rustc output for each crate goes to $FAST_CHECKS_OUT/<crate>-passes.log.
# Needs the ghostty-next submodule (fetched here when missing).
# SELF_PROFILE=1 also records rustc -Zself-profile and prints the top queries (RUST-QUERY lines; installs measureme summarize).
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
  if [ -n "${SELF_PROFILE:-}" ]; then
    # rustc's self-profile, summarized by measureme's `summarize` (query-level times, e.g. which coherence query).
    # Installed from outside the workspace, with this script's target dir and RUSTC_BOOTSTRAP unset, so the
    # workspace's .cargo/config and toolchain pin do not apply to it; lints are capped, since a host-wide -D warnings
    # turns measureme's own warnings into errors.
    if ! command -v summarize >/dev/null; then
      (cd / && env -u CARGO_TARGET_DIR -u RUSTC_BOOTSTRAP -u CARGO_ENCODED_RUSTFLAGS RUSTFLAGS=--cap-lints=warn cargo install -q --locked --root "$OUT/.tools" \
        --git https://github.com/rust-lang/measureme --tag "${MEASUREME_TAG:-12.0.1}" summarize) >"$OUT/summarize-install.log" 2>&1 \
        || { echo "summarize install failed:"; grep -E '^error' -A12 "$OUT/summarize-install.log" | head -40; exit 3; }
      export PATH="$OUT/.tools/bin:$PATH"
    fi
    prof="$OUT/$c-self-profile"; rm -rf "$prof"; mkdir -p "$prof"
    touch "$(cargo metadata --no-deps --format-version 1 | python3 -c "import json,sys;print([p['manifest_path'] for p in json.load(sys.stdin)['packages'] if p['name']=='$c'][0])")"
    cargo rustc -p "$c" --lib -- -Zself-profile="$prof" -Zself-profile-events=default >/dev/null 2>&1
    f=$(ls "$prof"/*.mm_profdata 2>/dev/null | head -1)
    if [ -n "$f" ]; then
      summarize summarize "${f%.mm_profdata}" >"$OUT/$c-queries.txt" 2>&1
      # Table rows only (no separators); the slowest 40, then every coherence/impl query wherever it ranks.
      grep -E '^\| [a-z_]' "$OUT/$c-queries.txt" | head -40 | sed "s/^/RUST-QUERY $c /"
      grep -E '^\| [a-z_]*(coheren|impl|overlap|orphan)[a-z_]* ' "$OUT/$c-queries.txt" | sed "s/^/RUST-COHERENCE $c /"
    fi
  fi
done
rm -rf "$CARGO_TARGET_DIR"
