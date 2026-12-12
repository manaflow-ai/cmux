#!/usr/bin/env bash
# Detector: a runner refused by the disk floor is named, with its free GiB, in the error and the step summary.
# On 2026-12-08 three daemon-test runs died on runner disk and the run page never said which runner.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
summary="$work/summary.md"
# A copy in a scratch repo layout: floor removes <repo>/cmux-tui/target, which must never be a real checkout's.
mkdir -p "$work/fake/scripts/ci" "$work/fake/cmux-tui" "$work/tmp"
cp "$repo/scripts/ci/cmux-tui-test-target.sh" "$work/fake/scripts/ci/"
status=0
GITHUB_ACTIONS=true GITHUB_REPOSITORY=manaflow-ai/cmux RUNNER_NAME=test-runner-7 GITHUB_STEP_SUMMARY="$summary" \
  CMUX_TUI_TEST_TARGET_BUILD_FLOOR_GIB=999999999 CMUX_TUI_TEST_TARGET_HARD_FLOOR_GIB=999999999 TMPDIR="$work/tmp" \
  bash "$work/fake/scripts/ci/cmux-tui-test-target.sh" floor >"$work/out" 2>"$work/err" || status=$?
fail() { echo "FAIL: $*"; echo "--- stderr"; cat "$work/err"; exit 1; }
[[ $status -ne 0 ]] || fail "floor passed under an impossible floor"
grep -q '^::error title=runner disk under the floor on test-runner-7::runner test-runner-7 refused: [0-9]* GiB free here' "$work/err" \
  || fail "the error does not name the runner and its free GiB"
grep -q 'retry lands elsewhere' "$work/err" && fail "the error still claims a retry lands elsewhere"
grep -q 'runner test-runner-7 refused' "$summary" || fail "the step summary does not name the runner"
echo "PASS: floor refusal names runner and free GiB"
