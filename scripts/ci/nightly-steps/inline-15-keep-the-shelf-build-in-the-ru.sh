#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job check-nightly-app-store-shelf).
set -eo pipefail
set -euo pipefail
if [[ -d cmux-tui/target/debug/deps && ! -L cmux-tui/target ]]; then
  echo "shelf: this workspace already holds a build; kept"
  exit 0
fi
# shellcheck disable=SC1091
source scripts/ci/fleet-rust-cache.sh
dir="$(fleet_rust_target_dir app-store-shelf "" "$PWD/cmux-tui")"
# One CARGO_HOME per host for every slot and toolchain: <root>/app-store-shelf/cargo-home, the path
# .github/workflows/app-store-shelf-cargo-seed.yml seeds under. scripts/ci/app-store-shelf-cargo-key.sh hashes
# CARGO_HOME into the R2 key, and the per-slot <dir>/cargo-home this used before never matched the seed's: nightly
# run 48981756705 (2026-12-12) found no R2 entry on a host whose slot was empty and built 760 crates cold, 31 min
# against 16. Cargo locks a shared CARGO_HOME itself. Detector: tests/test_shelf_cargo_home_canonical.py.
cargo_home="${dir%/*/*}/cargo-home"
mkdir -p "$dir/target" "$cargo_home"
# An empty target dir left in the workspace would take the link inside it.
if [[ -e cmux-tui/target && ! -L cmux-tui/target ]]; then
  mv cmux-tui/target "$RUNNER_TEMP/shelf-target-empty-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
fi
ln -sfn "$dir/target" cmux-tui/target
echo "CARGO_HOME=$cargo_home" >> "$GITHUB_ENV"
echo "shelf: warm target dir $dir ($(find "$dir/target" -maxdepth 3 -name deps -type d | wc -l) profile dirs)"
