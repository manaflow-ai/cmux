#!/usr/bin/env bash
# cmux-next.yml "cmux NEXT DEV Release compile" (cmux-scheme-compile on a dev_daily dispatch) as one build-fleet
# step (`cmux-ci run --script`, from a fresh checkout of the commit on a fleet Mac the controller admits by its
# capacity ledger), so the job's runner only waits.
# Leo, 2026-11-29 (paraphrased): single-label runners must stop taking over entire Macs; follow CI v2 /
# RFD 0030 (a runner is a slot that routes steps to machines granted by capacity).
#
# It runs the job's own compile steps, in the job's order, with the same scripts and limits: select the CI
# Xcode, the same-tree cmux-tui fetch, Rust, the in-tree acpmux, the web bundles, then
# scripts/cmux-next/compile-dev-release.sh with the job's Release settings. The zip lands at
# .build/artifacts/cmux-next-dev-release.app.zip, which the waiter fetches (`--artifact`) and uploads as the
# job's cmux-next-dev-daily-unsigned-<sha> artifact.
# Not here, so the workflow routes no run here when they apply: the REF capture (hybrid_ref_capture), the
# same-inputs reuse lookup and its record, the Blacksmith compile cache and the host cache record. The step
# compiles with the compilation cache off (compile-dev-release.sh's non-host path, whole-module).
#
# Inputs (env, `cmux-ci run --env`): CMUX_DEV_RUN_ID, CMUX_DEV_RUN_ATTEMPT, DEV_DAILY_SHA, CMUX_TUI_TREE_KEY, CMUX_TUI_TREE_PUBLISHER_SHA,
# CMUX_CI_XCODE_APP, CMUX_CI_REQUIRED_MACOS_SDK_MAJOR, CMUX_NEXT_SWIFT_COMPILATION_MODE.
# Exit 0 only when every step passed; the summary names each step and its exit.
set -uo pipefail

root="$(git rev-parse --show-toplevel)"
cd "$root" || exit 1
# On the work volume, not in a fleet step's small TMPDIR image (lib/build-scratch.sh): the
# Release DerivedData goes in RUNNER_TEMP below.
# shellcheck source=scripts/cmux-next/lib/build-scratch.sh
source scripts/cmux-next/lib/build-scratch.sh
work="$(cmux_next_build_scratch_dir dev-release-step)" || exit 1
trap 'rm -rf -- "$work"' EXIT
# The job's step scripts write GITHUB_ENV/GITHUB_OUTPUT; a fleet step has neither, so they go to files here
# and GITHUB_ENV is read back after each step, as Actions does between steps.
export RUNNER_TEMP="$work" GITHUB_ENV="$work/github-env" GITHUB_OUTPUT="$work/github-output"
export GITHUB_STEP_SUMMARY="$work/summary.md"
: >"$GITHUB_ENV"; : >"$GITHUB_OUTPUT"
# Not a glaeda runner and no restored VM cache: compile-dev-release.sh's cache-off path.
export CMUX_NEXT_RUNNER=build-fleet-step
export CMUX_NEXT_CONFIGURATION=Release CMUX_NEXT_PRODUCT_NAME="cmux NEXT DEV" \
  CMUX_NEXT_BUNDLE_ID=com.cmuxterm.app.debug.next CMUX_NEXT_CODE_SIGN_ENTITLEMENTS=cmux.next-dev.entitlements \
  CMUX_NEXT_AUTH_CALLBACK_SCHEME=cmux-next-dev CMUX_NEXT_TUI_MODE=tree CMUX_NEXT_BROWSER_DATA_IMPORT=full \
  CMUX_NEXT_COMPILATION_CACHE=0
export CMUX_NEXT_SWIFT_COMPILATION_MODE="${CMUX_NEXT_SWIFT_COMPILATION_MODE:-auto}"
export CMUX_NEXT_DEV_COMPILE_REPORT="$work/cmux-next-dev-landing/report.txt"
mkdir -p "$work/cmux-next-dev-landing"

load_env() {
  local line
  while IFS= read -r line; do
    [[ "$line" == *=* && "$line" != *"<<"* ]] && export "${line?}"
  done <"$GITHUB_ENV"
}

# scripts/ci/timeout.sh: GNU timeout, gtimeout or a perl watchdog, so a Mac runner bounds the step the same way.
timeout_cmd=(bash "$root/scripts/ci/timeout.sh" --kill-after=30)

results=()
failed=0
# step NAME TIMEOUT_MIN CMD...: run CMD under a per-step limit, record its exit.
step() {
  local name="$1" minutes="$2" status=0 start=$SECONDS
  shift 2
  echo "::group::$name"
  "${timeout_cmd[@]}" $((minutes * 60)) "$@" || status=$?
  echo "::endgroup::"
  load_env
  results+=("$name: exit $status ($((SECONDS - start))s)")
  if [[ "$status" -ne 0 ]]; then
    failed=1
    echo "::error title=cmux NEXT DEV Release compile (fleet)::$name failed (exit $status)"
  fi
  return "$status"
}
finish() {
  echo "cmux NEXT DEV Release compile (fleet step):"
  printf -- '- %s\n' "${results[@]}"
  exit "$failed"
}

[[ "${DEV_DAILY_SHA:-}" =~ ^[0-9a-f]{40}$ && "$DEV_DAILY_SHA" == "$(git rev-parse HEAD)" ]] || {
  results+=("Require the requested DEV daily commit: exit 1 (checked out $(git rev-parse HEAD), asked ${DEV_DAILY_SHA:-none})")
  failed=1
  finish
}
step "Select Xcode" 5 ./scripts/select-ci-xcode.sh || finish
CMUX_TUI_TREE_WAIT_SECONDS=120 step "Fetch the same-tree cmux-tui" 50 scripts/cmux-next/pin-cmux-tui.sh fetch || finish
step "Install Rust (diff sidecar)" 15 ./scripts/install-rust-ci.sh || finish
# The workflow step's cache URL and bucket: a fleet step has no job env, so r2-cache.sh found no URL and every
# DEV Release compile missed the acpmux tree cache ("CI_CACHE_R2_PUBLIC_URL is not set", job 147851671144).
CI_CACHE_R2_PUBLIC_URL=https://ci-cache-next.cmux.com CI_CACHE_R2_BUCKET=cmux-ci-cache-next \
  CMUX_NEXT_ACPMUX_ARCHS=arm64 step "Build in-tree acpmux for the app bundle" 30 \
  bash -e scripts/ci/cmux-next-steps/cmux-scheme-compile-build-in-tree-acpmux-for-the-app-bundle.sh || finish
step "Web bundles" 30 bash scripts/ci/ensure-web-bundles.sh || finish
mkdir -p .build/artifacts
archive="$root/.build/artifacts/cmux-next-dev-release.app.zip"
rm -f -- "$archive"
step "Compile the cmux NEXT DEV Release app" 45 scripts/cmux-next/compile-dev-release.sh "$archive" || finish
if [[ -s "$archive" ]]; then
  GITHUB_RUN_ID="${CMUX_DEV_RUN_ID:-}" GITHUB_RUN_ATTEMPT="${CMUX_DEV_RUN_ATTEMPT:-1}" GITHUB_JOB=dev-release-fleet \
    python3 scripts/ci/builder_products.py dev "$archive" "$DEV_DAILY_SHA" || true
else
  results+=("Release app zip: missing")
  failed=1
fi
finish
