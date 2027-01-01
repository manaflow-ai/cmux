#!/usr/bin/env bash
# cmux-tui's Rust checks on a fleet host, as a cmux-ci step:
#   cmux-ci run --class isolated --script scripts/ci/cmux-tui-rust-check.sh --ref SHA --key KEY \
#     --os linux|macos --arg MODE [--arg TEST_FILTER [--arg SCOPE]]
# --os: fmt, clippy, test, all, terminal, api-compat and panic go to Blacksmith Linux first (as
# cmux-tui.yml gates them) unless the step asks for macOS; a test behind cfg(target_os = "macos")
# needs --os macos, or it runs nothing on Linux. The other modes run on macOS only.
# duress: the manual acpmux baseline + RFD0050 round, including ignored tests, on an exclusive
# measurement worker (Linux or Mac). Unit checks run first; artifact is
# .build/artifacts/acpmux-duress/duress-bench.json. Its one argument is LEGS, not a test filter:
# empty runs baseline,rfd0050 as before; a comma list of legs (cpu,fork,relay) runs those; `default`
# runs the bench's own default set, every leg the host's OS can run (a full round of RFD 0124's
# table: `--arg duress --arg default` on --os linux and --os macos). No SCOPE.
# MODE: fmt (cargo fmt --check), clippy (-D warnings), test [FILTER] (cargo nextest, a
# failed test reruns once alone: see workspace_tests), or all [FILTER];
# test FILTER SCOPE: SCOPE names where the filter's tests are, so cargo builds only those test
# binaries: crate names with commas (cmux-tui-core,cmux-git) or one CRATE:TARGET (CRATE:lib for unit tests; see crate_scope);
# panic: the "Rust panic ratchet" step of cmux-tui.yml's Linux lint job, the same two commands
# (cargo clippy --lib --bins with rust_panic_ratchet.py --flags, then rust_panic_ratchet.py
# --clippy-json; plans/cmux-next/rust-panic-free.md), so a merge batch or train can judge its tree
# against scripts/cmux-next/rust-panic-baseline.json before it lands. Linux only: the baseline holds
# Linux counts, and on macOS clippy also sees the macOS-only code and misses the Linux-only code (a
# false red or a false green), so off Linux it refuses (exit 2, no cargo). No TEST_FILTER. The clippy
# JSON is .build/artifacts/panic-clippy.jsonl, which the workflow uploads; a fleet step fetches it with
# `--os linux --artifact .build/artifacts/panic-clippy.jsonl` (the Linux route returns that one file after a
# passing run, hq#5957; a failed or red step returns none, so a failed clippy prints its errors);
# optchat-chief [FILTER]: tests, clippy -D warnings and fmt --check of
# Native/OptChat/optchat-chief (its own workspace and lockfile), tests first so
# a red run still reports them; without --locked, so a new dependency resolves
# into its Cargo.lock (return it with --artifact Native/OptChat/optchat-chief/Cargo.lock);
# rd-host: clippy and tests of cmux-tui/crates/cmux-rd-host (its own workspace, so the
# modes above never build it) on macOS, including its VideoToolbox path, without x264
# (no libx264 on the fleet) and with the bench feature (OpenH264 from source).
# rd-bench: a release build of cmux-rd-host's bench client (no x264, OpenH264 from source)
# with the secure link (`serve` and `bench --link`, the Mac Screen session path that
# cmux-rd-host/scripts/screen-share-vs.py measures between two Macs)
# at .build/artifacts/cmux-rd (macOS arm64; fetch it with --artifact), so a developer
# Mac can measure a remote host (the cloud browser VM) without building cargo locally.
# rb-testhost: fmt, clippy and tests of cmux-tui/crates/cmux-remote-browser-testhost
# (its own workspace), then its release binary at .build/artifacts/cmux-remote-browser-testhost
# (macOS arm64; fetch it with --artifact) for the remote tab's GUI proofs.
# vm-cli: clippy and tests of the cmux VM API operator CLI (workers/cmux-vm/cli, its own
# workspace and lockfile), then its release binary at .build/artifacts/cmux-vm (macOS arm64;
# fetch it with --artifact) to drive a preview or staging cmux VM API from a developer Mac.
# screen: clippy and tests of cmux-screen (its own workspace: the WebRTC screen host and
# cmux-tailnet, which links libtailscale built with Go; a pinned Go 1.27.1 is fetched into
# .build/go-1.27.1 when the host has none), then a release build of both binaries. No fmt
# step: the imported host code predates a cmux-screen rustfmt config.
# channel: the feat-cmux-next channel candidate, built and tested by our scheduler with no Actions
# job (civ2-channel-roll; Leo, 2026-11-23: "but why is it a job. we own/should own the in-between.
# like ci v2. we own the end to end."). The cmux_next_ daemon tests (the targets of
# cmux-tui-artifacts.yml "cargo test cmux_next_") and, beside them, acpmux for x86_64-unknown-linux-musl
# as the machine channel builds it (acpmux-standalone with the shipping features, thin profile: LTO
# off, 16 codegen units), with incremental off so sccache serves unchanged workspace crates, and
# .build/artifacts/channel/{acpmux-x86_64-unknown-linux-musl,candidate.json} (commit, tree key,
# sha256, test summary). The hq controller's channel roll (build-fleet/cmd/controller/channel_roll.go)
# runs it at each feat-cmux-next tip on our own Linux workers; its pass is the channel marker lane
# hosts install from (`acpmux host self-update`), with the Actions-written R2 channel as fallback.
# A failed or timed-out run writes no marker. Linux only. No TEST_FILTER.
# acpmux-hot: cmux-tui/crates/acpmux-hot/bench.sh (the daemon's hot wasm modules: the guest
# variants, the swap and rollback bench, and a running daemon's sign-in through a module swapped
# under it), its outputs at .build/artifacts/acpmux-hot (fetch them with --artifact). No TEST_FILTER.
# optchat-chief: fmt, clippy and tests of Native/OptChat/optchat-chief (its own workspace)
# on macOS, where the Chief host runs: its macOS-only code (the acpmux socket peer check,
# cx-ggai: LOCAL_PEERPID, proc_pidpath, the Security framework) runs only here.
# The fleet may run cargo through cmux-ci (coordinator, 2026-10-04); a developer
# Mac never runs it (the laptop and the minis by hand stay off limits), so
# outside a step (CMUX_CI_STEP_KEY) it refuses. The target dir is the step's
# own (.build/cmux-tui-rust-target in its checkout), and files are created
# with umask 022. A fleet worker may run the step in a warm checkout (HQ
# build-fleet step_warm.go, cargo pool: one step at a time per slot, at one
# path, reset to the exact commit except .build), so the target can hold the
# last step's build; cargo's fingerprints decide what is rebuilt, and
# warm_target_guard wipes it when the toolchain or its stamp changes.
# terminal [FILTER]: the tests of the terminal stack's crates only (terminal_crates:
# ghostty-vt with its VT, tmux regress, kitty graphics and corpus suites, ghostty-vt-sys,
# the PTY, sizing, encode and client crates), no fmt, clippy or doc tests: the fast
# gate for a terminal change (cmux-next-terminal.yml).
# api-compat: cmux-tui-spec.yml's api-compat job, the same command (`cargo run --locked
# -p cmux-api-compat --bin api-compat-check`): a protocol change that can break an older
# or newer peer needs a compat rule, and spec/api-compat.surface.json must be current.
# api-compat-write: the same with --write (it refuses while a break lacks a rule), which
# rewrites the snapshot cmux-tui/spec/api-compat.surface.json and, where the crate has the
# wire ledger, cmux-tui/spec/api-compat.wire.json. The step packs every api-compat file
# --write may write into .build/artifacts/api-compat-spec.tar (never empty) and prints the
# diff stat; fetch it with --artifact, run `tar -xf FILE` at your checkout root and commit
# what changed there. Neither
# takes a TEST_FILTER or checks out ghostty-next (cmux-api-compat's Cargo.lock closure has
# no Ghostty crate: tests/test_zig_free_step_lockfiles.py), and neither commits or pushes.
set -euo pipefail
if [[ -z "${CMUX_CI_STEP_KEY:-}" ]]; then
  cat >&2 <<'MSG'
cmux-tui-rust-check.sh runs cargo and runs only as a fleet step:
  cmux-ci run --class isolated --script scripts/ci/cmux-tui-rust-check.sh --ref SHA --key KEY --os linux --arg all
  (--os macos for a test that runs only on macOS)
MSG
  exit 2
fi
mode="${1:-}"
filter="${2:-}"
case "$mode" in fmt|clippy|test|all|terminal|duress|panic|rd-host|rd-bench|rb-testhost|vm-cli|files-host|optchat-chief|screen|acpmux-hot|api-compat|api-compat-write|channel) ;; *) echo "usage: cmux-tui-rust-check.sh fmt|clippy|test|all|terminal|duress|panic|rd-host|rd-bench|rb-testhost|vm-cli|files-host|optchat-chief|screen|acpmux-hot|api-compat|api-compat-write|channel [TEST_FILTER]" >&2; exit 2 ;; esac
if [[ ( "$mode" == api-compat* || "$mode" == panic || "$mode" == acpmux-hot || "$mode" == channel ) && -n "$filter" ]]; then
  echo "error: $mode takes no TEST_FILTER" >&2
  exit 2
fi
if [[ "$mode" == channel && "$(uname -s)" != Linux ]]; then
  echo "error: the channel mode runs only on Linux (it builds the Linux musl acpmux the lane hosts install)" >&2
  exit 2
fi
if [[ "$mode" == panic && "$(uname -s)" != Linux ]]; then
  echo "error: the panic mode runs only on Linux (rust-panic-baseline.json holds Linux counts; macOS compiles other cfg code): no verdict here. Run it on a Linux fleet step, an rbx lane or a Testbox." >&2
  exit 2
fi
# The crates the terminal mode tests; every other mode's tests take the whole workspace.
terminal_crates=(ghostty-vt ghostty-vt-sys cmux-pty cmux-terminal-sizing cmux-terminal-client cmux-encode)
test_scope=(--workspace)
if [[ "$mode" == terminal ]]; then
  test_scope=()
  for crate in "${terminal_crates[@]}"; do test_scope+=(-p "$crate"); done
fi
# test @affected=BASE (a 40-hex commit) tests only the crates a change since BASE can reach:
# scripts/ci/cargo_affected.py over `git diff BASE...HEAD` (the owning crates and every crate
# that depends on them; the whole workspace when the change reaches the build, such as
# Cargo.lock). `cmux-ci test --affected` sends it, sharded or not. An affected set with no
# crate passes without building. It is a scope, not a TEST_FILTER.
# duress's one argument is LEGS, not a test filter: read it here, before the filter checks below
# (a leg list holds commas). Empty keeps the drill's pair; `default` passes no legs= word, so the
# bench picks every leg this OS runs; else a comma list of leg names, nothing else.
duress_legs=(legs=baseline,rfd0050)
if [[ "$mode" == duress && -n "$filter" ]]; then
  if [[ "$filter" == default ]]; then
    duress_legs=()
  elif [[ "$filter" =~ ^[a-z0-9]+(,[a-z0-9]+)*$ ]]; then
    duress_legs=("legs=$filter")
  else
    echo "error: duress takes LEGS (a,b or default), not $filter" >&2
    exit 2
  fi
  filter=""
fi
affected_base=""
doc_exclude=()
if [[ "$filter" == @affected=* ]]; then
  affected_base="${filter#@affected=}"
  filter=""
  if [[ "$mode" != test || ! "$affected_base" =~ ^[0-9a-f]{40}$ ]]; then
    echo "error: @affected=BASE takes the test mode and a full 40-hex BASE commit" >&2
    exit 2
  fi
fi
if [[ -n "$filter" && ! "$filter" =~ ^[A-Za-z0-9_:.-]{1,200}$ ]]; then
  echo "error: TEST_FILTER must be one Rust test-name substring (letters, digits, _ : . -)" >&2
  exit 2
fi
# CMUX_RUST_TEST_SHARD=i/n (cmux-ci run --shards N) runs the i-th of n nextest
# partitions (--partition count:i/n) of the workspace tests; fmt, clippy and the
# doc tests run only in shard 1, so the n steps together run each check once.
shard="${CMUX_RUST_TEST_SHARD:-}"
shard_i=1
if [[ -n "$shard" ]]; then
  if [[ ! "$shard" =~ ^([1-9][0-9]?)/([1-9][0-9]?)$ ]] || (( BASH_REMATCH[1] > BASH_REMATCH[2] )); then
    echo "error: CMUX_RUST_TEST_SHARD must be i/n with 1 <= i <= n <= 99" >&2
    exit 2
  fi
  shard_i="${BASH_REMATCH[1]}"
  case "$mode" in test|all|terminal) ;; *) echo "error: CMUX_RUST_TEST_SHARD applies only to the test, all and terminal modes" >&2; exit 2 ;; esac
  # A partition of a filtered run can hold no test, which --no-tests=fail makes red.
  [[ -z "$filter" ]] || { echo "error: CMUX_RUST_TEST_SHARD does not take a TEST_FILTER" >&2; exit 2; }
  echo "gate-notice: shard $shard (nextest --partition count:$shard)"
fi
# test FILTER SCOPE (a third argument) names where the filter's tests are: crate names with commas
# (-p for each), or one CRATE:TARGET for one integration test target (acpmux:admission is
# cmux-tui/crates/acpmux/tests/admission.rs: -p acpmux --test admission; a crate whose tests/ files
# are modules of one `it` binary (autotests = false, tests/it/main.rs: cmux-tui, #56677) takes
# --test it for a file that has no [[test]] of its own, and the filter picks its tests; CRATE:lib is
# the library's unit tests, -p CRATE --lib, so a unit test of a big crate like acpmux skips its ~40
# test binaries, whose cold build overran a 143 GiB pool slot, 2026-11-25). cargo
# then builds the test binaries of that scope only; a filtered run of the whole workspace builds
# every test binary of every crate to run a few tests. A filter that matches no test of the scope
# is red (--no-tests=fail). No third argument: the whole workspace, as before. (2026-11-16)
crate_scope="${3:-}"
if [[ -n "$crate_scope" ]]; then
  # 2 crates as 2 arguments would test the first crate only, with no word on the second one.
  if [[ $# -gt 3 ]]; then
    echo "error: the crate scope is one argument (2 crates are CRATE,CRATE), not $(( $# - 2 )) arguments" >&2
    exit 2
  fi
  if [[ "$mode" != test || -z "$filter" || -n "$shard" ]]; then
    echo "error: a crate scope takes the test mode with a TEST_FILTER (no @affected scope, no shard)" >&2
    exit 2
  fi
  scope_name='[A-Za-z0-9][A-Za-z0-9_-]{0,63}'
  if [[ "$crate_scope" =~ ^($scope_name):($scope_name)$ ]]; then
    if [[ "${BASH_REMATCH[2]}" == lib ]]; then
      # CRATE:lib is the crate's library unit tests (cargo --lib); cargo has no test target named lib.
      test_scope=(-p "${BASH_REMATCH[1]}" --lib)
    else
      scope_crate="${BASH_REMATCH[1]}" scope_target="${BASH_REMATCH[2]}"
      scope_manifest="cmux-tui/crates/$scope_crate/Cargo.toml"
      if [[ -f "cmux-tui/crates/$scope_crate/tests/it/main.rs" ]] &&
        grep -qE '^autotests *= *false' "$scope_manifest" &&
        ! grep -qE "^name *= *\"$scope_target\"" "$scope_manifest"; then
        echo "gate-notice: $scope_crate's tests/$scope_target.rs is a module of its one test binary: --test it"
        scope_target=it
      fi
      test_scope=(-p "$scope_crate" --test "$scope_target")
    fi
  elif [[ "$crate_scope" =~ ^$scope_name(,$scope_name){0,7}$ ]]; then
    test_scope=()
    IFS=, read -r -a scope_crates < <(printf '%s\n' "$crate_scope")
    for crate in "${scope_crates[@]}"; do test_scope+=(-p "$crate"); done
  else
    echo "error: the crate scope must be crate names (letters, digits, - _) with commas, at most 8, or one CRATE:TARGET" >&2
    exit 2
  fi
  echo "gate-notice: crate scope: ${test_scope[*]}"
fi
umask 022
root="$(pwd -P)"
# Resolved before any cd: BASH_SOURCE is relative when the step runs
# `bash scripts/ci/cmux-tui-rust-check.sh` from the repo root.
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# Public CI keeps the step-private target directory. HQ marks managed workers
# with CMUX_FLEET_WORKER_TRUSTED and supplies this reviewed resolver so the
# pinned cmux-tui toolchain can reuse a stable target directory.
fleet_target_helper=""
if [[ "${CMUX_FLEET_WORKER_TRUSTED:-0}" == 1 ]]; then
  fleet_target_helper="$root/scripts/ci/fleet-rust-cache.sh"
  [[ -r "$fleet_target_helper" ]] || { echo "error: managed worker is missing the reviewed Rust target resolver" >&2; exit 78; }
  # shellcheck disable=SC1090
  source "$fleet_target_helper"
fi
# CMUX_RUST_CHECK_KEEP_TARGET_DIR=1 keeps the caller's CARGO_TARGET_DIR (an rbx
# lane's warm /w/target); a fleet step never sets it.
if [[ "${CMUX_RUST_CHECK_KEEP_TARGET_DIR:-0}" == 1 && -n "${CARGO_TARGET_DIR:-}" ]]; then
  echo "CARGO_TARGET_DIR kept: $CARGO_TARGET_DIR"
else
  export CARGO_TARGET_DIR="$root/.build/cmux-tui-rust-target"
fi
# The step's checkout has empty submodules; ghostty-vt-sys builds
# libghostty-vt from ghostty-next (2026-10-05, step ee99e05f: "missing
# build.zig"). Initialize the pinned commits shallowly before any cargo.
# The classic `ghostty` submodule is not needed (cmux-tui embeds ghostty-next's
# shell integration since 0c9d74bc3ea).
# A synced copy without the gitlink (rbx lanes have their own snapshot repository)
# already holds ghostty-next's files: use them.
ghostty_next_status=""
[[ "$mode" == api-compat* || "$mode" == fmt ]] || ghostty_next_status="$(git -C "$root" submodule status ghostty-next 2>/dev/null || true)"
if [[ "$mode" == api-compat* || "$mode" == fmt ]]; then
  echo "ghostty-next: not needed by $mode"
elif [[ -z "$ghostty_next_status" && -f "$root/ghostty-next/build.zig" ]]; then
  echo "ghostty-next: no gitlink in this tree (a synced copy); using the files present"
elif [[ -f "$root/scripts/ci/init-submodule.sh" && -f "$root/.gitmodules" ]]; then
  if ! INIT_SUBMODULE_CACHE_URL="${INIT_SUBMODULE_CACHE_URL:-https://ci-cache-next.cmux.com}" \
      bash "$root/scripts/ci/init-submodule.sh" ghostty-next; then
    echo "error: init-submodule.sh ghostty-next failed; no cargo command ran" >&2
    exit 3
  fi
elif ! git -C "$root" submodule update --init --depth 1 ghostty-next; then
  echo "error: git submodule update --init ghostty-next failed; no cargo command ran" >&2
  exit 3
fi
cd "$root/cmux-tui"
if [[ -n "$fleet_target_helper" ]]; then
  CARGO_TARGET_DIR="$(fleet_rust_target_dir cmux-tui "" "$PWD")"
  mkdir -p "$CARGO_TARGET_DIR"
  export CARGO_TARGET_DIR
fi
# The step's own RUSTUP_HOME auto-installed the pinned toolchain WITHOUT the
# components rust-toolchain.toml lists (rustup 1.29.1, 2026-10-05: `cargo fmt`
# failed with "no such command"). Only install the components this mode needs,
# and skip `rustup component add` when they are already installed so warm hosts
# and non-lint modes (api-compat, channel, test, ...) avoid extra rustup syncs.
active_toolchain="$(rustup show active-toolchain)" || { echo "error: rustup show active-toolchain failed; no cargo command ran" >&2; exit 3; }
echo "rust toolchain: $active_toolchain"
installed_components="$(rustup component list --installed)" || { echo "error: rustup component list --installed failed; no cargo command ran" >&2; exit 3; }
need_components=()
case "$mode" in
  fmt) need_components=(rustfmt) ;;
  clippy|panic|screen|vm-cli|files-host) need_components=(clippy) ;;
  all|optchat-chief|rd-host|rb-testhost) need_components=(clippy rustfmt) ;;
esac
missing_components=()
for comp in ${need_components[@]+"${need_components[@]}"}; do
  if ! printf '%s\n' "$installed_components" | grep -q -E "^${comp}(-|$)"; then
    missing_components+=("$comp")
  fi
done
if [[ "${#missing_components[@]}" -gt 0 ]]; then
  if ! rustup component add "${missing_components[@]}"; then
    echo "error: rustup component add ${missing_components[*]} failed; no cargo command ran" >&2
    exit 3
  fi
  installed_components="$(rustup component list --installed)" || true
fi
printf '%s\n' "$installed_components"
# The toolchain cmux-tui/rust-toolchain.toml pins, the one the component add
# above covers. A mode whose workspace has no toolchain file of its own
# (optchat-chief, screen) runs under it through RUSTUP_TOOLCHAIN
# (use_pinned_toolchain). Without it the cargo-clippy and cargo-fmt proxies there
# fell back to the step RUSTUP_HOME's default, which differs by host
# (2026-10-29, step 7a7dfb66 on a cloud Mac: a minimal `stable` with no
# clippy or rustfmt; clippy and fmt failed in 0 s).
pinned_toolchain="${active_toolchain%% *}"
use_pinned_toolchain() { export RUSTUP_TOOLCHAIN="$pinned_toolchain"; }
# Run the pinned toolchain's own cargo, whose bin dir also holds cargo-fmt and
# cargo-clippy. The cargo on the step's PATH is not always the rustup proxy;
# then `cargo fmt` looks for cargo-fmt on PATH only (2026-10-05: step fafed265
# on cmux7 had rustfmt installed and still failed with "no such command").
toolchain_cargo="$(rustup which cargo)" || { echo "error: rustup which cargo failed" >&2; exit 3; }
export PATH="$(dirname "$toolchain_cargo"):$PATH"
# Cargo's job count from the slot's memory and the giant rustc one at a time (scripts/ci/cargo-mem-env.sh; a caller's
# CARGO_BUILD_JOBS wins; nothing changes where every core fits). A Linux-routed step can land in an 8-CPU container
# slot under a 24 GiB memory cap, where one job per CPU had the kernel SIGKILL clippy-driver on `acpmux (lib test)`
# (feat-parity-check.sh clippy-changed, cmux#74280, 2026-12-04).
if [[ -f "$root/scripts/ci/cargo-mem-env.sh" ]]; then
  # shellcheck source=scripts/ci/cargo-mem-env.sh
  source "$root/scripts/ci/cargo-mem-env.sh"
fi
if [[ -n "$affected_base" ]]; then
  # The step's checkout may hold only HEAD's history: fetch BASE when it is missing. With no
  # BASE to diff against, the scope stays the whole workspace (it never skips a test).
  depth=()  # --depth only in a checkout that is already shallow, so a full clone stays full
  [[ "$(git -C "$root" rev-parse --is-shallow-repository)" == true ]] && depth=(--depth=200)
  git -C "$root" cat-file -e "$affected_base^{commit}" 2>/dev/null \
    || git -C "$root" fetch --no-recurse-submodules --quiet --no-tags ${depth[@]+"${depth[@]}"} origin "$affected_base" 2>/dev/null \
    || echo "affected: cannot fetch $affected_base"
  if git -C "$root" merge-base "$affected_base" HEAD >/dev/null 2>&1 \
      && affected_args="$(python3 "$root/scripts/ci/cargo_affected.py" --root "$root" --base "$affected_base")"; then
    read -r -a test_scope < <(printf '%s\n' "$affected_args")
    if [[ "${#test_scope[@]}" -eq 0 ]]; then
      echo "gate-notice: affected: no cmux-tui crate is affected since ${affected_base:0:12}; no test to run"
      exit 0
    fi
    echo "gate-notice: affected since ${affected_base:0:12}: ${test_scope[*]}"
    if [[ "${test_scope[0]}" != --workspace ]]; then
      doc_exclude=()
      while IFS= read -r crate; do
        [[ " ${test_scope[*]} " == *" $crate "* ]] || doc_exclude+=(--exclude "$crate")
      done < <(cargo metadata --no-deps --format-version 1 --locked \
        | python3 -c 'import json,sys; m=json.load(sys.stdin); ids=set(m["workspace_members"]); print("\n".join(p["name"] for p in m["packages"] if p["id"] in ids))')
    fi
  else
    test_scope=(--workspace)
    echo "gate-notice: affected: no merge base with ${affected_base:0:12} (or cargo_affected failed); testing the whole workspace"
  fi
fi
echo "cargo: $toolchain_cargo"
# The step's own target dir (in its checkout) may be warm: the worker's warm
# slot keeps the checkout's .build between steps. Cargo keeps another rustc's
# artifacts beside the old ones, so a new toolchain (`rustc -vV`, from the
# directory whose rust-toolchain.toml applies), a new zig (ghostty-vt-sys
# reruns its zig build only when $ZIG changes, not when the zig on PATH does)
# or a new stamp version wipes the target first. Raise warm_target_version to
# make every warm slot build cold once. A kept target
# (CMUX_RUST_CHECK_KEEP_TARGET_DIR, rbx) or a target dir outside the checkout
# (the managed fleet resolver, shared) is never wiped.
warm_target_version=1
warm_target_guard() {
  local dir="$CARGO_TARGET_DIR" stamp want have zig_version
  if [[ "${CMUX_RUST_CHECK_KEEP_TARGET_DIR:-0}" == 1 || "$dir" != "$root/.build/"* ]]; then
    echo "cargo target: $dir (kept or not this checkout's; not checked)"
    return 0
  fi
  stamp="$dir/.cmux-rust-check-stamp"
  zig_version="$("${ZIG:-zig}" version 2>/dev/null || echo none)"
  want="cmux-tui-rust-check target v$warm_target_version"$'\n'"zig $zig_version"$'\n'"$(rustc -vV)" || { echo "error: rustc -vV failed; no cargo command ran" >&2; exit 3; }
  if [[ -d "$dir" && -n "$(ls -A "$dir" 2>/dev/null)" ]]; then
    have="$(cat "$stamp" 2>/dev/null || true)"
    if [[ "$have" == "$want" ]]; then
      echo "cargo target: warm ($dir, same toolchain and stamp v$warm_target_version)"
    else
      echo "cargo target: wiped ($dir: the toolchain or the stamp changed, or no stamp)"
      rm -rf "$dir"
    fi
  else
    echo "cargo target: cold ($dir is empty)"
  fi
  mkdir -p "$dir" && printf '%s\n' "$want" >"$stamp"
}
[[ "$mode" == fmt ]] || warm_target_guard
# Go's caches for cmux-tailnet's build script (crates/cmux-tailnet/build.rs runs
# `go build` for libtailscale), in this checkout's .build, which a warm slot keeps,
# so the Go toolchain libtailscale's go.mod selects and its modules are fetched
# once per slot, not into each step's own HOME. Go writes its module cache
# read-only; -modcacherw keeps it removable: before it, a step's cleanup failed
# on it ("step workspace cleanup failed: unlinkat .../home/go/pkg/mod/...:
# permission denied", 14 of 95 macOS steps on 2026-10-28) and that error
# replaced the step's own verdict.
go_caches() {
  export GOFLAGS=-modcacherw
  export GOPATH="$root/.build/go-path" GOMODCACHE="$root/.build/go-path/pkg/mod" GOCACHE="$root/.build/go-cache"
}
go_caches
# Go for libtailscale (cmux-tui/crates/cmux-tailnet/build.rs), which every
# whole-workspace build of cmux-tui (clippy, test, all, panic) and of
# cmux-screen compiles: the host's go with GOTOOLCHAIN=auto (Go 1.21 or later)
# when it has one, else the pinned release for this OS and arch
# (cmux-tui/crates/cmux-tailnet/go-version, which cmux-tui.yml's macOS job
# installs too; sums from https://go.dev/dl/?mode=json&include=all),
# checksummed, in the step's own .build. Before it only screen mode fetched Go,
# and only the darwin tarball, so Linux fleet clippy failed in cmux-tailnet's
# build script ("`go` was not found", 2026-11-19). Go's caches stay in .build
# (go_caches), and toolchain downloads go only through the default proxy with
# the checksum database on: nothing is installed on the host.
ensure_go() {
  export GOTOOLCHAIN=auto GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org
  go_caches
  local version platform sum dir tmp
  version="$(tr -d '[:space:]' <"$root/cmux-tui/crates/cmux-tailnet/go-version")" || return 3
  dir="$root/.build/go-$version"
  if ! command -v go >/dev/null 2>&1; then
    case "$version-$(uname -s)-$(uname -m)" in
      1.27.1-Darwin-arm64) platform=darwin-arm64 sum=ee215d57e0ec269c60cc9ceca68e6bda321ba9ee5afe24f4b0988703c2d87d12 ;;
      1.27.1-Darwin-x86_64) platform=darwin-amd64 sum=8f8f52c6649542cf027bbc9b9c68d1ec042f9f34808a40413f0b8b3f66f3caa4 ;;
      1.27.1-Linux-x86_64) platform=linux-amd64 sum=63d339f0da5ab53635a56f2490a7984dfe12dfcff22ad749f63edaf590168445 ;;
      1.27.1-Linux-aarch64) platform=linux-arm64 sum=3450b45a3f9ee8568792736a5c5e70a1f2e9b36c35a8f74958c03e51d7d92bec ;;
      *) echo "error: no pinned sha256 for Go $version on $(uname -sm); add it here" >&2; return 3 ;;
    esac
    if [[ ! -x "$dir/go/bin/go" ]]; then
      # Extract beside the target and rename, so a cut-off extract never looks complete.
      tmp="$dir.partial"
      rm -rf "$dir" "$tmp" && mkdir -p "$tmp" || return 3
      # shellcheck source=scripts/ci/tailnet-go.sh
      source "$root/scripts/ci/tailnet-go.sh"
      tailnet_go_fetch "https://go.dev/dl/go$version.$platform.tar.gz" "$sum" "$tmp/go.tgz" || { rm -rf "$tmp"; return 3; }
      tar -xzf "$tmp/go.tgz" -C "$tmp" && rm -f "$tmp/go.tgz" && mv "$tmp" "$dir" || return 3
    fi
    export PATH="$dir/go/bin:$PATH"
  fi
  # libtailscale's go.mod selects the Go of go-version; GOTOOLCHAIN=auto switches to it inside that folder.
  go version || return 3
}
# Every mode runs all of its steps, even after a red one (no fail-fast), and
# prints a summary table at the end; the step exits with the first red step's
# exit code. CMUX_RUST_CHECK_FAIL_FAST=1 restores stop-at-first-red (and cargo
# test without --no-fail-fast). Why (2026-10-15): one base-red test made the
# workspace `cargo test` stop at its crate and hid every later crate for
# every lane.
fail_fast="${CMUX_RUST_CHECK_FAIL_FAST:-0}"
first_rc=0
step_rows=()
no_fail_fast=(--no-fail-fast)
[[ "$fail_fast" != 1 ]] || no_fail_fast=()
# The same for the workspace clippy: --keep-going lints every crate after a red
# one, so one run lists every error (2026-10-29: four fleet rounds each showed
# only the next crate's errors).
keep_going=(--keep-going)
[[ "$fail_fast" != 1 ]] || keep_going=()
step() { # NAME CMD...: runs CMD, records pass/fail/skipped and seconds
  local name="$1" t0 rc=0
  shift
  if [[ "$first_rc" -ne 0 && "$fail_fast" == 1 ]]; then
    step_rows+=("$name"$'\t'"skipped (fail-fast)"$'\t'"-")
    return 0
  fi
  echo "=== step $name: $*"
  t0=$SECONDS
  "$@" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    step_rows+=("$name"$'\t'"pass"$'\t'"$((SECONDS - t0))")
  else
    step_rows+=("$name"$'\t'"FAIL (exit $rc)"$'\t'"$((SECONDS - t0))")
    [[ "$first_rc" -ne 0 ]] || first_rc=$rc
  fi
  return 0
}
# Base-red skip list (scripts/ci/cmux-tui-base-red.tsv): tests that are red on
# the base for a known reason, skipped in the cmux-tui workspace tests (`test`
# and `all`) with libtest `--skip` (a test-name substring; use the full path).
# Columns, tab-separated: FILTER BEAD EXPIRES(YYYY-MM-DD, UTC, the review date:
# after it each run warns) OS(any|macos|linux) REASON. An entry without a bead, or with a
# bad filter, date or OS, fails the step. An entry past its expiry only warns
# (a gate-notice line naming its bead) and is still applied: a calendar date
# must not turn every PR red (2026-10-20: cx-2ueez and cx-gz5dx expired and
# failed the base-red step on every PR, as a lapsed feature flag reviewBy did
# before #21967). Remove the entry in the push that fixes its test.
base_red_file="$root/scripts/ci/cmux-tui-base-red.tsv"
skip_args=()
skip_notes=()
load_base_red() {
  local today os line filter bead expires entry_os reason bad=0
  if [[ ! -f "$base_red_file" ]]; then
    echo "base-red: no scripts/ci/cmux-tui-base-red.tsv; nothing is skipped"
    return 0
  fi
  today="$(date -u +%F)"
  [[ "$today" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "gate-notice: base-red ERROR: no UTC date"; return 1; }
  case "$(uname -s)" in Darwin) os=macos ;; Linux) os=linux ;; *) os=other ;; esac
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "${line//[[:space:]]/}" || "$line" == \#* ]] && continue
    filter="" bead="" expires="" entry_os="" reason=""
    IFS=$'\t' read -r filter bead expires entry_os reason < <(printf '%s\n' "$line")
    # --skip matches a substring in every test binary: a short filter hides too much.
    if [[ ! "$filter" =~ ^[A-Za-z0-9_:.-]{20,200}$ ]]; then
      echo "gate-notice: base-red ERROR: bad filter (20-200 of letters, digits, _ : . -; use the full test path): $line"; bad=1; continue
    fi
    if [[ ! "$bead" =~ ^[a-z][a-z0-9]*-[a-z0-9]+$ ]]; then
      echo "gate-notice: base-red ERROR: $filter has no bead id: $line"; bad=1; continue
    fi
    if [[ ! "$expires" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
      echo "gate-notice: base-red ERROR: $filter (bead $bead) has no expiry YYYY-MM-DD: $line"; bad=1; continue
    fi
    case "$entry_os" in any|macos|linux) ;; *)
      echo "gate-notice: base-red ERROR: $filter (bead $bead) OS must be any, macos or linux: $line"; bad=1; continue ;;
    esac
    if [[ "$today" > "$expires" ]]; then
      echo "gate-notice: base-red WARNING: $filter (bead $bead) expired $expires UTC and is still skipped; fix it and remove the entry"
    fi
    if [[ "$entry_os" != any && "$entry_os" != "$os" ]]; then
      echo "gate-notice: base-red not applied on $os: $filter (bead $bead, $entry_os only)"
      continue
    fi
    skip_args+=(--skip "$filter")
    skip_notes+=("gate-notice: base-red skip: $filter (bead $bead, expires $expires UTC, $entry_os): $reason")
    echo "${skip_notes[${#skip_notes[@]}-1]}"
  done <"$base_red_file"
  return "$bad"
}
# Workspace tests run under cargo-nextest: one process per test and every test
# binary at once. cargo test ran the 361 test binaries one after another
# (cmux9, 7e32a23c: 998 s of test time, 473 s of it in one binary). A test that
# fails in the full run runs once more, alone (one test at a time, after the
# full run), because the full run's reds were load reds: a different set every
# run, each green alone (beads cx-mqvyw, cx-t9m9q). A test that also fails
# alone stays red. One that passes alone is FLAKY: the step passes, and its
# name is printed as a gate-notice line (gate-run receipts keep them) and in
# the summary, so its owner sees it. The rerun is skipped (the step stays red)
# when more than CMUX_RUST_CHECK_RERUN_MAX (default 12) tests failed, when
# nextest failed for another reason than a red test (build, list), and with
# CMUX_RUST_CHECK_FAIL_FAST=1. CMUX_RUST_CHECK_RERUN_MAX=0 turns the rerun off.
# Doc tests (nextest does not run them) are their own step, only without a filter.
# A filter that matches no test is red (--no-tests=fail; cargo test was green).
# scripts/ci/install-nextest.sh holds the pin and the checksummed install (one place to bump it);
# every other caller -- the fast-checks Rust setup, acpmux-lib-under-load.sh, affected_tests_measure.sh
# -- shares it, so no two of them can run a different cargo-nextest.
nextest_installer="$script_dir/install-nextest.sh"
nextest_version=""
ensure_nextest() {
  local have dir
  [[ -n "$nextest_version" ]] || nextest_version="$(bash "$nextest_installer" --print-version)"
  have="$(cargo nextest --version 2>/dev/null | head -n 1 || true)"
  if [[ "$have" != "cargo-nextest $nextest_version "* ]]; then
    dir="$(CMUX_NEXTEST_TOOLS_ROOT="$root/.build/tools" bash "$nextest_installer")" || return 3
    export PATH="$dir:$PATH"
    have="$(cargo nextest --version 2>/dev/null | head -n 1 || true)"
  fi
  [[ "$have" == "cargo-nextest $nextest_version "* ]] || { echo "error: cargo nextest is '$have', not $nextest_version" >&2; return 3; }
  echo "cargo-nextest: $have"
}
test_log="$root/.build/cmux-tui-rust-check-test.log"
junit_full="$root/.build/cmux-tui-rust-check-junit.xml"
junit_rerun="$root/.build/cmux-tui-rust-check-rerun-junit.xml"
rerun_max="${CMUX_RUST_CHECK_RERUN_MAX:-12}"
[[ "$rerun_max" =~ ^[0-9]{1,3}$ ]] || { echo "error: CMUX_RUST_CHECK_RERUN_MAX must be a number" >&2; exit 2; }
rerun_notes=()
# a reused checkout never shows an older run's table
rm -f "$test_log" "$junit_full" "$junit_rerun"
junit_tool() { # failed FULL | expr FULL | verdict FULL RERUN | table FULL RERUN | tap FULL
  python3 -I - "$@" <<'PY'
import json, os, re, sys
import xml.etree.ElementTree as ET
op, full = sys.argv[1], sys.argv[2]
rerun = sys.argv[3] if len(sys.argv) > 3 else ""
def cases(path):
    out = []
    for tc in ET.parse(path).getroot().iter("testcase"):
        bad = any(c.tag in ("failure", "error") for c in tc)
        out.append((tc.get("classname", ""), tc.get("name", ""), bad, float(tc.get("time") or 0)))
    return out
def alone():
    # (binary, test) -> True when it failed alone, False when it passed alone
    if not rerun or not os.path.exists(rerun):
        return {}
    return {(b, n): bad for b, n, bad, _ in cases(rerun)}
failed = [(b, n) for b, n, bad, _ in cases(full) if bad]
if op == "failed":
    for b, n in failed:
        print(f"{b} {n}")
elif op == "expr":
    parts = []
    for b, n in failed:
        if not re.fullmatch(r"[A-Za-z0-9_.:/-]+", b) or not re.fullmatch(r"[A-Za-z0-9_:]+", n):
            print(f"cannot name {b} {n} in a filterset", file=sys.stderr)
            sys.exit(1)
        parts.append(f"(binary_id(={b}) & test(={n}))")
    print(" | ".join(parts))
elif op == "verdict":
    res, red = alone(), 0
    for b, n in failed:
        r = res.get((b, n))
        if r is False:
            print(f"gate-notice: FLAKY: {b} {n}: failed in the full run, passed alone; the step passes, the test's owner must fix it")
        else:
            red += 1
            print(f"gate-notice: RED: {b} {n}: failed in the full run and {'failed alone' if r else 'did not run alone'}")
    sys.exit(1 if red else 0)
elif op == "tap":
    # The full run's outcome of every test, as test_reds.py's TAP rows (exported_observations): HQ's tap_flakes
    # scores flips from these, and the alone rerun is left out, since a retry hides the flake it measures. A
    # failure's signature is its panic message's first line (at most 4096 bytes); a test with none is scored but
    # can never be excused by a quarantine.
    print("::group::TAP final named results")
    for tc in ET.parse(full).getroot().iter("testcase"):
        binary, name = tc.get("classname", ""), tc.get("name", "")
        if not binary or not name or any(c.tag == "skipped" for c in tc):
            continue
        bad = [c for c in tc if c.tag in ("failure", "error")]
        said = (bad[0].get("message") or bad[0].text or "").strip().splitlines() if bad else []
        signature = said[0].encode("utf-8")[:4096].decode("utf-8", "ignore") if said else ""
        print("tap-test/v1 " + json.dumps({"schema": "tap-test/v1", "file": binary, "test": f"{binary} > {name}",
                                           "outcome": "fail" if bad else "pass", "signature": signature},
                                          ensure_ascii=True))
    print("::endgroup::")
elif op == "table":
    res, rows = alone(), {}
    for b, n, bad, t in cases(full):
        r = rows.setdefault(b.split("::", 1)[0], [0, 0, 0, 0.0])
        r[0 if not bad else 2 if res.get((b, n)) is False else 1] += 1
        r[3] += t
    if not rows:
        print("(no tests ran)")
        sys.exit(0)
    print(f"{'crate':<36} {'result':<6} {'passed':>7} {'failed':>7} {'flaky':>6} {'test s':>8}")
    for name in sorted(rows):
        p, f, fl, s = rows[name]
        print(f"{name:<36} {'FAIL' if f else 'FLAKY' if fl else 'pass':<6} {p:>7} {f:>7} {fl:>6} {s:>8.1f}")
    print(f"{len(rows)} crates, {sum(1 for r in rows.values() if r[1])} red, "
          f"{sum(r[2] for r in rows.values())} flaky tests (test s: sum of the full run's test times)")
PY
}
# macOS only: sample the number of allocated PTYs (/dev/ttysNNN) every 2 s
# during the full run and report the peak against kern.tty.ptmx_max (511 by
# default): a fleet Mac ran out of PTYs in one full run (cx-leo45). A sampler,
# not a synchronization: the run never waits on it. macOS removes a ttys node
# when its PTY is freed (xnu ptmx_free), so the count is PTYs in use.
pty_note=""
pty_watch_pid=""
pty_peak_file="$root/.build/cmux-tui-rust-check-pty-peak"
pty_count() { local n=0 f; for f in /dev/ttys[0-9]*; do [[ -e "$f" ]] && n=$((n + 1)); done; echo "$n"; }
pty_watch_start() {
  [[ "$(uname -s)" == Darwin ]] || return 0
  pty_count >"$pty_peak_file"
  # its sleep ends with it: a left sleep would read as a leaked process
  ( peak="$(cat "$pty_peak_file")" s=""
    trap '[[ -z "$s" ]] || kill "$s" 2>/dev/null; exit 0' TERM
    while :; do
      n="$(pty_count)"
      if [[ "$n" -gt "$peak" ]]; then peak="$n"; echo "$peak" >"$pty_peak_file"; fi
      sleep 2 & s=$!
      wait "$s" || true
      s=""
    done ) >/dev/null 2>&1 </dev/null &
  pty_watch_pid=$!
  # a killed step must not leave the sampler running
  trap '[[ -z "$pty_watch_pid" ]] || kill "$pty_watch_pid" 2>/dev/null || true' EXIT
}
pty_watch_stop() { # START
  [[ -n "$pty_watch_pid" ]] || return 0
  kill "$pty_watch_pid" 2>/dev/null || true
  wait "$pty_watch_pid" 2>/dev/null || true
  pty_watch_pid=""
  pty_note="pty: peak $(cat "$pty_peak_file" 2>/dev/null || echo '?') allocated during the full run (at start $1; kern.tty.ptmx_max $(sysctl -n kern.tty.ptmx_max 2>/dev/null || echo '?'))"
  echo "$pty_note"
}
# Leaked processes (cx-leo45). Fixtures leave daemons that call setsid, so they
# leave every process group; on a cloud Mac (job abdb2569, 2026-10-15) about
# 238 PTYs were still held by daemons of earlier tests when the run reached
# open_file_limit, which then failed alone at terminal 273 ("PTY capacity
# exhausted"). The fixtures must end their own daemons; until they do, the step
# stops what its own test run left behind before the reruns, before the doc
# tests and at the end, and prints `gate-notice: LEAKED: N processes, M PTYs
# reclaimed ...` and the leaked command lines, so the leak stays visible.
# A process is this run's when it is of this user and its environment holds
# this run's marker (CMUX_RUST_CHECK_RUN, set only on the cargo commands below),
# or its working directory or executable is inside this step's checkout or (on a
# fleet step) the step's own TMPDIR, or its parent is such a process. The roots
# follow the fleet worker's step reaper (build-fleet/cmd/worker/step_reap.go),
# which runs only after the step; children are added here. The script and its
# ancestors are never stopped; no name is matched. Hermetic acpmux tests clear
# the environment and work in the target dir, so their leaks are found only by
# the roots (a fleet target dir outside the checkout is shared, so it is not a
# root; neither is rbx's TMPDIR /t, which all lanes share). In a worker's warm
# slot the target stays inside the checkout, which this step holds alone, so
# the checkout root still covers every test binary. The PTY count is the
# host's: a concurrent job on the host changes it.
run_marker="CMUX_RUST_CHECK_RUN=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')-$$"
leak_notes=()
reap_leaked() { # WHEN: stops the leftovers of this run's tests and reports them
  local out line
  command -v python3 >/dev/null || { echo "leaked: not checked $1 (no python3)"; return 0; }
  out="$(python3 -I - "$run_marker" "$root" "$1" <<'PY'
import hashlib, os, re, signal, subprocess, sys, time
marker, root, when = sys.argv[1], sys.argv[2], sys.argv[3]
uid = os.geteuid()
darwin = sys.platform == "darwin"
def ptys():
    d = "/dev" if darwin else "/dev/pts"
    try:
        return sum(1 for n in os.listdir(d) if ((n.startswith("ttys") and n[4:].isdigit()) if darwin else n.isdigit()))
    except OSError:
        return -1
def run(cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=60).stdout
    except (OSError, subprocess.SubprocessError):
        return ""
roots = [root]
# A fleet step's TMPDIR is its own when the worker made it for this step:
# inside CI_JOB_DIR, or the worker's short path /tmp/cbw-<sha256(CI_JOB_DIR)[:12]>.
job, tmp = os.environ.get("CI_JOB_DIR", ""), os.environ.get("TMPDIR", "").rstrip("/")
if job.startswith("/") and tmp.startswith("/"):
    short = "/tmp/cbw-" + hashlib.sha256(job.encode()).hexdigest()[:12]
    if tmp == short or tmp.startswith(short + "/") or tmp.startswith(job.rstrip("/") + "/"):
        roots.append(tmp)
prefixes = set()
for r in roots:
    for p in (r, os.path.realpath(r)):
        p = os.path.normpath(p)
        if p not in ("/", "."):
            prefixes.add(p)
def inside(path):
    return any(path == p or path.startswith(p + "/") for p in prefixes)
procs = {}  # pid -> [ppid, command, state, seed]
if darwin:
    for line in run(["/bin/ps", "-axww", "-o", "pid=,ppid=,uid=,state=,command="]).splitlines():
        f = line.split(None, 4)
        if len(f) == 5 and f[0].isdigit() and f[2].lstrip("-").isdigit() and int(f[2]) % 2**32 == uid:
            procs[int(f[0])] = [int(f[1]), f[4], f[3], ""]
    for line in run(["/bin/ps", "-axww", "-E", "-o", "pid=,command="]).splitlines():
        f = line.split(None, 1)
        if len(f) == 2 and f[0].isdigit() and int(f[0]) in procs and re.search(r"(^| )" + re.escape(marker) + r"( |$)", f[1]):
            procs[int(f[0])][3] = "env"
    pid = 0
    for line in run(["/usr/sbin/lsof", "-nP", "-w", "-a", "-u", str(uid), "-d", "cwd,txt", "-F", "pn"]).splitlines():
        if line[:1] == "p":
            pid = int(line[1:]) if line[1:].isdigit() else 0
        elif line[:1] == "n" and pid in procs and not procs[pid][3] and inside(line[1:]):
            procs[pid][3] = line[1:]
else:
    for n in os.listdir("/proc"):
        if not n.isdigit():
            continue
        pid = int(n)
        try:
            if os.stat(f"/proc/{n}").st_uid != uid:
                continue
            stat = open(f"/proc/{n}/stat").read()
            rest = stat[stat.rindex(")") + 2:].split()
            cmd = open(f"/proc/{n}/cmdline", "rb").read().replace(b"\0", b" ").decode(errors="replace").strip()
        except (OSError, ValueError):
            continue
        procs[pid] = [int(rest[1]), cmd or stat[stat.index("(") + 1:stat.rindex(")")], rest[0], ""]
        try:
            if marker.encode() in open(f"/proc/{n}/environ", "rb").read().split(b"\0"):
                procs[pid][3] = "env"
        except OSError:
            pass
        for link in ("cwd", "exe"):
            if procs[pid][3]:
                break
            try:
                target = os.readlink(f"/proc/{n}/{link}")
            except OSError:
                continue
            if inside(target.removesuffix(" (deleted)")):
                procs[pid][3] = target
# never this script, its ancestors (the step runner) or pid 1
keep, p = {1, os.getpid()}, os.getppid()
while p > 1 and p not in keep:
    keep.add(p)
    p = procs[p][0] if p in procs else 0
found = {pid for pid, v in procs.items() if v[3] and pid not in keep and v[2][:1] != "Z"}
grew = True
while grew:  # what a leftover started is a leftover too
    grew = False
    for pid, v in procs.items():
        if pid not in found and pid not in keep and v[0] in found and v[2][:1] != "Z":
            found.add(pid)
            grew = True
if not found:
    print(f"leaked: none {when}")
    sys.exit(0)
before = ptys()
for pid in sorted(found):
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
def living(pids):  # the pids that still run (not gone, not zombies)
    out = set()
    if darwin:
        if pids:
            for line in run(["/bin/ps", "-o", "pid=,state=", "-p", ",".join(map(str, sorted(pids)))]).splitlines():
                f = line.split()
                if len(f) == 2 and f[0].isdigit() and f[1][:1] != "Z":
                    out.add(int(f[0]))
        return out & pids
    for pid in pids:
        try:
            st = open(f"/proc/{pid}/stat").read()
            if st[st.rindex(")") + 2] != "Z":
                out.add(pid)
        except (OSError, ValueError):
            pass
    return out
deadline = time.monotonic() + 15  # a bounded wait for the kills to finish
left = living(found)
while left and time.monotonic() < deadline:
    time.sleep(0.2)
    left = living(left)
after = ptys()
freed = before - after if before >= 0 and after >= 0 else "?"
print(f"gate-notice: LEAKED: {len(found)} processes, {freed} PTYs reclaimed {when} (fixtures must end their own daemons: cx-leo45)")
if left:
    print(f"leaked: {len(left)} still running after SIGKILL: {' '.join(map(str, sorted(left)))}")
groups = {}
for pid in found:
    key = re.sub(r"\d+", "N", procs[pid][1])[:200]
    groups[key] = groups.get(key, 0) + 1
print(f"leaked {when}, by command (digits as N):")
for key, n in sorted(groups.items(), key=lambda kv: -kv[1])[:40]:
    print(f"  {n:5d}  {key}")
print(f"leaked {when}, each process (pid ppid matched-by command):")
for pid in sorted(found)[:600]:
    v = procs[pid]
    print(f"  {pid} {v[0]} {'env' if v[3] == 'env' else 'child' if not v[3] else 'path'} {v[1][:300]}")
PY
)" || { [[ -z "$out" ]] || echo "$out"; echo "leaked: check failed $1"; return 0; }
  while IFS= read -r line; do
    echo "$line"
    [[ "$line" != "gate-notice: "* ]] || leak_notes+=("$line")
  done < <(printf '%s\n' "$out")
  return 0
}
workspace_tests() {
  # nextest's store is target/nextest under the workspace, not under CARGO_TARGET_DIR.
  local junit="$root/cmux-tui/target/nextest/ci/junit.xml" rc rrc vrc n expr verdict line
  local no_tests=fail
  # A partition of a few affected crates can hold no test (2 tests over 4 shards).
  [[ -z "$affected_base" || -z "$shard" ]] || no_tests=warn
  local args=(nextest run "${test_scope[@]}" --locked --profile ci --no-tests="$no_tests")
  [[ "$fail_fast" != 1 ]] || args+=(--fail-fast)
  [[ -z "$shard" ]] || args+=(--partition "count:$shard")
  [[ -z "$filter" ]] || args+=("$filter")
  [[ "${#skip_args[@]}" -eq 0 ]] || args+=(-- "${skip_args[@]}")
  mkdir -p "$(dirname "$test_log")"
  rm -f "$junit"
  local pty_start=""
  [[ "$(uname -s)" != Darwin ]] || pty_start="$(pty_count)"
  pty_watch_start
  env "$run_marker" cargo "${args[@]}" 2>&1 | tee "$test_log"
  rc="${PIPESTATUS[0]}"
  pty_watch_stop "$pty_start"
  # The custom test groups (nextest.toml [test-groups]) and their tests, so a
  # step shows which tests ran alone. The run above built every binary.
  echo "=== nextest test groups (profile ci)"
  cargo nextest show-config test-groups "${test_scope[@]}" --locked --profile ci 2>&1 || echo "test groups: show-config failed"
  reap_leaked "after the full run, before reruns"
  [[ ! -f "$junit" ]] || cp "$junit" "$junit_full"
  # Every test's outcome feeds the flake history (TAP_CI_ENABLED=0 turns it off), green runs too: a flip rate needs
  # the passes. Best effort: a JUnit file it cannot read prints nothing and changes no verdict.
  if [[ "${TAP_CI_ENABLED:-1}" != 0 && -f "$junit_full" ]]; then
    junit_tool tap "$junit_full" 2>/dev/null | tee -a "$test_log" || echo "tap: the JUnit file was not read"
  fi
  [[ "$rc" -ne 0 ]] || return 0
  # nextest exits 100 when a test failed; any other code (build, list) stays red.
  if [[ "$rc" -ne 100 || "$fail_fast" == 1 || "$rerun_max" -eq 0 || ! -f "$junit_full" ]]; then
    echo "rerun: none (nextest exit $rc)"
    return "$rc"
  fi
  n="$(junit_tool failed "$junit_full" | wc -l | tr -d ' ')" || n=0
  if [[ "$n" -eq 0 ]]; then
    echo "rerun: none (exit $rc and no failed test in the JUnit file)"
    return "$rc"
  fi
  if [[ "$n" -gt "$rerun_max" ]]; then
    echo "gate-notice: rerun skipped: $n tests failed (more than CMUX_RUST_CHECK_RERUN_MAX=$rerun_max); every one is red"
    return "$rc"
  fi
  expr="$(junit_tool expr "$junit_full")" || { echo "rerun: none (a failed test name does not fit a filterset)"; return "$rc"; }
  echo "=== rerun: the $n failed tests, each alone (--test-threads 1)"
  rm -f "$junit"
  env "$run_marker" cargo nextest run "${test_scope[@]}" --locked --profile ci --no-tests=fail --test-threads 1 -E "$expr" 2>&1 | tee -a "$test_log"
  rrc="${PIPESTATUS[0]}"
  [[ ! -f "$junit" ]] || cp "$junit" "$junit_rerun"
  vrc=0
  verdict="$(junit_tool verdict "$junit_full" "$junit_rerun")" || vrc=$?
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    echo "$line"
    rerun_notes+=("$line")
  done < <(printf '%s\n' "$verdict")
  [[ "$vrc" -eq 0 && "$rrc" -eq 0 ]] && return 0
  return "$rc"
}
doc_tests() {
  # --workspace skips crates with no library; an affected scope excludes the rest instead of
  # naming crates with -p, which fails on a bin-only crate ("no library targets found").
  local args=(test --workspace ${doc_exclude[@]+"${doc_exclude[@]}"} --locked --doc ${no_fail_fast[@]+"${no_fail_fast[@]}"})
  [[ "${#skip_args[@]}" -eq 0 ]] || args+=(-- "${skip_args[@]}")
  reap_leaked "before doc tests"
  env "$run_marker" cargo "${args[@]}"
}
# A warm target (a fleet warm slot, an rbx lane's /w/target) keeps every
# artifact of every commit it built: cargo never deletes one. On one cloud Mac
# (2026-10-17) debug/deps held 491,261 files (a fresh build: about 26,800), and
# every test process spent about 14 s in SecCodeCopySelf (cmux_link's
# own-code check), which scans the executable's folder: tests of 0.2 s took
# 14-55 s and a shard ran 3569 s with 44 time-outs. prune_target keeps in
# deps/ only the units this commit's build uses (cargo reports every artifact,
# fresh or rebuilt, with --message-format=json) and deletes the rest. Build
# again with the same flags, so cargo only reports: no unit is rebuilt. An affected run
# lists its own scope: --workspace there would compile every crate the run skipped.
prune_target() {
  local deps="$CARGO_TARGET_DIR/debug/deps" list
  # The artifact inventory is for this invocation's feature/profile graph, not every writer
  # of a shared target. Cargo has released its lock when the inventory command finishes.
  # Only the step-owned checkout target can be swept here; its owner serializes the step.
  if [[ -n "$fleet_target_helper" || "${CMUX_RUST_CHECK_KEEP_TARGET_DIR:-0}" == 1 ||
        "$CARGO_TARGET_DIR" != "$root/.build/cmux-tui-rust-target" ]]; then
    echo "prune: skipped (target owned by the caller or managed cache)"
    return 0
  fi
  [[ -d "$deps" ]] || return 0
  # A linked deps directory can name somebody else's cache even below the default target.
  if [[ "$(cd "$deps" && pwd -P)" != "$deps" ]]; then
    echo "prune: skipped (target resolves outside its checkout path)"
    return 0
  fi
  list="$(mktemp "${TMPDIR:-/tmp}/rust-check-artifacts.XXXXXX")"
  if ! cargo test "${test_scope[@]}" --locked --no-run --message-format=json >"$list" 2>/dev/null \
    || { [[ "$mode" == all ]] && ! cargo clippy --workspace --exclude cmux-holder-v3 --all-targets --locked --message-format=json >>"$list" 2>/dev/null; }; then
    rm -f "$list"
    echo "prune: skipped (cargo did not list the build's artifacts)"
    return 0
  fi
  python3 - "$deps" "$list" <<'PY' || echo "prune: failed (the target is kept)"
import json, os, shutil, sys
deps, listing = sys.argv[1], sys.argv[2]
def stem(name):
    # libfoo-0123abcd.rlib, foo-0123abcd.d, foo-0123abcd (a test binary), foo-0123abcd.dSYM
    name = name.split(".", 1)[0]
    return name[3:] if name.startswith("lib") else name
keep = set()
for line in open(listing, encoding="utf-8", errors="replace"):
    try:
        m = json.loads(line)
    except ValueError:
        continue
    if m.get("reason") != "compiler-artifact":
        continue
    for f in (m.get("filenames") or []) + ([m["executable"]] if m.get("executable") else []):
        if os.path.dirname(f) == deps:
            keep.add(stem(os.path.basename(f)))
names = os.listdir(deps)
if len(keep) < 100:
    print(f"prune: skipped ({len(keep)} units listed, {len(names)} files in deps)")
    sys.exit(0)
gone = 0
for n in names:
    if stem(n) in keep:
        continue
    p = os.path.join(deps, n)
    if os.path.isdir(p) and not os.path.islink(p):
        shutil.rmtree(p, ignore_errors=True)
    else:
        try:
            os.unlink(p)
        except FileNotFoundError:
            pass
    gone += 1
print(f"prune: debug/deps kept {len(names) - gone} files of {len(keep)} units, deleted {gone} stale files")
PY
  rm -f "$list"
}
crate_table() {
  [[ -f "$junit_full" ]] || { echo "(no JUnit file: per-crate table unavailable)"; return 0; }
  command -v python3 >/dev/null || { echo "(no python3: per-crate table unavailable)"; return 0; }
  junit_tool table "$junit_full" "$junit_rerun" || echo "(per-crate table failed)"
}
finish() {
  echo
  echo "=== cmux-tui-rust-check summary (mode $mode${filter:+, filter $filter}${shard:+, shard $shard}, $( [[ "$fail_fast" == 1 ]] && echo fail-fast || echo no-fail-fast ))"
  printf '%-28s %-22s %s\n' step result seconds
  local row
  for row in "${step_rows[@]}"; do
    IFS=$'\t' read -r a b c < <(printf '%s\n' "$row")
    printf '%-28s %-22s %s\n' "$a" "$b" "$c"
  done
  if [[ "$mode" == test || "$mode" == all || "$mode" == terminal ]] && [[ -f "$test_log" ]]; then
    echo
    crate_table
  fi
  [[ "${#skip_notes[@]}" -eq 0 ]] || printf '%s\n' "${skip_notes[@]}"
  [[ "${#rerun_notes[@]}" -eq 0 ]] || printf '%s\n' "${rerun_notes[@]}"
  [[ "${#leak_notes[@]}" -eq 0 ]] || printf '%s\n' "${leak_notes[@]}"
  [[ -z "$pty_note" ]] || echo "$pty_note"
  if [[ "$first_rc" -ne 0 ]]; then
    echo "cmux-tui-rust-check: RED (first red step exit $first_rc)"
  else
    echo "cmux-tui-rust-check: green"
  fi
  exit "$first_rc"
}
if [[ "$mode" == optchat-chief ]]; then
  # Its own workspace and lockfile, so its own target dir.
  export CARGO_TARGET_DIR="$root/.build/optchat-chief-target"
  cd "$root/Native/OptChat/optchat-chief"
  use_pinned_toolchain
  warm_target_guard
  # Its tests bind Unix sockets under the temp dir; the step's own TMPDIR is
  # longer than SUN_LEN (step b1563a89: "path must be shorter than SUN_LEN").
  short_tmp="$(mktemp -d /tmp/occ.XXXXXX)"
  trap 'rm -rf "$short_tmp"' EXIT
  export TMPDIR="$short_tmp"
  step "optchat-chief test" cargo test ${no_fail_fast[@]+"${no_fail_fast[@]}"} ${filter:+"$filter"}
  step "optchat-chief clippy" cargo clippy --all-targets -- -D warnings
  step "optchat-chief fmt" cargo fmt --check
  finish
fi
if [[ "$mode" == rd-host ]]; then
  # Its own workspace and lockfile, so its own target dir.
  export CARGO_TARGET_DIR="$root/.build/cmux-rd-host-target"
  cd "$root/cmux-tui/crates/cmux-rd-host"
  warm_target_guard
  step "rd-host fmt" cargo fmt --check
  # Clippy as the Screen Sharing helper builds the crate (link, computer-use: `cmux rd serve` and
  # the Computer Use worker) plus the bench client, then the library as cmux-tui links it for
  # `cmux rd` (link only), so code that only one of them reaches is still compiled and linted.
  # browser-capture (web pages' screen capture in the helper) is checked ahead of the helper's
  # builds turning it on: it is empty until the worker lands, and the change that fills it in also
  # adds it to build-screen-sharing-helper.sh and nightly_pr_build.py.
  step "rd-host clippy" cargo clippy --locked --all-targets --no-default-features --features bench,link,computer-use,browser-capture -- -D warnings
  step "rd-host clippy (as cmux-tui links it)" cargo clippy --locked --lib --no-default-features --features link -- -D warnings
  step "rd-host test" cargo test --locked ${no_fail_fast[@]+"${no_fail_fast[@]}"} --no-default-features --features bench,computer-use,browser-capture ${filter:+"$filter"}
  finish
fi
copy_rd_bench() {
  mkdir -p "$root/.build/artifacts"
  cp "$CARGO_TARGET_DIR/release/cmux-rd" "$root/.build/artifacts/cmux-rd" || return 1
  ls -l "$root/.build/artifacts/cmux-rd"
}
if [[ "$mode" == rd-bench ]]; then
  export CARGO_TARGET_DIR="$root/.build/cmux-rd-host-target"
  cd "$root/cmux-tui/crates/cmux-rd-host"
  warm_target_guard
  step "rd-bench release build" cargo build --locked --release --no-default-features --features bench,link
  step "rd-bench artifact" copy_rd_bench
  finish
fi
if [[ "$mode" == acpmux-hot ]]; then
  export FAST_CHECKS_OUT="$root/.build/artifacts/acpmux-hot"
  warm_target_guard
  step "acpmux-hot bench" bash "$root/cmux-tui/crates/acpmux-hot/bench.sh"
  finish
fi
# channel (see the mode list at the top). cwd is cmux-tui.
channel_triple=x86_64-unknown-linux-musl
channel_out="$root/.build/artifacts/channel"
channel_daemon_members() {
  read -r -a channel_members < <(printf '%s\n' "$(../scripts/ci/cmux-next-daemon-test-packages.sh)")
  ((${#channel_members[@]})) || { echo "error: cmux-next-daemon-test-packages.sh printed nothing" >&2; return 3; }
}
# Configure channel daemon tests to match cmux-next-daemon-tests.sh:
# - fast-test profile (opt-level=0, debug=0) when Cargo.toml defines [profile.fast-test]
# - acpmux debug=0 + codegen-units=16 (avoids 19.8 GiB single-unit compile and aligns kache keys)
# - ACPMUX_TEST_SHARD scoped to cmux_next_ via acpmux-test-shards.py (1 shard instead of ~305k lines / 14k tests)
# - ld.lld on Linux when available and no linker override is configured
# - fixed non-shipping build stamps (matching feat-parity-check.sh) so acpmux-build-id / cmux-build-identity
#   do not recompile and bust kache/warm targets on every commit (channel_build_acpmux stamps real HEAD).
channel_daemon_test_setup() {
  channel_test_profile_args=()
  channel_test_acpmux_config=()
  channel_test_deps_dir="$CARGO_TARGET_DIR/debug/deps"
  channel_test_shard="${ACPMUX_TEST_SHARD:-}"
  channel_test_rustflags="${RUSTFLAGS:-}"
  if grep -q '^\[profile\.fast-test\]' Cargo.toml 2>/dev/null; then
    channel_test_profile_args=(--profile fast-test)
    channel_test_deps_dir="$CARGO_TARGET_DIR/fast-test/deps"
    channel_test_acpmux_config=(
      --config "profile.fast-test.package.acpmux.debug=${CARGO_PROFILE_DEV_PACKAGE_ACPMUX_DEBUG:-0}"
      --config "profile.fast-test.package.acpmux.codegen-units=${CARGO_PROFILE_DEV_PACKAGE_ACPMUX_CODEGEN_UNITS:-16}"
    )
  else
    channel_test_acpmux_config=(
      --config "profile.dev.package.acpmux.debug=${CARGO_PROFILE_DEV_PACKAGE_ACPMUX_DEBUG:-0}"
      --config "profile.dev.package.acpmux.codegen-units=${CARGO_PROFILE_DEV_PACKAGE_ACPMUX_CODEGEN_UNITS:-16}"
    )
  fi
  if [[ -z "$channel_test_shard" && -f ../scripts/ci/acpmux-test-shards.py ]]; then
    channel_test_shard="$(python3 ../scripts/ci/acpmux-test-shards.py cmux_next_ 2>/dev/null || true)"
  fi
  if [[ "$(uname -s)" == Linux ]] && command -v ld.lld >/dev/null 2>&1 \
    && [[ -z "${CARGO_ENCODED_RUSTFLAGS:-}" && "$channel_test_rustflags" != *-fuse-ld* && "$channel_test_rustflags" != *linker=* ]]; then
    local has_linker_override=0 var=""
    while IFS= read -r var; do
      [[ -n "$var" ]] || continue
      if [[ "$var" == *_LINKER && -n "${!var:-}" ]]; then has_linker_override=1; break; fi
      if [[ "$var" == *_RUSTFLAGS && ( "${!var:-}" == *-fuse-ld* || "${!var:-}" == *linker=* ) ]]; then has_linker_override=1; break; fi
    done < <(compgen -v CARGO_TARGET_ || true)
    if (( has_linker_override == 0 )); then
      channel_test_rustflags="${channel_test_rustflags:+${channel_test_rustflags} }-C link-arg=-fuse-ld=lld"
    fi
  fi
}
channel_daemon_tests() {
  local status=0 crates_state="" plan="" log_ok=1 channel_prism_state=""
  local -a pipe_status=() cr_env=()
  channel_daemon_tests_ran=0
  channel_daemon_tests_reused=0
  channel_daemon_members_ran=()
  channel_daemon_members || return $?
  channel_daemon_test_setup
  # Fail-open overlay-aware prismd L1 AC check BEFORE crate_results.py and cargo test:
  # shares the exact `ci-rust-parity` `daemon-tests` scope with cmux-next-daemon-tests.sh.
  # On hit, releases 100% of the shared POSIX jobserver tokens to channel_build_acpmux immediately.
  local prism_dev_debug="${CARGO_PROFILE_DEV_DEBUG:-0}"
  local prism_fast_debug="${CARGO_PROFILE_FAST_TEST_DEBUG:-$prism_dev_debug}"
  if [[ -f ../scripts/ci/cargo_test_verdict.py ]] &&
      channel_prism_state="$(mktemp "${TMPDIR:-/tmp}/channel-daemon-prism-state.XXXXXX")"; then
    if env \
        CARGO_PROFILE_DEV_DEBUG="$prism_dev_debug" \
        CARGO_PROFILE_FAST_TEST_DEBUG="$prism_fast_debug" \
        ACPMUX_TEST_SHARD="$channel_test_shard" \
        python3 -I ../scripts/ci/cargo_test_verdict.py prism-check \
          --repo "${root:-..}" --mode daemon-tests --state "$channel_prism_state"; then
      echo "cmux_next_ test members: reused verified pass from prismd L1 AC" | tee "$channel_out/daemon-tests.txt" || status=$?
      rm -f "$channel_prism_state"
      if [[ "$status" -eq 0 ]]; then channel_daemon_tests_reused=1; fi
      return "$status"
    fi
  fi
  # Reuse per-crate cmux_next_ passes already stored in StepResults (matching ci/steps.toml's
  # cmux-next-daemon-tests). On managed/configured fleet workers outside GitHub Actions,
  # StepResults.from_env() requires CI_STEP_RESULTS=on to talk to the controller store; enable it
  # scoped to crate_results.py when CI_STEP_RESULTS is unset and a fleet worker/controller is present.
  # Any planning error or explicit CI_STEP_RESULTS=off/0/false falls back fail-closed to all crates.
  local cr_switch="${CI_STEP_RESULTS:-}"
  case "$cr_switch" in
    off|OFF|0|false|FALSE) cr_switch=off ;;
    "")
      if [[ "${CMUX_FLEET_WORKER_TRUSTED:-0}" == 1 || -n "${CI_STEP_RESULTS_URL:-}" || -n "${CMUX_CI_CONTROLLER:-}" ]]; then
        local cr_sha="${CI_STEP_RESULTS_SHA:-$(git -C "${root:-..}" rev-parse HEAD 2>/dev/null || true)}"
        cr_env=(
          "CI_STEP_RESULTS=on"
          "CI_STEP_RESULTS_REPO=${CI_STEP_RESULTS_REPO:-manaflow-ai/cmux}"
          "CI_STEP_RESULTS_SHA=$cr_sha"
          "CI_STEP_RESULTS_RUN_URL=${CI_STEP_RESULTS_RUN_URL:-channel:${CMUX_CI_STEP_KEY:-}}"
        )
      fi
      ;;
  esac
  if [[ -f ../scripts/ci/crate_results.py && "$cr_switch" != off ]]; then
    crates_state="$(mktemp "${TMPDIR:-/tmp}/channel-crates.XXXXXX")"
    plan="$(env ${cr_env[@]+"${cr_env[@]}"} python3 ../scripts/ci/crate_results.py plan "$crates_state" -- "${channel_members[@]}" || true)"
    if [[ "$plan" == REUSED_ALL ]]; then
      echo "cmux_next_ test members: every one reused; nothing to run" | tee "$channel_out/daemon-tests.txt" || status=$?
      if [[ "$status" -eq 0 ]]; then
        channel_daemon_tests_reused=1
        if [[ -n "$channel_prism_state" && -s "$channel_prism_state" && -f ../scripts/ci/cargo_test_verdict.py ]]; then
          python3 -I ../scripts/ci/cargo_test_verdict.py prism-record --repo "${root:-..}" --state "$channel_prism_state" >/dev/null 2>&1 || true
        fi
      fi
      rm -f "$crates_state" "$channel_prism_state"
      return "$status"
    elif [[ -n "$plan" ]]; then
      read -r -a channel_members < <(printf '%s\n' "$plan")
    fi
  fi
  # acpmux refuses a state directory with an ancestor owned by another user (config.rs
  # validate_private_state_ancestors). On a worker that is not root, steps/<id> is the worker's and the step
  # user cannot own it, so the step's own TMPDIR failed persisted_format_tests and scorecard_replay_tests with
  # "state path ancestor owned by another user": 12 of 24 channel rolls red on 2026-12-08 and the marker stood
  # still. A mktemp under /tmp (root, sticky) has only trusted ancestors.
  # Also isolate against stray /tmp/.git on long-lived hosts (e.g. a Linux worker on 2026-12-29 where
  # cmux_next_git_head_reads_branches_worktrees_and_detached_heads discovered /tmp/.git): switch to
  # /var/tmp (also root-owned sticky) when /tmp/.git exists and always set GIT_CEILING_DIRECTORIES.
  local tests_tmp_base="${CMUX_CHANNEL_TESTS_TMP_BASE:-/tmp}"
  local tests_tmp_fallback="${CMUX_CHANNEL_TESTS_TMP_FALLBACK:-/var/tmp}"
  if [[ -e "$tests_tmp_base/.git" ]]; then
    echo "::warning::channel daemon tests: stray $tests_tmp_base/.git found on host; using clean temp parent when available" >&2
    if [[ -d "$tests_tmp_fallback" && -w "$tests_tmp_fallback" && ! -e "$tests_tmp_fallback/.git" ]]; then
      tests_tmp_base="$tests_tmp_fallback"
    fi
  fi
  local tests_tmp
  tests_tmp="$(mktemp -d "${tests_tmp_base%/}/channel-tests.XXXXXX")" || { rm -f "$crates_state" "$channel_prism_state"; return 3; }
  local channel_git_ceiling="/tmp:/var/tmp"
  if [[ "$tests_tmp_base" != "/tmp" && "$tests_tmp_base" != "/var/tmp" ]]; then
    channel_git_ceiling="${tests_tmp_base%/}:$channel_git_ceiling"
  fi
  # channel_daemon_tests runs concurrently with channel_build_acpmux (16-CGU musl release build).
  # The shared MAKEFLAGS jobserver bounds rustc jobs, but Rust's libtest ignores MAKEFLAGS and
  # defaults to nproc (32-64) test threads, starving daemon startup (<8s) and idle-wakeup tests
  # on heavily loaded workers. Cap RUST_TEST_THREADS to [2, 8] (default min(CARGO_BUILD_JOBS, 8))
  # unless the caller explicitly set RUST_TEST_THREADS.
  local channel_test_threads="${RUST_TEST_THREADS:-}"
  if [[ -z "$channel_test_threads" ]]; then
    channel_test_threads="${CMUX_CHANNEL_TEST_THREADS:-${CARGO_BUILD_JOBS:-8}}"
    if ! [[ "$channel_test_threads" =~ ^[0-9]+$ ]]; then
      channel_test_threads=8
    elif (( channel_test_threads < 2 )); then
      channel_test_threads=2
    elif (( channel_test_threads > 8 )); then
      channel_test_threads=8
    fi
  fi
  channel_daemon_tests_ran=1
  channel_daemon_members_ran=("${channel_members[@]}")
  (
    export CARGO_PROFILE_DEV_DEBUG="${CARGO_PROFILE_DEV_DEBUG:-0}"
    export CARGO_PROFILE_FAST_TEST_DEBUG="${CARGO_PROFILE_FAST_TEST_DEBUG:-${CARGO_PROFILE_DEV_DEBUG}}"
    export ACPMUX_BUILD_OVERRIDE="${ACPMUX_BUILD_OVERRIDE:-clippy-seed}"
    export CMUX_TUI_BUILD_COMMIT="${CMUX_TUI_BUILD_COMMIT:-clippy-seed}"
    export CMUX_TUI_BUILD_TIME="${CMUX_TUI_BUILD_TIME:-0}"
    export GIT_CEILING_DIRECTORIES="${GIT_CEILING_DIRECTORIES:+${GIT_CEILING_DIRECTORIES}:}$channel_git_ceiling"
    export RUST_TEST_THREADS="$channel_test_threads"
    if [[ -n "$channel_test_shard" ]]; then export ACPMUX_TEST_SHARD="$channel_test_shard"; else unset ACPMUX_TEST_SHARD; fi
    if [[ -n "$channel_test_rustflags" ]]; then export RUSTFLAGS="$channel_test_rustflags"; fi
    TMPDIR="$tests_tmp" cargo test ${channel_test_profile_args[@]+"${channel_test_profile_args[@]}"} \
      "${channel_members[@]}" "${channel_test_acpmux_config[@]}" --no-fail-fast --locked cmux_next_
  ) 2>&1 | tee "$channel_out/daemon-tests.txt" || {
    pipe_status=("${PIPESTATUS[@]}")
    status="${pipe_status[0]}"
    if [[ "${pipe_status[1]}" -ne 0 ]]; then
      status="${pipe_status[1]}"
      log_ok=0
    fi
  }
  rm -rf "$tests_tmp"
  if [[ -n "$crates_state" && -f "$crates_state" ]]; then
    if [[ "$log_ok" -eq 0 ]]; then
      echo "channel: incomplete daemon log; skipping crate result publication" >&2
    elif grep -q -- '--status' ../scripts/ci/crate_results.py 2>/dev/null; then
      env ${cr_env[@]+"${cr_env[@]}"} python3 ../scripts/ci/crate_results.py post "$crates_state" --status "$status" --log "$channel_out/daemon-tests.txt" || true
    elif [[ "$status" -eq 0 ]]; then
      env ${cr_env[@]+"${cr_env[@]}"} python3 ../scripts/ci/crate_results.py post "$crates_state" || true
    fi
    rm -f "$crates_state"
  fi
  if [[ "$status" -eq 0 && "$log_ok" -eq 1 && -n "$channel_prism_state" && -s "$channel_prism_state" && -f ../scripts/ci/cargo_test_verdict.py ]]; then
    python3 -I ../scripts/ci/cargo_test_verdict.py prism-record --repo "${root:-..}" --state "$channel_prism_state" >/dev/null 2>&1 || true
  fi
  rm -f "$channel_prism_state"
  return "$status"
}
channel_build_acpmux() {
  local features cargo_build=(cargo build)
  # shellcheck source=scripts/lib/rust-targets.sh
  source "$root/scripts/lib/rust-targets.sh" || return 1
  ensure_rust_targets "$channel_triple" >/dev/null || return 1
  # cargo-zigbuild where the worker has it (as cmux-tui-build-package.yml builds the leg), else
  # cargo with the musl target and musl-gcc.
  if cargo zigbuild --version >/dev/null 2>&1; then cargo_build=(cargo zigbuild); fi
  features="$(../scripts/ci/acpmux-build-features.sh crates/acpmux-standalone/Cargo.toml "$channel_triple")" || return 1
  CMUX_TUI_BUILD_COMMIT="$(git -C "$root" rev-parse HEAD)" \
    CMUX_TUI_GHOSTTY_COMMIT="$(git -C "$root/ghostty-next" rev-parse HEAD 2>/dev/null || echo unknown)" \
    CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 \
    "${cargo_build[@]}" --release --locked --target "$channel_triple" \
      --config profile.release.package.acpmux.codegen-units=16 \
      -p acpmux-standalone --bin acpmux-standalone ${features:+"$features"} || return 1
  cp "$CARGO_TARGET_DIR/$channel_triple/release/acpmux-standalone" "$channel_out/acpmux-$channel_triple"
}
# Prune superseded commit hashes from channel mode's targets so warm slots stay under the worker's
# cap (step efb3e3dd: unpruned debug/deps reached 42.8 GiB, pushing the slot to 46.1 GiB + 46.0 GiB
# disk_need > 80.0 GiB cap and evicting cmux-tui-channel-musl-target before every roll for a 524 s
# cold rebuild). For debug/deps (shared with workspace test steps), only superseded hashes of the
# crate/binary prefixes built in this step are deleted; other workspace crates stay untouched.
channel_prune_deps_dir() {
  local deps="$1" list="$2" mode_kind="$3"
  [[ -d "$deps" ]] || return 0
  python3 - "$deps" "$list" "$mode_kind" <<'PY' || echo "channel prune: failed ($deps kept)"
import json, os, re, shutil, sys
deps, listing, mode_kind = sys.argv[1], sys.argv[2], sys.argv[3]
hash_re = re.compile(r"^(.+)-[0-9a-f]{16}$")
def stem(name):
    name = name.split(".", 1)[0]
    return name[3:] if name.startswith("lib") else name
keep = set()
active_prefixes = set()
for line in open(listing, encoding="utf-8", errors="replace"):
    try:
        m = json.loads(line)
    except ValueError:
        continue
    if m.get("reason") != "compiler-artifact":
        continue
    for f in (m.get("filenames") or []) + ([m["executable"]] if m.get("executable") else []):
        if os.path.dirname(f) == deps:
            s = stem(os.path.basename(f))
            keep.add(s)
            hm = hash_re.match(s)
            if hm:
                active_prefixes.add(hm.group(1))
names = os.listdir(deps)
if len(keep) < 10:
    print(f"channel prune ({mode_kind}): skipped ({len(keep)} units listed, {len(names)} files in {deps})")
    sys.exit(0)
gone = 0
for n in names:
    s = stem(n)
    if s in keep:
        continue
    if mode_kind == "prefix-only":
        hm = hash_re.match(s)
        if not hm or hm.group(1) not in active_prefixes:
            continue
    p = os.path.join(deps, n)
    if os.path.isdir(p) and not os.path.islink(p):
        shutil.rmtree(p, ignore_errors=True)
    else:
        try:
            os.unlink(p)
        except FileNotFoundError:
            pass
    gone += 1
print(f"channel prune ({mode_kind}): kept {len(names) - gone} files of {len(keep)} units, deleted {gone} stale files in {deps}")
PY
}
channel_private_prune_dir() {
  local dir="$1" expected="$2" resolved
  [[ "${CMUX_RUST_CHECK_KEEP_TARGET_DIR:-0}" != 1 && "$dir" == "$expected" && -d "$dir" ]] || return 1
  resolved="$(cd -P -- "$dir" && pwd -P)" || return 1
  [[ "$resolved" == "$expected" ]]
}
channel_prune_targets() {
  local -a prune_members=()
  local do_debug=0 do_musl=0
  channel_daemon_test_setup
  local expected_deps="$root/.build/cmux-tui-rust-target/debug/deps"
  if [[ "$channel_test_deps_dir" == "$CARGO_TARGET_DIR/fast-test/deps" ]]; then
    expected_deps="$root/.build/cmux-tui-rust-target/fast-test/deps"
  fi
  if [[ "${channel_daemon_tests_ran:-1}" -eq 1 && -z "${fleet_target_helper:-}" ]] &&
      channel_private_prune_dir "$channel_test_deps_dir" "$expected_deps"; then
    if [[ -n "${channel_daemon_members_ran[*]:-}" ]]; then
      prune_members=("${channel_daemon_members_ran[@]}")
    elif channel_daemon_members 2>/dev/null; then
      prune_members=("${channel_members[@]}")
    fi
  fi
  ((${#prune_members[@]})) && do_debug=1
  if [[ "${channel_build_rc:-1}" -eq 0 ]] &&
      channel_private_prune_dir "$channel_musl_target/$channel_triple/release/deps" "$root/.build/cmux-tui-channel-musl-target/$channel_triple/release/deps"; then
    do_musl=1
  fi

  _prune_debug() {
    local list
    list="$(mktemp "${TMPDIR:-/tmp}/channel-debug-artifacts.XXXXXX")" || return 0
    if (
      export CARGO_PROFILE_DEV_DEBUG="${CARGO_PROFILE_DEV_DEBUG:-0}"
      export CARGO_PROFILE_FAST_TEST_DEBUG="${CARGO_PROFILE_FAST_TEST_DEBUG:-${CARGO_PROFILE_DEV_DEBUG}}"
      export ACPMUX_BUILD_OVERRIDE="${ACPMUX_BUILD_OVERRIDE:-clippy-seed}"
      export CMUX_TUI_BUILD_COMMIT="${CMUX_TUI_BUILD_COMMIT:-clippy-seed}"
      export CMUX_TUI_BUILD_TIME="${CMUX_TUI_BUILD_TIME:-0}"
      if [[ -n "$channel_test_shard" ]]; then export ACPMUX_TEST_SHARD="$channel_test_shard"; else unset ACPMUX_TEST_SHARD; fi
      if [[ -n "$channel_test_rustflags" ]]; then export RUSTFLAGS="$channel_test_rustflags"; fi
      cargo test ${channel_test_profile_args[@]+"${channel_test_profile_args[@]}"} \
        "${prune_members[@]}" "${channel_test_acpmux_config[@]}" --locked --no-run --message-format=json
    ) >"$list" 2>/dev/null; then
      if channel_private_prune_dir "$channel_test_deps_dir" "$expected_deps"; then
        channel_prune_deps_dir "$channel_test_deps_dir" "$list" prefix-only
      fi
    fi
    rm -f "$list"
  }

  _prune_musl() {
    local list features cargo_build=(cargo build)
    if cargo zigbuild --version >/dev/null 2>&1; then cargo_build=(cargo zigbuild); fi
    features="$(../scripts/ci/acpmux-build-features.sh crates/acpmux-standalone/Cargo.toml "$channel_triple" 2>/dev/null || true)"
    list="$(mktemp "${TMPDIR:-/tmp}/channel-musl-artifacts.XXXXXX")" || return 0
    if CARGO_TARGET_DIR="$channel_musl_target" \
      CMUX_TUI_BUILD_COMMIT="$(git -C "$root" rev-parse HEAD)" \
      CMUX_TUI_GHOSTTY_COMMIT="$(git -C "$root/ghostty-next" rev-parse HEAD 2>/dev/null || echo unknown)" \
      CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 \
      "${cargo_build[@]}" --release --locked --target "$channel_triple" \
        --config profile.release.package.acpmux.codegen-units=16 \
        -p acpmux-standalone --bin acpmux-standalone ${features:+"$features"} \
        --message-format=json >"$list" 2>/dev/null; then
      if channel_private_prune_dir "$channel_musl_target/$channel_triple/release/deps" "$root/.build/cmux-tui-channel-musl-target/$channel_triple/release/deps"; then
        channel_prune_deps_dir "$channel_musl_target/$channel_triple/release/deps" "$list" exact
      fi
      if channel_private_prune_dir "$channel_musl_target/release/deps" "$root/.build/cmux-tui-channel-musl-target/release/deps"; then
        channel_prune_deps_dir "$channel_musl_target/release/deps" "$list" exact
      fi
    fi
    rm -f "$list"
  }

  if (( do_debug && do_musl )); then
    channel_prune_pair
  elif (( do_debug )); then
    _prune_debug
  elif (( do_musl )); then
    _prune_musl
  fi
}
channel_prune_pair() (
  # Both Cargo artifact-listing commands can compile. Reestablish the same
  # bounded jobserver, or serialize when the inherited budget is unavailable.
  # Keep cleanup and temporary jobserver state in this subshell.
  local musl_log p_musl
  if musl_log="$(mktemp "${TMPDIR:-/tmp}/channel-prune-musl.XXXXXX")"; then
    if channel_jobserver_init; then
      trap 'channel_jobserver_cleanup; rm -f "$musl_log"' EXIT
      (
        channel_jobserver_run _prune_musl >"$musl_log" 2>&1 || true
        printf '+' >&9
      ) &
      p_musl=$!
      channel_jobserver_run _prune_debug || true
      printf '+' >&9
      wait "$p_musl" || true
      cat "$musl_log" 2>/dev/null || true
      return 0
    fi
    rm -f "$musl_log"
  fi
  _prune_debug
  _prune_musl
)
channel_jobserver_cleanup() {
  if [[ -n "$channel_jobserver_flag" ]]; then
    exec 9>&-
  fi
  if [[ -n "$channel_jobserver_dir" ]]; then
    rm -f "$channel_jobserver_dir/tokens"
    rmdir "$channel_jobserver_dir"
  fi
  channel_jobserver_flag=""
  channel_jobserver_dir=""
}
channel_jobserver_init() {
  channel_jobserver_flag=""
  channel_jobserver_dir=""
  # An inherited jobserver owns this shell's implicit slot. Do not replace it.
  case "${CARGO_MAKEFLAGS:-} ${MAKEFLAGS:-} ${MFLAGS:-}" in *--jobserver-*) return 1 ;; esac
  # Bound the write to PIPE_BUF below; reject malformed/unreasonably large counts
  # before shell arithmetic. Unknown budgets and one slot use serial execution.
  [[ "${CARGO_BUILD_JOBS:-}" =~ ^[1-9][0-9]{0,3}$ ]] && (( CARGO_BUILD_JOBS >= 2 )) || return 1
  # FD 9 may already be an inherited target lifetime lease (or another
  # caller-owned descriptor). Never replace or close it. Serial Cargo is safe
  # in that case; the subshell probe does not alter this shell's descriptors.
  if ( : <&9 ) 2>/dev/null; then return 1; fi
  channel_jobserver_dir="$(mktemp -d /tmp/cmux-channel-js.XXXXXX)" || return 1
  if ! mkfifo "$channel_jobserver_dir/tokens" || ! exec 9<>"$channel_jobserver_dir/tokens"; then
    channel_jobserver_cleanup
    return 1
  fi
  channel_jobserver_flag="-j --jobserver-auth=fifo:$channel_jobserver_dir/tokens"
  # Each independent Cargo owns an implicit slot, so reserve BOTH up front.
  # Avoid a blocking write even if a caller supplied an excessive budget.
  if ! python3 -c 'import os, sys; n = int(sys.argv[1]); sys.exit(0 if n + 2 <= os.fpathconf(9, "PC_PIPE_BUF") and os.write(9, b"+" * n) == n else 1)' "$((CARGO_BUILD_JOBS - 2))"; then
    channel_jobserver_cleanup
    return 1
  fi
}
channel_jobserver_run() {
  # Preserve the daemon reuse decisions in the caller shell. Scope the
  # jobserver environment and descriptor redirection to this invocation.
  # Bash can still export an outer variable shadowed by a local unset.
  # Temporarily unexport the actual budget; keep its shell value and restore
  # the export attribute even on command or redirection failure.
  local channel_jobs_exported=0 channel_jobs_status=0
  if [[ $(declare -p CARGO_BUILD_JOBS) == declare\ -*x*\ CARGO_BUILD_JOBS=* ]]; then
    channel_jobs_exported=1
    export -n CARGO_BUILD_JOBS
  fi
  local -x MAKEFLAGS="$channel_jobserver_flag" CARGO_MAKEFLAGS="$channel_jobserver_flag"
  "$@" 9>&- || channel_jobs_status=$?
  if (( channel_jobs_exported )); then export CARGO_BUILD_JOBS; fi
  return "$channel_jobs_status"
}
channel_jobserver_build() {
  local status=0
  # The wrapper must return the reservation even if opening the build log fails.
  channel_jobserver_run "$@" >"$channel_build_log" 2>&1 || status=$?
  # Once the whole child has returned, transfer its implicit reservation to
  # the remaining Cargo. This also happens when the child fails.
  printf '+' >&9 || return 1
  return "$status"
}
channel_run_builds() {
  channel_build_rc=0
  channel_daemon_tests_ran=0
  channel_daemon_tests_reused=0
  channel_daemon_members_ran=()
  if channel_jobserver_init; then
    echo "channel: shared Cargo jobserver ($CARGO_BUILD_JOBS jobs, 2 implicit reservations)"
    trap 'channel_jobserver_cleanup' EXIT
    channel_build_t0=$SECONDS
    channel_jobserver_build channel_build_in_target &
    channel_build_pid=$!
    step "channel daemon tests" channel_jobserver_run channel_daemon_tests
    # Return the daemon reservation even if step skipped it due to fail-fast.
    printf '+' >&9 || { [[ "$first_rc" -ne 0 ]] || first_rc=1; }
    wait "$channel_build_pid" || channel_build_rc=$?
    channel_jobserver_cleanup
    trap - EXIT
  else
    echo "channel: serial builds (no shared jobserver)"
    step "channel daemon tests" channel_daemon_tests
    channel_build_t0=$SECONDS
    channel_build_in_target >"$channel_build_log" 2>&1 || channel_build_rc=$?
  fi
}
channel_build_in_target() (
  export CARGO_TARGET_DIR="$channel_musl_target"
  channel_build_acpmux
)

channel_candidate() {
  python3 - "$root" "$channel_out" "$channel_triple" "${channel_daemon_tests_reused:-0}" <<'PY'
import hashlib, json, os, re, subprocess, sys, time
root, out, triple, reused_flag = sys.argv[1:5]
commit = subprocess.check_output(["git", "-C", root, "rev-parse", "HEAD"], text=True).strip()
key = subprocess.check_output([sys.executable, os.path.join(root, "scripts/ci/cmux_tui_tree_key.py"), commit],
                              cwd=root, text=True).strip()
binary = os.path.join(out, "acpmux-" + triple)
digest = hashlib.sha256(open(binary, "rb").read()).hexdigest()
passed = failed = 0
for line in open(os.path.join(out, "daemon-tests.txt"), errors="replace"):
    m = re.match(r"test result: \w+\. (\d+) passed; (\d+) failed", line)
    if m:
        passed += int(m.group(1)); failed += int(m.group(2))
doc = {"schema": "cmux-channel-candidate/v1", "channel": "feat-cmux-next", "commit": commit, "key": key,
       "binaries": {"acpmux": {triple: {"sha256": digest, "size": os.path.getsize(binary)}}},
       "tests": {"filter": "cmux_next_", "passed": passed, "failed": failed,
                 **({"reused_all": True} if reused_flag == "1" else {})},
       "built_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
open(os.path.join(out, "candidate.json"), "w").write(json.dumps(doc, indent=1) + "\n")
print("channel candidate:", json.dumps(doc))
PY
}
if [[ "$mode" == channel ]]; then
  # A warm slot keeps .build: never hand back an older step's candidate.
  rm -rf "$channel_out"
  mkdir -p "$channel_out"
  # The roll lands on a fresh pool worker, so the slot's target is cold (step 8a2104ca at
  # 3edfb62c4, 2026-11-25: 2.2 GiB kept, 1201 s: daemon tests 784 s, of which the test build
  # 11m21s, then the musl build 348 s, run one after the other at a mean 4.8 of 32 cores).
  # Two changes, neither touching what the binary does:
  #  - No incremental compile here. sccache cannot cache an incremental unit ("429 not
  #    cacheable (incremental workspace crates...)"), so every workspace crate compiled from
  #    nothing on each roll; without it the crates this commit did not change come from the
  #    shared cache like the registry crates do.
  #  - The musl release build can run beside the daemon tests: different profile and target
  #    directories (cargo locks each apart), and the box was mostly idle. The candidate is
  #    still written only when both passed.
  export CARGO_INCREMENTAL=0
  step go ensure_go
  channel_build_log="$channel_out/acpmux-build.txt"
  # Its own target dir: one cargo target dir is one lock, so a shared one would make the build wait for the
  # tests instead of running beside them (ci-v2.md step 10b). Guard it once on toolchain/zig changes just
  # like CARGO_TARGET_DIR (already guarded above).
  channel_musl_target="$root/.build/cmux-tui-channel-musl-target"
  (export CARGO_TARGET_DIR="$channel_musl_target"; warm_target_guard)
  # Share the slot's Cargo job budget, or run serially if a shared budget cannot be established.
  channel_run_builds
  echo "=== step channel acpmux $channel_triple: channel_build_acpmux"
  cat "$channel_build_log"
  if [[ "$channel_build_rc" -eq 0 ]]; then
    step_rows+=("channel acpmux $channel_triple"$'\t'"pass"$'\t'"$((SECONDS - channel_build_t0))")
  else
    step_rows+=("channel acpmux $channel_triple"$'\t'"FAIL (exit $channel_build_rc)"$'\t'"$((SECONDS - channel_build_t0))")
    [[ "$first_rc" -ne 0 ]] || first_rc=$channel_build_rc
  fi
  step "channel prune targets" channel_prune_targets
  [[ "$first_rc" -ne 0 ]] || step "channel candidate" channel_candidate
  finish
fi
if [[ "$mode" == screen ]]; then
  if [[ ! -f "$root/cmux-screen/Cargo.toml" ]]; then
    echo "error: screen mode: no cmux-screen workspace at this commit" >&2
    exit 2
  fi
  export CARGO_TARGET_DIR="$root/.build/cmux-screen-target"
  cd "$root/cmux-screen"
  use_pinned_toolchain
  warm_target_guard
  step "screen go" ensure_go
  step "screen clippy" cargo clippy --locked --workspace --all-targets ${keep_going[@]+"${keep_going[@]}"} -- -D warnings
  step "screen test" cargo test --locked --workspace ${no_fail_fast[@]+"${no_fail_fast[@]}"} ${filter:+"$filter"}
  step "screen release build" cargo build --locked --release -p cmux-screen-host
  step "tailnet release build" cargo build --locked --release --manifest-path "$root/cmux-tui/Cargo.toml" -p cmux-tailnet
  finish
fi
copy_testhost() {
  mkdir -p "$root/.build/artifacts"
  cp "$CARGO_TARGET_DIR/release/cmux-remote-browser-testhost" "$root/.build/artifacts/cmux-remote-browser-testhost" || return 1
  ls -l "$root/.build/artifacts/cmux-remote-browser-testhost"
}
if [[ "$mode" == rb-testhost ]]; then
  export CARGO_TARGET_DIR="$root/.build/cmux-rb-testhost-target"
  cd "$root/cmux-tui/crates/cmux-remote-browser-testhost"
  warm_target_guard
  step "rb-testhost fmt" cargo fmt --check
  step "rb-testhost clippy" cargo clippy --locked --all-targets -- -D warnings
  step "rb-testhost test" cargo test --locked ${no_fail_fast[@]+"${no_fail_fast[@]}"} ${filter:+"$filter"}
  step "rb-testhost release build" cargo build --locked --release
  step "rb-testhost artifact" copy_testhost
  finish
fi
copy_vm_cli() {
  mkdir -p "$root/.build/artifacts"
  cp "$CARGO_TARGET_DIR/release/cmux-vm" "$root/.build/artifacts/cmux-vm" || return 1
  ls -l "$root/.build/artifacts/cmux-vm"
}
if [[ "$mode" == vm-cli ]]; then
  export CARGO_TARGET_DIR="$root/.build/cmux-vm-cli-target"
  cd "$root/workers/cmux-vm/cli"
  warm_target_guard
  step "vm-cli clippy" cargo clippy --locked --workspace --all-targets ${keep_going[@]+"${keep_going[@]}"} -- -D warnings
  step "vm-cli test" cargo test --locked --workspace ${no_fail_fast[@]+"${no_fail_fast[@]}"} ${filter:+"$filter"}
  step "vm-cli release build" cargo build --locked --release -p cmux-vm
  step "vm-cli artifact" copy_vm_cli
  finish
fi
# files-host: clippy and tests of cmux-tui/crates/cmux-files-host on macOS, then its release
# binary wrapped as the unsigned "cmux Files (dev).app" at
# .build/artifacts/cmux-files-host-dev-unsigned.zip (fetch it with --artifact) for
# scripts/cmux-next/sign-files-host-dev.sh (docs/cmux-files-host.md).
copy_files_host() {
  bash "$root/scripts/cmux-next/build-files-host-dev.sh" "$CARGO_TARGET_DIR/release/cmux-files-host" \
    "$root/.build/artifacts/cmux-files-host-dev-unsigned.zip"
}
if [[ "$mode" == files-host ]]; then
  CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$root/cmux-tui/target}"
  export CARGO_TARGET_DIR
  warm_target_guard
  step "files-host clippy" cargo clippy --locked -p cmux-files-host --all-targets -- -D warnings
  step "files-host test" cargo test --locked -p cmux-files-host ${no_fail_fast[@]+"${no_fail_fast[@]}"}
  step "files-host release build" cargo build --locked --release -p cmux-files-host
  step "files-host artifact" copy_files_host
  finish
fi
# The files --write may write: the shape snapshot, and the wire ledger where the crate has one.
api_compat_files=(cmux-tui/spec/api-compat.surface.json cmux-tui/spec/api-compat.wire.json)
# Packs those files (the ones present) into the step's artifact and says what --write changed.
api_compat_pack() {
  local files=() f stat
  for f in "${api_compat_files[@]}"; do [[ ! -f "$root/$f" ]] || files+=("$f"); done
  [[ "${#files[@]}" -gt 0 ]] || { echo "error: no api-compat spec file to return" >&2; return 1; }
  mkdir -p "$root/.build/artifacts"
  # No AppleDouble ._* entries from a macOS worker (bsdtar); GNU tar ignores the variable.
  COPYFILE_DISABLE=1 tar -C "$root" -cf "$root/.build/artifacts/api-compat-spec.tar" "${files[@]}" || return 1
  stat="$(git -C "$root" --no-pager diff --no-color --no-ext-diff --stat -- "${files[@]}")" || return 1
  if [[ -n "$stat" ]]; then
    echo "api-compat-write: changed: $stat"
  else
    echo "api-compat-write: ${files[*]} unchanged (already current)"
  fi
  echo "api-compat-write: .build/artifacts/api-compat-spec.tar holds ${files[*]}; run tar -xf on it at your checkout root"
}
if [[ "$mode" == api-compat ]]; then
  step "api-compat check" cargo run --locked -p cmux-api-compat --bin api-compat-check
  finish
fi
if [[ "$mode" == api-compat-write ]]; then
  # A warm slot keeps .build: never hand back an older step's files.
  rm -f "$root/.build/artifacts/api-compat-spec.tar"
  step "api-compat write" cargo run --locked -p cmux-api-compat --bin api-compat-check -- --write
  [[ "$first_rc" -ne 0 ]] || step "api-compat pack" api_compat_pack
  finish
fi
# panic: cmux-tui.yml's "Rust panic ratchet" step (Linux lint job), the same commands from the same
# directory (cmux-tui): production targets only, every workspace crate against its baseline.
panic_ratchet() {
  local flags rc=0 json="$root/.build/artifacts/panic-clippy.jsonl"
  read -r -a flags < <(printf '%s\n' "$(python3 ../scripts/cmux-next/rust_panic_ratchet.py --flags)")
  ((${#flags[@]})) || { echo "error: rust_panic_ratchet.py --flags printed no flags" >&2; return 3; }
  mkdir -p "$root/.build/artifacts"
  cargo clippy --workspace --lib --bins --locked --message-format=json -- "${flags[@]}" >"$json" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    # --message-format=json sends the compiler's errors to the file only: print them, so the log says why.
    echo "panic ratchet: cargo clippy failed (exit $rc) before the ratchet could count; its errors:" >&2
    python3 -c 'import json, sys
for line in open(sys.argv[1], errors="replace"):
    try: m = json.loads(line)
    except ValueError: continue
    msg = m.get("message") or {}
    if m.get("reason") == "compiler-message" and msg.get("level") in ("error", "error: internal compiler error"):
        sys.stderr.write(msg.get("rendered") or msg.get("message") or "")' "$json" || true
    return "$rc"
  fi
  python3 ../scripts/cmux-next/rust_panic_ratchet.py --clippy-json "$json"
}
if [[ "$mode" == panic ]]; then
  step go ensure_go
  step "panic ratchet" panic_ratchet
  finish
fi
# clippy, test and all build the whole cmux-tui workspace, cmux-tailnet with it (fmt only
# formats; the terminal crates, api-compat and acpmux-hot do not depend on cmux-tailnet).
if [[ "$mode" == clippy || "$mode" == test || "$mode" == all || "$mode" == duress ]]; then
  step go ensure_go
fi
if [[ "$mode" == fmt || "$mode" == all ]] && [[ "$shard_i" == 1 ]]; then
  # The it-binary crates' test files are checked per crate, with that crate's edition.
  step fmt bash "$script_dir/cmux-tui-fmt.sh" --check
fi
if [[ "$mode" == clippy || "$mode" == all ]] && [[ "$shard_i" == 1 ]]; then
  # The frozen holder fixture (cmux-holder-v3) is an old shipped holder, never edited: no new
  # lint may fail it (its own [lints] allow everything; `-D warnings` here would override them).
  step clippy cargo clippy --workspace --exclude cmux-holder-v3 --all-targets --locked ${keep_going[@]+"${keep_going[@]}"} -- -D warnings
fi
if [[ "$mode" == test || "$mode" == all ]]; then
  step "base-red list" load_base_red
  step "cargo-nextest" ensure_nextest
  step "workspace tests" workspace_tests
  if [[ -z "$filter" && "$shard_i" == 1 ]]; then
    step "doc tests" doc_tests
  fi
  # A Testbox or another host without a step reaper keeps what the run left.
  reap_leaked "at the end of the step"
  # Only after a build that cargo finished: a failed build lists no artifacts. Not after a run
  # with a crate scope: the prune keeps only the units that its own build lists, so it would
  # delete the units of every crate out of the scope from a target that other steps use.
  if [[ -z "$crate_scope" ]]; then
    step "prune target" prune_target
  else
    echo "prune: skipped (a crate scope builds a part of the workspace)"
  fi
fi
if [[ "$mode" == duress ]]; then
  [[ "$first_rc" == 0 ]] || finish
  duress_out="$root/.build/artifacts/acpmux-duress"
  mkdir -p "$duress_out"
  # A skipped bench must never reuse a previous warm checkout's report.
  FAST_CHECKS_OUT="$(mktemp -d "$duress_out/run.XXXXXXXX")"
  export FAST_CHECKS_OUT
  # Compile the exact target once and run its non-load tests before the explicit ignored bench.
  # Fail directly: a failed native counter check must not proceed to a load measurement.
  cargo test --locked --release -p acpmux --test duress_daemon
  ACPMUX_DURESS=1 cargo test --locked --release -p acpmux --test duress_daemon -- \
    --ignored --nocapture duress_bench ${duress_legs[@]+"${duress_legs[@]}"}
  test -s "$FAST_CHECKS_OUT/duress-bench.json"
  # The registered bench caller validates the report before recording measurement rows.
  cp "$FAST_CHECKS_OUT/duress-bench.json" "$duress_out/duress-bench.json"
fi
if [[ "$mode" == terminal ]]; then
  step "base-red list" load_base_red
  step "cargo-nextest" ensure_nextest
  step "terminal tests" workspace_tests
  reap_leaked "at the end of the step"
fi
finish
