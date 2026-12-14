#!/usr/bin/env bash
# cmux-next.yml "cmux-next Release compile (Xcode 26)" as one build-fleet step (`cmux-ci run --script`, from a
# fresh checkout of the commit on a fleet Mac the controller admits by its capacity ledger), so the job's
# runner only waits.
# Leo, 2026-11-29 (paraphrased): single-label runners must stop taking over entire Macs; follow CI v2 /
# RFD 0030 (a runner is a slot that routes steps to machines granted by capacity).
#
# The job's own checks, in its order: select the CI Xcode, the Release compile (check-release-compile.sh,
# per-step DerivedData), the advisory Release bundle notice scan, then the Chromium engine: the CEF shim
# compile and the Objective-C contract against the pinned engine when the engine is readable here.
# Not here (pull requests only route here): the nightly-next request, the same-inputs reuse and the timing upload.
# Inputs (env, `cmux-ci run --env`): CMUX_CI_XCODE_APP, CMUX_CI_REQUIRED_MACOS_SDK_MAJOR, CMUX_CEF_STORE_URL.
set -uo pipefail
root="$(git rev-parse --show-toplevel)"
cd "$root" || exit 1
# On the work volume, not in a fleet step's small TMPDIR image (lib/build-scratch.sh).
# shellcheck source=scripts/cmux-next/lib/build-scratch.sh
source scripts/cmux-next/lib/build-scratch.sh
work="$(cmux_next_build_scratch_dir release-compile-step)" || exit 1
export RUNNER_TEMP="$work" GITHUB_ENV="$work/github-env" GITHUB_OUTPUT="$work/github-output"
export GITHUB_STEP_SUMMARY="$work/summary.md"
: >"$GITHUB_ENV"; : >"$GITHUB_OUTPUT"
# Named like the RUNNER_TEMP lanes (cmux-next-*), so the stale-module retry may clear it now that it is not under /tmp.
export CMUX_NEXT_RELEASE_DERIVED_DATA="$work/cmux-next-release-compile"
trap 'rm -rf -- "$work"' EXIT
results=()
failed=0
step() {  # NAME CMD...: run CMD, record its exit, go on
  local name="$1" status=0 start=$SECONDS line
  shift
  echo "::group::$name"
  "$@" || status=$?
  echo "::endgroup::"
  while IFS= read -r line; do
    [[ "$line" == *=* && "$line" != *"<<"* ]] && export "${line?}"
  done <"$GITHUB_ENV"
  results+=("$name: exit $status ($((SECONDS - start))s)")
  if [[ "$status" -ne 0 ]]; then
    failed=1
    echo "::error title=cmux-next Release compile (fleet)::$name failed (exit $status)"
  fi
  return "$status"
}
# On an owned Mac wired to the fleet compiler cache (its reader node socket exists) compile through the cache, as the
# runner job does (release-compile-fleet-cas.sh, mode read; it builds without the cache if the node does not answer).
# Anywhere else, or with CMUX_NEXT_RELEASE_FLEET_CAS=off, as before. The controller places this step on such Macs first.
compile=(scripts/cmux-next/check-release-compile.sh)
if [[ -x scripts/cmux-next/release-compile-fleet-cas.sh && "${CMUX_NEXT_RELEASE_FLEET_CAS:-read}" != off &&
  -S "${FLEET_CAS_ROOT:-/Users/Shared/cmux-build-fleet/xcode}/fleet-cas.sock" ]]; then
  export CMUX_NEXT_RELEASE_FLEET_CAS=read
  compile=(scripts/cmux-next/release-compile-fleet-cas.sh)
fi
if step "Select Xcode" ./scripts/select-ci-xcode.sh &&
  step "Release compile" "${compile[@]}" "$CMUX_NEXT_RELEASE_DERIVED_DATA"; then
  bash -e scripts/ci/cmux-next-steps/release-compile-warn-on-missing-release-bundle-notices.sh || true
  if cef="$(env -u GH_TOKEN -u GITHUB_TOKEN scripts/cmux-next/ensure-cef.sh --optional)" && [[ -n "$cef" ]]; then
    step "Compile the CEF shim against the pinned engine" \
      scripts/cmux-next/build-cef-shim.sh "$cef" "$(scripts/cmux-next/cef-cache-root.sh)/shim" || true
    step "Chromium Objective-C contract against the pinned engine" \
      python3 -I scripts/cmux-next/check-cef-objc-contract.py --framework "$cef/Chromium Embedded Framework.framework" || true
  else
    echo "::notice::Chromium engine artifact not readable on this fleet Mac; skipping the CEF shim compile"
  fi
fi
echo "cmux-next Release compile (fleet step):"
printf -- '- %s\n' "${results[@]}"
exit "$failed"
