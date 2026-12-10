#!/usr/bin/env bash
# stamp-rebuild-units.sh: how many crates a new per-commit build stamp recompiles (hq handbook
# per-commit-stamp-rebuilds-the-library.md). It runs `cargo check` on the cmux-tui binaries three
# times in one target directory: once to warm it, then with CMUX_TUI_BUILD_COMMIT and
# CMUX_TUI_GHOSTTY_COMMIT set to stamp A, then to stamp B, as two adjacent commits' builds do. It
# prints each run's crate count and seconds, and the crates the A-to-B switch recompiled. Only
# binaries and leaf crates should appear there; a library in the list reads a stamp itself.
#
# Before and after: run it at a change's parent and at the change. A `cmux-ci test` job holds only
# the PR head, so the parent arm is the head with the change reversed:
#   cmux-ci test --setup rust -- bash -c 'scripts/measure/stamp-rebuild-units.sh'
#   cmux-ci test --setup rust -- bash -c 'git apply -R <(echo B64_OF_THE_DIFF | base64 -d) && scripts/measure/stamp-rebuild-units.sh'
# Measured on cmux#75367 (the stamps leave cmux-relay, cmux-browser-host and cmux-tui-lib).
set -u
root=$(git rev-parse --show-toplevel) || exit 2
cd "$root/cmux-tui" || exit 2
pkgs=(-p cmux-tui -p cmux-relay -p cmux-browser-host)
cargo metadata --no-deps --format-version 1 2>/dev/null | grep -q '"name":"acpmux-standalone"' && pkgs+=(-p acpmux-standalone)
out=$(mktemp -d "${TMPDIR:-/tmp}/stamp-rebuild-units.XXXXXX") || exit 2
trap 'rm -rf -- "$out"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
echo "host=$(hostname) $(uname -sm) cpus=$(getconf _NPROCESSORS_ONLN) RUSTC_WRAPPER=${RUSTC_WRAPPER:-none} packages=${pkgs[*]}"
run() {
  local stamp=$1 t0 rc
  t0=$(date +%s)
  CMUX_TUI_BUILD_COMMIT=$stamp CMUX_TUI_GHOSTTY_COMMIT=$stamp \
    cargo check "${pkgs[@]}" --bins --message-format=short >"$out/$stamp.log" 2>&1
  rc=$?
  grep -E '^ +(Compiling|Checking) ' "$out/$stamp.log" | awk '{print $2}' | sort -u >"$out/$stamp.units"
  echo "RESULT stamp=$stamp rc=$rc crates=$(wc -l <"$out/$stamp.units" | tr -d ' ') secs=$(($(date +%s) - t0))"
  [ "$rc" = 0 ] || { tail -20 "$out/$stamp.log"; return 1; }
}
run warm0 && run stampA && run stampB || exit 1
echo "RECOMPILED (stamp A to B): $(tr '\n' ' ' <"$out/stampB.units")"
