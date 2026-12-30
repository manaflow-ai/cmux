#!/usr/bin/env bash
# Run `cargo test <args>` for a hand-picked test selection in CI, and fail when
# the selection ran no test.
#
# usage: scripts/ci/cargo-test-selected.sh [--no-prism-cache] <cargo test args...>
#   e.g. scripts/ci/cargo-test-selected.sh -p cmux-tui-platform --lib platform::tests:: -- --test-threads=2
#
# libtest exits 0 when a name filter matches nothing ("0 passed; ... N filtered
# out"), so a selector left behind by a move (a test that changed crate or
# module) turns into a green step that runs nothing. After the platform crate
# split (f8e3500ec0df) four macOS cmux-tui.yml steps did exactly that. This
# wrapper sums the "test result:" lines of every test binary and exits 1 when
# no test passed or failed (ignored tests do not count: they did not run).
# A failing cargo run keeps its own exit status. Output is not filtered.
# Test: scripts/cmux-next/tests/cargo-test-selected.test.sh.
set -euo pipefail

no_prism_cache=0
if [[ "${1:-}" == "--no-prism-cache" ]]; then
  no_prism_cache=1
  shift
fi

if [[ $# -eq 0 || "$1" == "--" ]]; then
  echo "usage: cargo-test-selected.sh <cargo test args...> (a test selection is required)" >&2
  exit 2
fi

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT
log="$tmpdir/cargo.log"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
verdict_py="$here/cargo_test_verdict.py"
prism_repo="$(cd "$here/../.." && pwd)"
prism_state="$tmpdir/prism.state.json"
prism_verdict="$tmpdir/prism.verdict.txt"
prism_active=0

if [[ "$no_prism_cache" -eq 0 \
  && "${CMUX_PRISMD_DISABLE:-0}" != "1" \
  && "${CMUX_SELECTED_TEST_NO_PRISM_CACHE:-0}" != "1" \
  && "${CMUX_RUST_PARITY_NO_PRISM_CACHE:-0}" != "1" \
  && -e "$prism_repo/.git" \
  && -f "$verdict_py" ]] \
  && command -v python3 >/dev/null 2>&1; then
  prism_extra="$(python3 -I -c 'import json, sys; print(json.dumps({"cwd": sys.argv[1], "argv": sys.argv[2:]}, separators=(",", ":")))' "$PWD" "$@" 2>/dev/null || true)"
  if [[ -n "$prism_extra" ]]; then
    prism_active=1
    if python3 -I "$verdict_py" prism-check \
      --repo "$prism_repo" --mode selected-test --extra "$prism_extra" \
      --state "$prism_state" --verdict-out "$prism_verdict" >/dev/null 2>&1; then
      cached_line="$(tr -d '\r\n' < "$prism_verdict" 2>/dev/null || true)"
      if [[ "$cached_line" =~ ^ran=([1-9][0-9]*)$ ]]; then
        echo "cargo-test-selected: prismd L1 AC hit (reused ${BASH_REMATCH[1]} passed test(s))"
        echo "cargo-test-selected: ${BASH_REMATCH[1]} test(s) ran for: cargo test $*"
        exit 0
      fi
    fi
  fi
fi

status=0
cargo test "$@" | tee "$log" || status=$?
if [[ $status -ne 0 ]]; then
  exit "$status"
fi

ran=$(awk '/^test result: /{
  for (i = 1; i <= NF; i++) {
    if ($(i+1) ~ /^passed;?$/ || $(i+1) ~ /^failed;?$/) n += $i
  }
} END { print n + 0 }' "$log")

if [[ "$ran" -eq 0 ]]; then
  echo "::error::cargo test $* ran no test: the selection matches no test (moved or renamed?). Point it at the test's current crate and path." >&2
  exit 1
fi

if [[ "$prism_active" -eq 1 && -s "$prism_state" ]]; then
  printf 'ran=%s\n' "$ran" > "$prism_verdict"
  python3 -I "$verdict_py" prism-record \
    --repo "$prism_repo" --state "$prism_state" --verdict-file "$prism_verdict" >/dev/null 2>&1 || true
fi

echo "cargo-test-selected: $ran test(s) ran for: cargo test $*"
