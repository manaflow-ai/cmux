#!/usr/bin/env bash
# nightly.yml build-nightly-app: "Start building fast arm64 cmux-tui client". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
set -euo pipefail

state="$RUNNER_TEMP/nightly-helper-builds"
target_dir="$state/fast-cmux-tui-target"
case "${1:-build}" in
  start)
    # The fast TUI build can use the idle cores while Swift, package setup and web bundles run.
    mkdir -p "$target_dir"
    if [[ -n "${GITHUB_ENV:-}" ]]; then
      echo "CMUX_TUI_FAST_TARGET_DIR=$target_dir" >> "$GITHUB_ENV"
    fi
    export CARGO_TARGET_DIR="$target_dir" CMUX_TUI_FAST_TARGET_DIR="$target_dir"
    exec python3 scripts/ci/background_build.py start --state "$state" fast-cmux-tui -- \
      bash "$0" build
    ;;
  join)
    python3 scripts/ci/background_build.py join --state "$state" fast-cmux-tui
    exit 0
    ;;
  build)
    ;;
  *)
    echo "usage: $0 [start|join|build]" >&2
    exit 2
    ;;
esac

cd cmux-tui
target_dir="${CARGO_TARGET_DIR:-$PWD/target}"
export CARGO_TARGET_DIR="$target_dir"
unset CMUX_GHOSTTY_SRC
CMUX_TUI_BUILD_COMMIT="$(git -C .. rev-parse HEAD)"
CMUX_TUI_GHOSTTY_COMMIT="$(git -C ../ghostty-next rev-parse HEAD)"
export CMUX_TUI_BUILD_COMMIT CMUX_TUI_GHOSTTY_COMMIT
# The build profile the tree's shipped legs use off main (scripts/cmux-next/cmux-tui-build-profiles.json
# shipped.release_profile; scripts/ci/cmux-tui-release-profile.sh says what it adds to each build).
source ../scripts/ci/cmux-tui-release-profile.sh \
  "$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["shipped"]["release_profile"])' ../scripts/cmux-next/cmux-tui-build-profiles.json)"
profile_argv=(${CMUX_TUI_RELEASE_PROFILE_ARGV[@]+"${CMUX_TUI_RELEASE_PROFILE_ARGV[@]}"})
# Start the agent screen-detection plugin (its own Cargo workspace) concurrently in its own
# target dir so it compiles alongside the main workspace without contending on Cargo's target lock.
# Optional, like its publication: a failed build bundles none.
screen_detect_dst="$target_dir/aarch64-apple-darwin/release/cmux-agent-screen-detection"
screen_detect_target_dir="$target_dir-screen-detection"
rm -f "$screen_detect_dst"
screen_detect_pid=""
cleanup_screen_detect() {
  if [[ -n "${screen_detect_pid:-}" ]]; then
    kill "$screen_detect_pid" 2>/dev/null || true
    wait "$screen_detect_pid" 2>/dev/null || true
  fi
}
trap cleanup_screen_detect EXIT
CARGO_TARGET_DIR="$screen_detect_target_dir" cargo build \
  --manifest-path bindings/examples/rust-agent-screen-detection/Cargo.toml \
  --release --locked --target aarch64-apple-darwin &
screen_detect_pid=$!

# Build cmux-tui, cmux-tui-host, and cmux-holder in one Cargo invocation to avoid restarting
# Cargo (cmux-holder depends only on std, libc, and cmux-flow-trace with no extra features).
cargo build -p cmux-tui --bin cmux-tui --bin cmux-tui-host -p cmux-holder --bin cmux-holder \
  --release --locked --target aarch64-apple-darwin ${profile_argv[@]+"${profile_argv[@]}"}
# The login-time pre-read reader has its own invocation so its std/libc-only
# dependency set does not unify with the daemon's. Older trees can predate the
# optional crate, so leave no stale output and skip it when the source is absent.
preread="$target_dir/aarch64-apple-darwin/release/cmux-launch-preread"
rm -f "$preread"
if [[ -f crates/cmux-launch-preread/Cargo.toml ]]; then
  cargo build -p cmux-launch-preread --bin cmux-launch-preread --release --locked --target aarch64-apple-darwin ${profile_argv[@]+"${profile_argv[@]}"}
fi
# Build acpmux-standalone separately so its feature flags do not alter workspace feature
# unification while reusing the unstamped libacpmux already compiled for cmux-tui above.
cargo build -p acpmux-standalone --bin acpmux-standalone --release --locked --target aarch64-apple-darwin ${profile_argv[@]+"${profile_argv[@]}"} \
  $(../scripts/ci/acpmux-build-features.sh crates/acpmux-standalone/Cargo.toml aarch64-apple-darwin)
cp "$target_dir/aarch64-apple-darwin/release/acpmux-standalone" "$target_dir/aarch64-apple-darwin/release/acpmux"

# Join the concurrent agent screen-detection plugin build and stage its binary beside cmux-tui.
screen_detect_rc=0
wait "$screen_detect_pid" || screen_detect_rc=$?
screen_detect_pid=""
if [[ "$screen_detect_rc" -eq 0 && -f "$screen_detect_target_dir/aarch64-apple-darwin/release/cmux-agent-screen-detection" ]]; then
  cp "$screen_detect_target_dir/aarch64-apple-darwin/release/cmux-agent-screen-detection" "$screen_detect_dst"
else
  echo "::warning title=agent screen detector missing::the fast nightly client bundles no cmux-agent-screen-detection"
fi
binary="$target_dir/aarch64-apple-darwin/release/cmux-tui"
test -x "$binary"
probe="$($binary remote-probe --json)"
PROBE="$probe" EXPECTED_COMMIT="$CMUX_TUI_BUILD_COMMIT" python3 - <<'PY'
import json
import os

probe = json.loads(os.environ["PROBE"])
expected = os.environ["EXPECTED_COMMIT"]
if probe.get("build_identity") != expected:
    raise SystemExit(
        f"cmux-tui build identity {probe.get('build_identity')!r} != {expected!r}"
    )
if "wireguard-hub" not in probe.get("capabilities", []):
    raise SystemExit("fast cmux-tui client lacks wireguard-hub capability")
PY
