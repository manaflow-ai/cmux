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
mkdir -p "$dir/target" "$dir/cargo-home"
# An empty target dir left in the workspace would take the link inside it.
if [[ -e cmux-tui/target && ! -L cmux-tui/target ]]; then
  mv cmux-tui/target "$RUNNER_TEMP/shelf-target-empty-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
fi
ln -sfn "$dir/target" cmux-tui/target
echo "CARGO_HOME=$dir/cargo-home" >> "$GITHUB_ENV"
echo "shelf: warm target dir $dir ($(find "$dir/target" -maxdepth 3 -name deps -type d | wc -l) profile dirs)"
