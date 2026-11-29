#!/usr/bin/env bash
# cmux-next.yml swift-test: "Test sidebar layout reducer".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
# It runs in the step's working-directory, cmux-tui.
if [ -n "$WARM_TARGET" ]; then
  # shellcheck disable=SC1091
  source ../scripts/ci/fleet-rust-cache.sh
  if dir="$(fleet_rust_target_dir layout-reducer-tip "" "$PWD")"; then
    mkdir -p "$dir" && export CARGO_TARGET_DIR="$dir"
    echo "layout reducer: warm target dir $dir"
  fi
fi
cargo test -p cmux-layout-reducer --locked
