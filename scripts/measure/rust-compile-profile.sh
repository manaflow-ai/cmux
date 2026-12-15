#!/usr/bin/env bash
# rust-compile-profile.sh: where cmux-tui Rust compile time goes, on one fleet host.
# Measures, in one fresh target dir with no compiler cache (RUSTC_WRAPPER unset):
#   clean   : cold `cargo build` of PACKAGE (default cmux-tui) in PROFILE (default dev)
#   noop    : the same build again, nothing changed
#   commit  : after an empty commit (what every new commit pays with a warm target/)
#   touch   : after a whitespace-free edit of LEAF (default crates/acpmux/src/lib.rs)
# Each phase prints a `RUST-COMPILE <phase> <seconds> <units-compiled>` line and the
# crates it compiled; cargo --timings HTML for each phase goes to $FAST_CHECKS_OUT.
# Needs the ghostty-next submodule (fetched here when missing). Leaves HEAD where it found it.
# Variants, from the environment: CARGO_INCREMENTAL and CARGO_PROFILE_* as cargo reads them; RCP_CONFIG, one cargo
# --config TOML line per line (e.g. profile.dev.package.cmux-tui-lib.opt-level=0); RCP_ZTHREADS=N adds rustc's
# parallel frontend to the crates in RCP_ZTHREADS_CRATES (default acpmux) through scripts/measure/rustc-zthreads.sh.
# Each phase also prints its slowest units (RUST-UNIT lines, from the --timings data).
# Run: cmux-ci test --not-tests --timeout 5400 --artifact /tmp/rcp -- bash scripts/measure/rust-compile-profile.sh [PROFILE] [PACKAGE] [LEAF]
set -uo pipefail
PROFILE=${1:-dev}; PACKAGE=${2:-cmux-tui}; LEAF=${3:-crates/acpmux/src/lib.rs}
OUT=${FAST_CHECKS_OUT:-/tmp/rust-compile-profile}; mkdir -p "$OUT"
root=$(git rev-parse --show-toplevel)
# ghostty-vt-sys builds libghostty-vt from the ghostty-next submodule; job trees arrive without it.
[ -f "$root/ghostty-next/build.zig" ] || git -C "$root" submodule update --init --depth 1 ghostty-next || { echo "no ghostty-next"; exit 2; }
cd "$root/cmux-tui"
echo "MACHINE $(uname -sm) cores=$(nproc 2>/dev/null || sysctl -n hw.ncpu) load=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || sysctl -n vm.loadavg) host=$(hostname -s)"
rustc -V; cargo -V
echo "env: RUSTC_WRAPPER=${RUSTC_WRAPPER:-} RUSTFLAGS=${RUSTFLAGS:-} CARGO_HOME=${CARGO_HOME:-} CARGO_INCREMENTAL=${CARGO_INCREMENTAL:-} linker=$(grep -rh 'linker\|link-arg' .cargo/config.toml ~/.cargo/config.toml 2>/dev/null | tr '\n' ' ')"
export CARGO_TARGET_DIR="$root/target-rcp" RUSTC_WRAPPER= CARGO_BUILD_RUSTC_WRAPPER=
[ -n "${RCP_ZTHREADS:-}" ] && export RUSTC_WRAPPER="$root/scripts/measure/rustc-zthreads.sh" RCP_ZTHREADS RCP_ZTHREADS_CRATES
cfg=(); while IFS= read -r line; do [ -n "$line" ] && cfg+=(--config "$line"); done <<<"${RCP_CONFIG:-}"
echo "variant: RCP_ZTHREADS=${RCP_ZTHREADS:-} RCP_ZTHREADS_CRATES=${RCP_ZTHREADS_CRATES:-} config=${cfg[*]:-} $(env | grep -E '^CARGO_PROFILE_' | tr '\n' ' ')"
rm -rf "$CARGO_TARGET_DIR"
phase() {
  local name=$1 log="$OUT/$1.log" start end
  start=$(date +%s.%N)
  cargo build ${cfg[@]+"${cfg[@]}"} --profile "$PROFILE" --timings -p "$PACKAGE" >"$log" 2>&1; local rc=$?
  end=$(date +%s.%N)
  printf 'RUST-COMPILE %s %.1f units=%d rc=%d\n' "$name" "$(echo "$end - $start" | bc)" "$(grep -c '^ *Compiling ' "$log")" "$rc"
  grep -E '^ *Compiling ' "$log" | awk '{print $2}' | head -60 | tr '\n' ' '; echo
  cp "$CARGO_TARGET_DIR"/cargo-timings/cargo-timing.html "$OUT/$name-timing.html" 2>/dev/null
  python3 "$root/scripts/measure/timing-units.py" "$name" "$OUT/$name-timing.html" 8 2>/dev/null
  [ $rc -eq 0 ] || tail -30 "$log"
}
cargo fetch -q
phase clean
phase noop
git -c user.name=m -c user.email=m@m -c core.hooksPath=/dev/null commit -q --allow-empty --no-verify -m measure && { phase commit; git reset -q --soft HEAD~1; }
echo "// rust-compile-profile $(date +%s)" >> "$LEAF" && phase touch
git checkout -q -- "$LEAF"
du -sh "$CARGO_TARGET_DIR" 2>/dev/null
rm -rf "$CARGO_TARGET_DIR"
