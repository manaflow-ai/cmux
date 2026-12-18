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
cargo build -p cmux-tui --bin cmux-tui --bin cmux-tui-host --release --locked --target aarch64-apple-darwin ${profile_argv[@]+"${profile_argv[@]}"}
# The terminal holder, installed beside cmux-tui (its own invocation: std and libc only).
cargo build -p cmux-holder --bin cmux-holder --release --locked --target aarch64-apple-darwin ${profile_argv[@]+"${profile_argv[@]}"}
# The login-time pre-read reader has its own invocation so its std/libc-only
# dependency set does not unify with the daemon's. Older trees can predate the
# optional crate, so leave no stale output and skip it when the source is absent.
preread="$target_dir/aarch64-apple-darwin/release/cmux-launch-preread"
rm -f "$preread"
if [[ -f crates/cmux-launch-preread/Cargo.toml ]]; then
  cargo build -p cmux-launch-preread --bin cmux-launch-preread --release --locked --target aarch64-apple-darwin ${profile_argv[@]+"${profile_argv[@]}"}
fi
# Build acpmux-standalone so the shipped binary stays stamped while reusing the unstamped libacpmux
# already compiled for cmux-tui above.
cargo build -p acpmux-standalone --bin acpmux-standalone --release --locked --target aarch64-apple-darwin ${profile_argv[@]+"${profile_argv[@]}"} \
  $(../scripts/ci/acpmux-build-features.sh crates/acpmux-standalone/Cargo.toml aarch64-apple-darwin)
cp "$target_dir/aarch64-apple-darwin/release/acpmux-standalone" "$target_dir/aarch64-apple-darwin/release/acpmux"
# The agent screen-detection plugin (its own Cargo workspace), which
# install-cmux-tui-client.sh installs beside cmux-tui as
# bin/cmux-agent-screen-detection, the name the daemon runs by default.
# Optional, like its publication: a failed build bundles none.
rm -f "$target_dir/aarch64-apple-darwin/release/cmux-agent-screen-detection"
CARGO_TARGET_DIR="$target_dir" cargo build --manifest-path bindings/examples/rust-agent-screen-detection/Cargo.toml \
  --release --locked --target aarch64-apple-darwin \
  || echo "::warning title=agent screen detector missing::the fast nightly client bundles no cmux-agent-screen-detection"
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
