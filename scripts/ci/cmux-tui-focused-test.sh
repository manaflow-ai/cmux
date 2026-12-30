#!/usr/bin/env bash
# Focused cmux-tui verification: run the Rust tests whose names contain FILTER, or fail.
# Usage (from cmux-tui/): ../scripts/ci/cmux-tui-focused-test.sh FILTER [libtest args...]
#
# cmux-tui.yml runs this in focused mode on Linux (`test`) AND on macOS (`macos`), so a
# filtered dispatch proves the filter on both hosts (cx-jcfoz: the macOS job ran only fixed
# groups and reported green without running the filter; a macOS-only regression landed).
# A filter that selects no test, or only ignored tests, fails loudly instead of passing.
# CMUX_TUI_FOCUSED_ALLOW_NONE_ON_HOST=1 (both jobs) lets a host with no matching test pass:
# host-only test files (#![cfg(target_os = "linux")], macOS-only tests) compile to nothing
# on the other host. With $GITHUB_OUTPUT set, the script writes `selected=N` (the runnable
# tests on this host); hosted verification fails the run when both hosts selected 0.
# Extra args go to the final libtest run (macOS passes --test-threads=2: process-heavy CLI
# tests exceed the smaller runner's child-process limit).
set -euo pipefail
filter="${1:?usage: cmux-tui-focused-test.sh FILTER [libtest args...]}"
shift
tmp="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
here="$(cd "$(dirname "$0")" && pwd)"
prism_repo="$(cd "$here/../.." && pwd)"
prism_state=""
prism_verdict_out=""

prism_focused_check() {
  local extra_sig="$1" is_relay="$2"
  [[ -e "$prism_repo/.git" && -f "$here/cargo_test_verdict.py" ]] || return 1
  [[ "${CMUX_PRISMD_DISABLE:-0}" != "1" && "${CMUX_TUI_FOCUSED_NO_PRISM_CACHE:-0}" != "1" ]] || return 1
  prism_state="$(mktemp "${tmp%/}/cmux-tui-focused-prism-state.XXXXXX")"
  prism_verdict_out="$(mktemp "${tmp%/}/cmux-tui-focused-prism-verdict.XXXXXX")"
  if python3 -I "$here/cargo_test_verdict.py" prism-check \
    --repo "$prism_repo" --mode focused-test --extra "$extra_sig" \
    --state "$prism_state" --verdict-out "$prism_verdict_out" >/dev/null 2>&1; then
    local cached_line=""
    cached_line="$(tr -d '\r\n' < "$prism_verdict_out" 2>/dev/null || true)"
    if [[ "$is_relay" == "1" ]]; then
      if [[ "$cached_line" == "selected=relay" ]]; then
        echo "cmux-tui focused tests: '$filter' reused from prismd L1 AC"
        rm -f "$prism_state" "$prism_verdict_out"
        return 0
      fi
    elif [[ "$cached_line" =~ ^selected=([0-9]+)$ ]]; then
      local cached_n="${BASH_REMATCH[1]}"
      if [[ "$cached_n" -gt 0 || "${CMUX_TUI_FOCUSED_ALLOW_NONE_ON_HOST:-}" == "1" ]]; then
        if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
          echo "selected=$cached_n" >> "$GITHUB_OUTPUT"
        fi
        echo "cmux-tui focused tests: '$filter' reused from prismd L1 AC (selected=$cached_n)"
        rm -f "$prism_state" "$prism_verdict_out"
        return 0
      fi
    fi
  fi
  rm -f "$prism_verdict_out"
  prism_verdict_out=""
  return 1
}

prism_focused_record() {
  local verdict_line="$1"
  [[ -n "$prism_state" && -s "$prism_state" && -f "$here/cargo_test_verdict.py" ]] || {
    [[ -z "$prism_state" ]] || rm -f "$prism_state"
    return 0
  }
  local vf
  vf="$(mktemp "${tmp%/}/cmux-tui-focused-prism-rec.XXXXXX")"
  printf '%s\n' "$verdict_line" > "$vf"
  python3 -I "$here/cargo_test_verdict.py" prism-record \
    --repo "$prism_repo" --state "$prism_state" --verdict-file "$vf" >/dev/null 2>&1 || true
  rm -f "$vf" "$prism_state"
}

if [[ "$filter" == "chatmux_relay" || "$filter" == "chatmux-relay" ]]; then
  # Cargo test names do not include their package name. Keep this explicit selector so
  # focused verification can exercise the relay crate instead of silently selecting zero tests.
  relay_sig="relay|filter=${filter}|args=$*"
  if prism_focused_check "$relay_sig" 1; then
    exit 0
  fi
  cargo test -p chatmux-relay --locked -- "$@"
  prism_focused_record "selected=relay"
  exit 0
fi
# Build first: a cold compile can be quiet for minutes, a listing never is. Each test binary
# lists in seconds, so a listing quiet for 3 minutes is a hung binary: the watchdog names it
# (its last line is cargo's `Running ... (target/debug/deps/NAME)`), samples its stack on
# macOS and ends it. Before, a cmux_tui binary that hung while listing ran into the job's
# 40 minute timeout with only "The operation was canceled." (2026-11-08: 2 of 13 macOS
# jobs, runs 42458823348 and 42461695724; the second job queued on that host waited for it).
# Only the packages that can hold such a test, read from their sources (cmux-tui-test-packages.py), with what cargo
# says they depend on. The whole workspace is 247 packages: one filter took about 30 minutes and over 30 GB on a Mac,
# and filled two of them (runs 51829098591 and 51829109116, 2026-12-25). No answer builds the workspace, as before.
picked="$(python3 "$here/cmux-tui-test-packages.py" "$filter")" || picked=--workspace
read -ra packages < <(printf '%s\n' "${picked:---workspace}")
echo "cmux-tui focused tests: '$filter' can be in: ${packages[*]}"
focused_sig="focused|filter=${filter}|packages=${packages[*]}|allow_none=${CMUX_TUI_FOCUSED_ALLOW_NONE_ON_HOST:-0}|args=$*"
if prism_focused_check "$focused_sig" 0; then
  exit 0
fi
cargo test "${packages[@]}" --locked --no-run "$filter"
watchdog="$here/hung_test_watchdog.py"
list_tests() {
  python3 "$watchdog" --silence-seconds "${CMUX_TUI_FOCUSED_LIST_SILENCE_SECONDS:-180}" \
    --label "cmux-tui test listing" -- cargo test "${packages[@]}" --locked "$filter" -- --list "$@"
}
list_tests | tee "$tmp/cmux-tui-focused-tests.txt"
normal_names="$tmp/cmux-tui-focused-normal.txt"
grep -E ': test$' "$tmp/cmux-tui-focused-tests.txt" | sort > "$normal_names" || true
ignored_names="$tmp/cmux-tui-focused-ignored.txt"
ignored_listing="$tmp/cmux-tui-focused-ignored-list.txt"
# The ignored pass goes to a file, so a hang or a cargo failure there prints what it captured
# (the watchdog's error, the binary it named and its stack) before failing.
status=0
list_tests --ignored > "$ignored_listing" || status=$?
if (( status != 0 )); then
  cat "$ignored_listing"
  [[ -z "$prism_state" ]] || rm -f "$prism_state"
  exit "$status"
fi
grep -E ': test$' "$ignored_listing" | sort > "$ignored_names" || [[ "$?" -eq 1 ]]
runnable_names="$tmp/cmux-tui-focused-runnable.txt"
comm -23 "$normal_names" "$ignored_names" > "$runnable_names" || true
if [[ ! -s "$runnable_names" && -s "$ignored_names" ]]; then
  echo "::error::test_filter '$filter' matches only ignored tests" >&2
  [[ -z "$prism_state" ]] || rm -f "$prism_state"
  exit 1
fi
selected="$(grep -c . "$runnable_names" || true)"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "selected=${selected:-0}" >> "$GITHUB_OUTPUT"
fi
if [[ ! -s "$normal_names" ]]; then
  if [[ "${CMUX_TUI_FOCUSED_ALLOW_NONE_ON_HOST:-}" == "1" ]]; then
    echo "::notice::test_filter '$filter' selects no Rust test on this host; hosted verification fails the run only if the other host selects none too"
    prism_focused_record "selected=0"
    exit 0
  fi
  echo "::error::test_filter '$filter' selected no Rust tests" >&2
  [[ -z "$prism_state" ]] || rm -f "$prism_state"
  exit 1
fi
cargo test "${packages[@]}" --locked --no-fail-fast "$filter" -- "$@"
prism_focused_record "selected=${selected:-0}"
