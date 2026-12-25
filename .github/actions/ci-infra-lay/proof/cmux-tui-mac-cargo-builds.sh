#!/usr/bin/env bash
# Throwaway proof: the most memory all of this user's compilers held at once, sampled every 2 s.
( m=0; while kill -0 $$ 2>/dev/null; do n=$(ps -u "$(id -u)" -o rss=,comm= | awk '/rustc|ld64|ld-prime|clang|\/ld$/ {s+=$1} END {print int(s/1024)}'); [ "$n" -gt "$m" ] && { m=$n; echo "proof: compilers hold $m MiB at once ($(vm_stat | awk '/Pages free|Pages inactive/ {gsub("\\.","",$NF); s+=$NF} END {print int(s*16384/1073741824)}') GiB free or inactive)"; }; sleep 2; done ) &
sysctl -n hw.memsize hw.ncpu
# The cargo builds of a cmux-tui tree's macOS leg built on a Mac ("Build cmux-tui (native)",
# "Build cmux-tui (macOS cross)" in .github/workflows/cmux-tui-build-package.yml). Run from
# cmux-tui/ with the step's environment.
#
# usage: scripts/ci/cmux-tui-mac-cargo-builds.sh TRIPLE
#
# Six cargo builds plus the optional login prereader, one per package (building them in one cargo would unify their features).
# With CONCURRENT_MIN_BYTES of memory or more (hw.memsize) and CONCURRENT_MIN_CPUS of CPU budget
# or more (CMUX_CI_CPU_BUDGET, which the runner hook sets to the cores it admitted the job with,
# else hw.ncpu), both read here at run time, they run at once through scripts/ci/cargo-groups.sh,
# each in its own target directory; else one after another in one target directory, where the
# two heavy builds (cmux-tui, acpmux-standalone) share every dependency they build alike.
# Measured on an aarch64-apple-darwin leg from an empty target dir: on a 16 GB mini, one after
# another took 33.8 min (cmux-tui 18.2, acpmux-standalone 14.5, the other four under a minute,
# largest process 10.9 GB) and at once ran out of memory (11 GB of swap, critical pressure at
# 14 min). On a 48 GB mini admitted with 3 cores (CMUX_CI_CPU_BUDGET=3, CARGO_BUILD_JOBS=3), at
# once took 2h01m (run 44947539922): six groups of 3 jobs time-sliced 3 cores, and cmux-tui-core
# (6398 s) and acpmux (5633 s, 5725 s) compiled twice, once in each heavy group's directory.
# The two heavy builds cannot share a target directory and still run at once: cargo locks the
# directory, so they would run one after the other.
# tests/test_ci_cmux_tui_mac_legs_cargo_groups.py.
set -euo pipefail

t=${1:?usage: $0 TRIPLE}
CONCURRENT_MIN_BYTES=$((40 * 1024 * 1024 * 1024))
mem=$(sysctl -n hw.memsize 2>/dev/null || true)
[[ "$mem" =~ ^[0-9]+$ ]] || mem=0
# At once runs six cargo builds of CARGO_BUILD_JOBS jobs each, the two heavy ones ending in
# long one-codegen-unit crates and fat links; on fewer cores they time-slice each other.
CONCURRENT_MIN_CPUS=8
if [[ "${CMUX_CI_CPU_BUDGET:-}" =~ ^[1-9][0-9]*$ ]]; then
  cpus=$CMUX_CI_CPU_BUDGET cpus_from=CMUX_CI_CPU_BUDGET
else
  cpus=$(sysctl -n hw.ncpu 2>/dev/null || true) cpus_from=hw.ncpu
  [[ "$cpus" =~ ^[0-9]+$ ]] || cpus=0
fi

# The release profile's arguments (scripts/ci/cmux-tui-release-profile.sh; CMUX_TUI_RELEASE_PROFILE is the
# step's release_profile input): nothing for `release`.
source ../scripts/ci/cmux-tui-release-profile.sh "${CMUX_TUI_RELEASE_PROFILE:-release}"
profile_argv=(${CMUX_TUI_RELEASE_PROFILE_ARGV[@]+"${CMUX_TUI_RELEASE_PROFILE_ARGV[@]}"})

if [[ -f ../scripts/ci/lib/rust-cache-env.sh ]]; then
  # shellcheck source=scripts/ci/lib/rust-cache-env.sh
  source ../scripts/ci/lib/rust-cache-env.sh
  cmux_next_rust_cache_env
fi

# The script prints one `--features=...` argument or nothing.
acpmux_features="$(../scripts/ci/acpmux-build-features.sh crates/acpmux-standalone/Cargo.toml "$t" acpmux-standalone)"

cas_script="../scripts/cmux-next/tui_binary_cas.py"
cas_state="${TUI_BIN_CAS_STATE:-}"
if [[ -z "$cas_state" && -n "${TUI_BIN_CAS_SHIM_DIR:-}" && -f "$(dirname "$TUI_BIN_CAS_SHIM_DIR")/state.json" ]]; then
  cas_state="$(dirname "$TUI_BIN_CAS_SHIM_DIR")/state.json"
fi
acpmux_cas_hit=false
if [[ -n "$cas_state" && -f "$cas_state" && -f "$cas_script" ]] && \
    python3 -c 'import json, sys; sys.exit(0 if json.load(open(sys.argv[1])).get("target") == sys.argv[2] else 1)' "$cas_state" "$t" 2>/dev/null && \
    python3 "$cas_script" is-hit --state "$cas_state" --bin acpmux-standalone; then
  acpmux_cas_hit=true
fi

gib=$((mem / 1024 / 1024 / 1024))
if ((mem >= CONCURRENT_MIN_BYTES && cpus >= CONCURRENT_MIN_CPUS)); then
  echo "cmux-tui mac builds: $gib GiB of memory, $cpus cores ($cpus_from), the cargo builds run at once"
  cb() { echo "cargo build --timings --release --locked --target $t$CMUX_TUI_RELEASE_PROFILE_ARGS"; }
  preread_group=()
  if [[ -f crates/cmux-launch-preread/Cargo.toml ]]; then
    preread_group=("cmux-launch-preread" "$(cb) -p cmux-launch-preread --bin cmux-launch-preread")
  fi
  # The terminal holder (std and libc only) is its own invocation so its features do not unify
  # with the daemon's; the daemon starts every holder from a copy found beside its executable.
  # The app host runs each app's JS next to the daemon (cmux-tui-core::apps). Unix only.
  # acpmux-standalone is its own cargo call: one cargo unifies features, and on macOS acpmux takes `tailnet`, so built
  # beside cmux-tui it put the embedded Tailscale (its Go runtime) into cmux-tui too: +24.8 MB on arm64, measured
  # 2026-12-25 against the published build of the same Rust sources. Linux has no `tailnet`, so its legs may share one.
  # A verified per-binary CAS hit drops the group; the binary is restored below.
  # The two bins' LTO rustc (18.0 GiB for cmux_tui, 15.5 for acpmux_standalone on arm64) never run at once below
  # CARGO_GROUPS_UNLOCK_GIB: the lock is around each rustc, so it holds across cargo calls.
  acpmux_group=()
  giant_lock_env=()
  if [[ "$acpmux_cas_hit" != true ]]; then
    acpmux_group=("acpmux-standalone" "$(cb) -p acpmux-standalone --bin acpmux-standalone${acpmux_features:+ $acpmux_features}")
    if [[ "${CARGO_PROFILE_RELEASE_LTO:-}" != off ]]; then
      giant_lock_env=(
        CARGO_GROUPS_HEAVY="${CARGO_GROUPS_HEAVY:-1}"
        CARGO_GROUPS_LOCK_GIANTS="${CARGO_GROUPS_LOCK_GIANTS:-1}"
        CARGO_GROUPS_GIANTS="${CARGO_GROUPS_GIANTS:-cmux_tui acpmux_standalone}"
      )
    fi
  else
    echo "[tui-binary-cas] HIT acpmux-standalone -> omitted from the macOS cargo groups"
  fi
  # cmux-tui leads: group 1 gets the critical path's tokens, the others one each (the preread
  # first left cmux-tui at one token, scripts/ci/macos-cross.sh's job 141196300186).
  env ${giant_lock_env[@]+"${giant_lock_env[@]}"} \
    ../scripts/ci/cargo-groups.sh "$PWD/target" "$t" \
    "cmux-tui cmux-tui-hook cmux-tui-host" "$(cb) -p cmux-tui --bin cmux-tui --bin cmux-tui-hook --bin cmux-tui-host" \
    ${preread_group[@]+"${preread_group[@]}"} \
    "cmux-holder" "$(cb) -p cmux-holder --bin cmux-holder" \
    "cmux-app-host" "$(cb) -p cmux-app-host --bin cmux-app-host" \
    "cmux-relay" "$(cb) -p cmux-relay --bin cmux-relay" \
    "chatmux-relay" "$(cb) -p chatmux-relay --bin chatmux-relay" \
    ${acpmux_group[@]+"${acpmux_group[@]}"}
  # cargo-groups.sh gathers the binaries only; the dSYM upload reads every .dSYM from
  # target/<triple>/release, so bring each group's beside its binary.
  # Each group's release/<bin>.dSYM is cargo's relative link to deps/<bin>-<hash>.dSYM in that group's dir.
  # cp -R copies a link as a link, so the gathered one pointed at target/<triple>/release/deps/..., which
  # does not exist: the Sentry upload skipped it and build_result.py pack failed on it (cmux run
  # 49114832138, "acpmux-standalone.dSYM does not exist"), so no at-once Mac leg ever stored a result.
  # -L copies the bundle the link names. tests/test_ci_mac_dsym_gather.py.
  # A warm clone may carry an acpmux-standalone.dSYM in another group's directory (group 1 while the two were built as
  # one, or another number without the preread): only this run's group keeps its own.
  acpmux_dir=""
  ((${#acpmux_group[@]} == 0)) || acpmux_dir="target/groups/$((6 + ${#preread_group[@]} / 2))/"
  for stale_acpmux_dsym in target/groups/*/"$t"/release/acpmux-standalone.dSYM; do
    [[ -e "$stale_acpmux_dsym" || -L "$stale_acpmux_dsym" ]] || continue
    [[ -z "$acpmux_dir" || "$stale_acpmux_dsym" != "$acpmux_dir"* ]] || continue
    rm -rf "$stale_acpmux_dsym"
  done
  for dsym in target/groups/*/"$t"/release/*.dSYM; do
    [[ -d "$dsym" ]] || continue
    rm -rf "target/$t/release/${dsym##*/}"
    cp -RLp "$dsym" "target/$t/release/"
  done
else
  echo "cmux-tui mac builds: $gib GiB of memory (at once needs $((CONCURRENT_MIN_BYTES / 1024 / 1024 / 1024))), $cpus cores ($cpus_from; at once needs $CONCURRENT_MIN_CPUS), the cargo builds run one after another in one target dir"
  cargo build -p cmux-tui --bin cmux-tui --bin cmux-tui-hook --bin cmux-tui-host --release --locked --target "$t" ${profile_argv[@]+"${profile_argv[@]}"}
  # The terminal holder (std and libc only), its own invocation so its
  # features do not unify with the daemon's. The daemon starts every
  # holder from a copy of it found beside its own executable.
  cargo build -p cmux-holder --bin cmux-holder --release --locked --target "$t" ${profile_argv[@]+"${profile_argv[@]}"}
  if [[ -f crates/cmux-launch-preread/Cargo.toml ]]; then
    cargo build -p cmux-launch-preread --bin cmux-launch-preread --release --locked --target "$t" ${profile_argv[@]+"${profile_argv[@]}"}
  fi
  # The app host runs each app's JS next to the daemon, which finds it
  # beside its own executable (cmux-tui-core::apps). Unix only.
  cargo build -p cmux-app-host --bin cmux-app-host --release --locked --target "$t" ${profile_argv[@]+"${profile_argv[@]}"}
  cargo build -p cmux-relay --bin cmux-relay --release --locked --target "$t" ${profile_argv[@]+"${profile_argv[@]}"}
  cargo build -p chatmux-relay --bin chatmux-relay --release --locked --target "$t" ${profile_argv[@]+"${profile_argv[@]}"}
  if [[ "$acpmux_cas_hit" != true ]]; then
    cargo build -p acpmux-standalone --bin acpmux-standalone --release --locked --target "$t" ${profile_argv[@]+"${profile_argv[@]}"} \
      ${acpmux_features:+"$acpmux_features"}
  else
    echo "[tui-binary-cas] HIT acpmux-standalone -> omitted from macOS sequential cargo builds"
  fi
fi
if [[ "$acpmux_cas_hit" == true ]]; then
  if ! python3 "$cas_script" restore-into --state "$cas_state" --bin acpmux-standalone --target-dir "$PWD/target"; then
    echo "[tui-binary-cas] warning: restore-into failed for acpmux-standalone; falling back to cargo build" >&2
    cargo build -p acpmux-standalone --bin acpmux-standalone --release --locked --target "$t" \
      ${profile_argv[@]+"${profile_argv[@]}"} ${acpmux_features:+"$acpmux_features"}
  fi
fi
# As the Linux legs: the build id only in this binary, staged as acpmux.
cp "target/$t/release/acpmux-standalone" "target/$t/release/acpmux"
