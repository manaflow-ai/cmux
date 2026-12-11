#!/usr/bin/env bash
# The daemon parses the settings schema: `cargo test --locked -p cmux-config` on this tree (the schema is compiled into
# cmux-config; a schema it refuses, or a test that names a value the schema retired, is a daemon that would not start
# or a settings write it would refuse).
#
# Usage: scripts/cmux-next/cmux-config-schema-tests.sh [BASE_REV]
#   With BASE_REV, a red is judged against BASE_REV's own tree (a git worktree sharing the target dir): only a test
#   that fails here and passes there fails this script; a red BASE_REV has too is base debt, named as a warning.
#   A build that runs no test is always a failure.
#
# Why: cmux#76900 (2026-12-07) retired appearance.chromeStyle "flat-sidebar-line" from the schema while
# cmux-config/tests/set_default_removes.rs still wrote it. The PR's Rust tests are land-tier (ready-to-land); the PR was
# merged by hand without it, so nothing ran them, and base autofix stayed red from 2026-12-09 (run 48353199152).
# cmux-next-fast-gates.yml's settings-schema job runs this on every pull request that changes the schema or cmux-config.
set -euo pipefail

base="${1:-}"
root="$(git rev-parse --show-toplevel)"
tmp="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
log="$(mktemp "$tmp/cmux-config-tests.XXXXXX")"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$root/cmux-tui/target}"

failed() { sed -n 's/^test \(.*\) \.\.\. FAILED$/\1/p' "$1" | sort -u; }

if (cd "$root/cmux-tui" && cargo test --locked -p cmux-config 2>&1 | tee "$log" | tail -60); then
  echo "cmux-config tests pass with this tree's settings schema"
  exit 0
fi
# A stale Cargo.lock is named as such.
if python3 "$root/scripts/cmux-next/cargo-locks.py" explain "$log"; then exit 1; fi
if [[ -z "$(failed "$log")" ]]; then
  echo "::error title=cmux-config tests::cmux-config did not build or ran no test (see the log above)"
  exit 1
fi
if [[ -z "$base" ]]; then
  echo "::error title=cmux-config tests::fails with this tree's settings schema: $(failed "$log" | paste -sd ' ')"
  exit 1
fi

wt="$(mktemp -d "$tmp/cmux-config-base.XXXXXX")"
trap 'git -C "$root" worktree remove --force "$wt" >/dev/null 2>&1 || true' EXIT
git -C "$root" worktree add --detach "$wt" "$base" >/dev/null
base_log="$log.base"
(cd "$wt/cmux-tui" && cargo test --locked -p cmux-config > "$base_log" 2>&1) || true
new_failures="$(comm -23 <(failed "$log") <(failed "$base_log"))"
if [[ -n "$new_failures" ]]; then
  echo "::error title=cmux-config tests::fails here and passes on the base ($base): $(printf '%s\n' "$new_failures" | paste -sd ' ' -). Teach cmux-tui/crates/cmux-config the settings change (a choice retired from the schema, a key renamed) before it lands."
  exit 1
fi
echo "::warning title=cmux-config tests::also red on the base ($base), base debt, not this change's: $(failed "$log" | paste -sd ' ')"
