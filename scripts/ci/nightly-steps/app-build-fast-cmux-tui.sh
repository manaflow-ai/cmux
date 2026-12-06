#!/usr/bin/env bash
# nightly.yml build-nightly-app: "Build fast arm64 cmux-tui client". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
set -euo pipefail
cd cmux-tui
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
cargo build -p acpmux-cli --bin acpmux --release --locked --target aarch64-apple-darwin ${profile_argv[@]+"${profile_argv[@]}"} \
  $(../scripts/ci/acpmux-build-features.sh crates/acpmux/Cargo.toml aarch64-apple-darwin)
# The agent screen-detection plugin (its own Cargo workspace), which
# install-cmux-tui-client.sh installs beside cmux-tui as
# bin/cmux-agent-screen-detection, the name the daemon runs by default.
# Optional, like its publication: a failed build bundles none.
rm -f target/aarch64-apple-darwin/release/cmux-agent-screen-detection
CARGO_TARGET_DIR="$PWD/target" cargo build --manifest-path bindings/examples/rust-agent-screen-detection/Cargo.toml \
  --release --locked --target aarch64-apple-darwin \
  || echo "::warning title=agent screen detector missing::the fast nightly client bundles no cmux-agent-screen-detection"
binary="target/aarch64-apple-darwin/release/cmux-tui"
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
