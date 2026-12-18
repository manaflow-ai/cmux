#!/usr/bin/env bash
# cmux-next.yml "cmux-next daemon tests" as one build-fleet step (`cmux-ci run --script`, from a fresh checkout
# of the commit on a fleet Mac the controller admits by its capacity ledger), so the job's runner only waits.
# Leo, 2026-11-29 (paraphrased): single-label runners must stop taking over entire Macs; follow CI v2 /
# RFD 0030 (a runner is a slot that routes steps to machines granted by capacity).
#
# It runs the job's own steps, in the job's order, with the same scripts and limits:
#   web bundles (scripts/ci/ensure-web-bundles.sh), swift build --build-tests, string catalogs, the
#   layout-reducer FFI lockfile clean, the same-tree cmux-tui fetch, its daemon capability check, the
#   live-daemon suites and the state-resource regressions.
# Not here, so the workflow only routes a run here when they do not apply: the generated-files fold
# (path_route generated_host == daemon-test, whose verdict is the Mac job's output), the base exports pack,
# the same-inputs reuse lookup and the artifact uploads.
#
# Inputs (env, passed with `cmux-ci run --env`): CMUX_TUI_TREE_KEY, CMUX_TUI_TREE_PUBLISHER_SHA,
# CMUX_CI_XCODE_APP, CMUX_CI_REQUIRED_MACOS_SDK_MAJOR.
# Exit 0 only when every step that ran passed; the summary names each step and its exit.
set -uo pipefail

root="$(git rev-parse --show-toplevel)"
cd "$root"
work="${RUNNER_TEMP:-}"
if [[ -z "$work" ]]; then
  work="$(mktemp -d "${TMPDIR:-/tmp}/daemon-test-step.XXXXXX")"
fi
export RUNNER_TEMP="$work"
# The job's step scripts write GITHUB_ENV/GITHUB_OUTPUT; a fleet step has neither, so they go to files here
# and GITHUB_ENV is read back after each step, as Actions does between steps.
export GITHUB_ENV="${GITHUB_ENV:-$work/github-env}" GITHUB_OUTPUT="${GITHUB_OUTPUT:-$work/github-output}"
export GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY:-$work/summary.md}"
: >>"$GITHUB_ENV"; : >>"$GITHUB_OUTPUT"
# The job's own acpmux home, so a test's daemon never meets the host's.
export ACPMUX_HOME="$work/acpmux-home" ACPMUX_SOCKET=""
rm -rf "$ACPMUX_HOME" && mkdir -m 700 "$ACPMUX_HOME"
# The job asks for a GUI session on a mini (CMUX_TEST_REQUIRE_GUI=1); do the same when the step's user has
# one; without one the GUI suites skip, as on a hosted runner.
if launchctl print "gui/$(id -u)" >/dev/null 2>&1; then
  export CMUX_TEST_REQUIRE_GUI=1
fi

load_env() {
  local line
  while IFS= read -r line; do
    [[ "$line" == *=* && "$line" != *"<<"* ]] && export "${line?}"
  done <"$GITHUB_ENV"
}

results=()
failed=0
# step NAME DIR TIMEOUT_MIN CMD...: run CMD in DIR under the job's per-step limit, record its exit, go on.
step() {
  local name="$1" dir="$2" minutes="$3" status=0 start
  shift 3
  start=$(date +%s)
  echo "::group::$name"
  ( cd "$root/$dir" && exec "${timeout_cmd[@]}" $((minutes * 60)) "$@" ) || status=$?
  echo "::endgroup::"
  load_env
  results+=("$name: exit $status ($(( $(date +%s) - start ))s)")
  if [[ "$status" -ne 0 ]]; then
    failed=1
    echo "::error title=cmux-next daemon tests (fleet)::$name failed (exit $status)"
  fi
  return "$status"
}

# scripts/ci/timeout.sh: GNU timeout, gtimeout or a perl watchdog, so a Mac runner bounds the step the same way.
timeout_cmd=(bash "$root/scripts/ci/timeout.sh" --kill-after=30)

finish() {
  pkill -u "$(id -u)" -f "$ACPMUX_HOME" 2>/dev/null || true
  rm -rf "$ACPMUX_HOME"
  echo "cmux-next daemon tests (fleet step):"
  printf -- '- %s\n' "${results[@]}"
  exit "$failed"
}

pkg=Packages/macOS/CmuxNext
# Bound the warm workspace's .build on every exit (finish, an early exit or a TERM), by size and by free disk.
trap 'bash "$root/scripts/ci/swiftpm-build-cap.sh" "$root/$pkg" 24' EXIT
sampler=../../../scripts/cmux-next/swift-test-with-hang-sampler.sh

step "Select Xcode" . 5 ./scripts/select-ci-xcode.sh || finish
step "Web bundles" . 30 bash scripts/ci/ensure-web-bundles.sh || true
# Match the Swift test step's debug, index and worker settings on every invocation.
# Older checkouts can predate the shared helper.
swift_test_debug_info_args=()
if [[ -f "$root/scripts/ci/swift-test-debug-info.sh" ]]; then
  # shellcheck source=../swift-test-debug-info.sh
  source "$root/scripts/ci/swift-test-debug-info.sh" || exit 2
fi
built=0
bash "$root/scripts/ci/swiftpm-build-cap.sh" "$root/$pkg" 18 24
if step "Build package and tests" "$pkg" 60 swift build --build-tests ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"}; then
  built=1
fi
[[ "$built" == 1 ]] || finish
step "Compile string catalogs into the resource bundles" "$pkg" 10 ../../../scripts/cmux-next/compile-string-catalogs.sh || true
lock=cmux-tui/crates/cmux-app-ffi/Cargo.lock
if git ls-files --error-unmatch "$lock" >/dev/null 2>&1; then
  git checkout -- "$lock"
else
  rm -f "$lock"
fi
CMUX_TUI_TREE_WAIT_SECONDS=120 step "Fetch the same-tree cmux-tui" . 50 scripts/cmux-next/pin-cmux-tui.sh fetch || finish
step "Check the same-tree cmux-tui serves the app's daemon capabilities" . 2 scripts/cmux-next/check-daemon-capabilities.sh || true
CMUX_NEXT_TEST_HANG_SECONDS=900 SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=6 \
  step "Run the live-daemon suites" "$pkg" 20 "$sampler" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --skip-build \
  --filter '^(CmuxNextDaemonTests|CmuxNextMobileTests)\.|FirstLaunchTests|MarkdownPageFindTests|FileSourceSwitchTests|ClassicImportTests|ClassicMigrationTests|ClassicUpgradeSimulationTests' \
  --skip BranchStateResourcesTests || true
CMUX_NEXT_TEST_HANG_SECONDS=480 step "Run state-resource regressions" "$pkg" 10 \
  "$sampler" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} --skip-build --no-parallel --filter BranchStateResourcesTests || true
finish
