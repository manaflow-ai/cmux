#!/usr/bin/env bash
# The cmux-tui macOS CI build (clippy, then the whole workspace's test binaries) in three debug-info shapes and for one filter's crates, each once
# cold in a target directory of its own, one after the other on one Mac: seconds, the directory's size, the lowest free
# disk seen, and whether a failing test still names its file and line and its backtrace the frames.
#   cmux-ci run --class isolated --os macos --measurement --script scripts/measure/cmux-tui-test-build-size.sh --ref SHA
# Clippy runs in the first and the last arm only: its share is check metadata, which debug info does not change.
# Arguments: arms=full,lines,deps-none,one-filter (that order by default). Rows start with TUI-BUILD-SIZE.
set -uo pipefail
export LC_ALL=C
arms="full,lines,deps-none,one-filter"
for arg in "$@"; do case "${arg#--arg=}" in arms=*) arms="${arg#*arms=}" ;; *) echo "bad argument $arg" >&2; exit 2 ;; esac; done
root="$(git rev-parse --show-toplevel)"; cd "$root" || exit 2
git submodule update --init --depth 1 ghostty-next >/dev/null || { echo "no ghostty-next" >&2; exit 3; }
out="$root/.build/tui-build-size"; rm -rf "$out"; mkdir -p "$out"
probe="$root/cmux-tui/crates/cmux-theme-tokens/tests/zz_size_probe.rs"
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$out" "$probe"' EXIT; trap 'exit 143' TERM; trap 'exit 130' INT
printf '#[test]\nfn zz_size_probe_fails() {\n    let left = 1;\n    assert_eq!(left, 2, "probe");\n}\n' > "$probe"
export CARGO_INCREMENTAL=0 CMUX_GHOSTTY_SRC="" GHOSTTY_ZIG_SOURCE=ghostty-next RUSTC_WRAPPER= RUSTC_WORKSPACE_WRAPPER=
unset CARGO_PROFILE_DEV_DEBUG CARGO_PROFILE_TEST_DEBUG
cd cmux-tui || exit 2
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
free_gib() { df -Pk "$out" | awk 'NR==2{printf "%.1f", $4/1048576}'; }
echo "TUI-BUILD-SIZE tree $(git rev-parse HEAD) $(uname -sm) $(sysctl -n machdep.cpu.brand_string 2>/dev/null) $(getconf _NPROCESSORS_ONLN) cores free $(free_gib) GiB load $(sysctl -n vm.loadavg 2>/dev/null)"
rustc -V; cargo fetch --locked -q || exit 3
# build ARGS...: one cargo call; sets cpu to its user+system seconds (other work on the Mac moves the clock, hardly this).
# Under 22 GiB free the call is stopped: this never fills a Mac other jobs share.
cpu=0
build() {
  local TIMEFORMAT='%U %S' rc=0
  { time { cargo "$@" >"$out/build.log" 2>&1 & c=$!
      while kill -0 "$c" 2>/dev/null; do sleep 2; awk -v a="$(free_gib)" 'BEGIN{exit !(a<22)}' && { echo "TUI-BUILD-SIZE $arm stopped: under 22 GiB free"; kill "$c"; }; done; wait "$c"; } ; } 2>"$out/time"; rc=$?
  cpu=$(awk 'END{printf "%d",$1+$2}' "$out/time"); grep -E "^error|Finished" "$out/build.log" | head -8; (( rc == 0 )) || tail -25 "$out/build.log"
  return $rc
}
for arm in ${arms//,/ }; do
  cfg=()
  case "$arm" in
    full) ;;
    lines) cfg=(--config 'profile.dev.debug="line-tables-only"') ;;
    deps-none|one-filter) cfg=(--config 'profile.dev.debug="line-tables-only"' --config 'profile.dev.package."*".debug=false') ;;
    *) echo "bad arm $arm" >&2; exit 2 ;;
  esac
  what=(--workspace); lint=(--workspace --exclude cmux-holder-v3); filter=zz_size_probe
  if [ "$arm" = one-filter ]; then filter=census_tests; read -ra what <<<"$(python3 ../scripts/measure/cmux-tui-test-packages.py "$filter")"; lint=("${what[@]}"); fi
  export CARGO_TARGET_DIR="$out/$arm"
  start_free=$(free_gib); echo "$start_free" > "$out/low"
  awk -v a="$start_free" 'BEGIN{exit !(a<48)}' && { echo "TUI-BUILD-SIZE $arm skipped: $start_free GiB free, this arm wants 48"; continue; }
  ( n=0; while sleep 5; do n=$((n+1)); f=$(free_gib); (( n % 12 )) || echo "  $arm: ${SECONDS}s, free $f GiB"; awk -v a="$f" -v b="$(cat "$out/low")" 'BEGIN{exit !(a<b)}' && echo "$f" > "$out/low"; done ) & watch=$!
  t0=$SECONDS; rc1=skipped; cpu1=0; case "$arm" in full|one-filter) build clippy "${lint[@]}" --all-targets --locked --keep-going ${cfg[@]+"${cfg[@]}"} -- -D warnings; rc1=$?; cpu1=$cpu ;; esac; t1=$SECONDS
  clippy_kib=$(du -sk "$CARGO_TARGET_DIR" | cut -f1)
  t2=$SECONDS; build test "${what[@]}" --locked --no-run ${cfg[@]+"${cfg[@]}"} "$filter"; rc2=$?; cpu2=$cpu; t3=$SECONDS
  kib=$(du -sk "$CARGO_TARGET_DIR" | cut -f1)
  kill "$watch" 2>/dev/null; wait "$watch" 2>/dev/null
  echo "TUI-BUILD-SIZE $arm (${what[*]}) clippy_s=$((t1-t0)) cpu=$cpu1 rc=$rc1 clippy_gib=$(awk -v k="$clippy_kib" 'BEGIN{printf "%.1f",k/1048576}') tests_s=$((t3-t2)) cpu=$cpu2 rc=$rc2 total_gib=$(awk -v k="$kib" 'BEGIN{printf "%.1f",k/1048576}') free_start=$start_free free_low=$(cat "$out/low") load=$(sysctl -n vm.loadavg 2>/dev/null)"
  du -sk "$CARGO_TARGET_DIR"/debug/* 2>/dev/null | sort -rn | head -4 | awk -v a="$arm" '{printf "TUI-BUILD-SIZE %s part %.1f GiB %s\n",a,$1/1048576,$2}' | sed "s#$out/##"
  [ "$arm" = one-filter ] && { rm -rf "$CARGO_TARGET_DIR"; continue; }
  echo "--- $arm: the failing test's own words"
  RUST_BACKTRACE=1 cargo test --locked ${cfg[@]+"${cfg[@]}"} -p cmux-theme-tokens --test zz_size_probe 2>&1 | grep -E "panicked at|probe|left:|right:|zz_size_probe.rs|test result" | head -14 | sed "s/^/TUI-BUILD-SIZE $arm says: /"
  rm -rf "$CARGO_TARGET_DIR"
done
echo "TUI-BUILD-SIZE done"
