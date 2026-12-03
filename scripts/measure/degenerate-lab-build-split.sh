#!/usr/bin/env bash
# Wall time of the degenerate lab's chat build (lab.py build, the command and environment its daemon and chat cells
# prebuild with, two cargo jobs) twice over one fresh target: cold, then again after cargo_target_strip.py removed
# the workspace crates, which is what a cell that restored cmux-next-degenerate-lab-seed.yml's R2 entry compiles.
# The difference is what the seed saves a cell. One line per pass:
#   pass=cold|seeded secs=N exit=N
# Usage (repository root; a 32 GB machine or larger): scripts/measure/degenerate-lab-build-split.sh
#   cmux-ci test --setup rust -- 'scripts/measure/degenerate-lab-build-split.sh'
set -uo pipefail
root="$(git rev-parse --show-toplevel)"
cd "$root"
target="${TMPDIR:-/tmp}/degenerate-lab-build-split-target"
rm -rf "$target"
export ACPMUX_BUILD_OVERRIDE=degenerate-lab CMUX_TUI_BUILD_COMMIT=degenerate-lab CMUX_TUI_BUILD_TIME=0
build() {
  local s rc=0
  s="$(date +%s)"
  python3 -I scripts/cmux-next/degenerate-lab/lab.py build --out "${TMPDIR:-/tmp}/degenerate-lab-build-split" \
    --target-dir "$target" > /dev/null 2>&1 || rc=$?
  echo "pass=$1 secs=$(( $(date +%s) - s )) exit=$rc"
}
build cold
cargo metadata --no-deps --format-version 1 --manifest-path cmux-tui/Cargo.toml > "${TMPDIR:-/tmp}/lab-split-metadata.json"
python3 -I scripts/ci/cargo_target_strip.py "$target" --cargo-metadata "${TMPDIR:-/tmp}/lab-split-metadata.json" > /dev/null
build seeded
