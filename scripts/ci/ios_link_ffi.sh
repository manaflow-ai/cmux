#!/usr/bin/env bash
# CmuxMobileLinkFFI.xcframework for the `ios` job's steps (ci/steps.toml ios-kit and ios-phone-cells) on a pull
# request, built on the build fleet's Linux pool (cmuxterm-hq build-fleet/swift-linux-builder/pool/ios-ffi/build.sh).
# This Mac no longer builds it: the fleet build took 150 s from submit to output against the Mac build's 277 s
# (2026-11-27), and it makes the Mac build's checks (the locked fetch, each slice exports the uniffi symbols, the
# generated bindings equal the checked-in ones), so a fleet red is this step's red. The simulator typecheck and link
# the Mac build made is the steps' own kit build, which compiles those bindings and links the framework.
#
# Where: an owned Mac submits with its cmux-ci client (the pull request head when the merge commit has the same FFI
# inputs, so reruns reuse it, else the merge commit). A hosted Mac has no client and asks the controller's public
# route with the job's OIDC token (scripts/ci/fleet_ios_build.py), which builds only the token's commit, so only when
# that is the commit checked out here. A run with neither (a fork's pull request gets no OIDC token; a checkout that
# is not the token's commit, such as a dispatched ios fast verdict's merge commit), CI_IOS_FFI_FLEET=0, or a fleet
# that gives no verdict (timeout, unreachable, no output; its red still fails the step) builds on this Mac, logged
# "Mac fallback".
#
# A copy is marked with its input key (scripts/ci/ios_link_ffi_key.py, in RUNNER_TEMP): the job's next step with the
# same inputs reuses it instead of building again.
#
# --simulator-only: the caller runs the iOS simulator alone (scripts/ci/ios_fast_verdict.sh). The fleet routes still
# give the full framework, but the Mac fallback builds only the simulator slice (build-xcframework.sh
# --simulator-only). A dispatched ios fast verdict on a hosted Mac takes that fallback whenever no cached copy has
# its inputs, and the full build's four release builds (device slice 7m03s, simulator slice 5m30s, host library
# 4m57s, bindgen binary 3m38s) took 22 of the 40 min that cancelled run 46454351608 (cmux#66704); the
# simulator-only build skips the device slice and the separate host library. Such a copy
# is marked `KEY simulator-only`, never KEY alone: a full consumer (this script without the flag, and the save in
# cmux-next-pr-pipeline-ios-batch.yml, which needs the mark to equal KEY) never takes it, and a full consumer also
# refuses any framework holding build-xcframework.sh's `simulator-only` file.
#
#   scripts/ci/ios_link_ffi.sh [JOBS] [--simulator-only]
set -uo pipefail

jobs=8
simulator_only=0
for arg in "$@"; do
  case "$arg" in
    --simulator-only) simulator_only=1 ;;
    *) jobs="$arg" ;;
  esac
done
dest=cmux-next-ios/CmuxMobileKit/Frameworks
xcf="$dest/CmuxMobileLinkFFI.xcframework"
tmp="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
mark="$tmp/link-ffi-fleet.key"  # this job's steps only
key="$(python3 -I scripts/ci/ios_link_ffi_key.py 2>/dev/null)" || key=""

# Only where the fleet cannot be asked or gives no answer (see above).
mac_build() {
  local args=() what="" rc=0
  if [[ "$simulator_only" == 1 ]]; then
    args=(--simulator-only)
    what=" (the simulator slice only)"
  fi
  echo "::notice title=Mac fallback::CmuxMobileLinkFFI.xcframework built on this Mac${what}: $1"
  rm -f "$mark"
  JOBS="$jobs" bash cmux-next-ios/rust/scripts/build-xcframework.sh ${args[@]+"${args[@]}"} || rc=$?
  if [[ "$rc" == 0 && -n "$key" && -f "$xcf/Info.plist" ]]; then
    if [[ "$simulator_only" == 1 ]]; then
      printf '%s simulator-only\n' "$key" > "$mark"
    else
      printf '%s\n' "$key" > "$mark"
    fi
  fi
  return "$rc"
}

# An earlier step's copy on the same inputs: the full framework for any caller, the simulator-only one only for a
# simulator-only caller.
marked="$(cat "$mark" 2>/dev/null || true)"
if [[ -n "$key" && -f "$xcf/Info.plist" ]] && {
  [[ "$marked" == "$key" && ! -e "$xcf/simulator-only" ]] ||
    [[ "$simulator_only" == 1 && ( "$marked" == "$key" || "$marked" == "$key simulator-only" ) ]]
}; then
  echo "CmuxMobileLinkFFI.xcframework: an earlier step's copy, same inputs"
  exit 0
fi
rm -f "$mark"

[[ "${CI_IOS_FFI_FLEET:-1}" != 0 ]] || { mac_build "the build fleet is off (CI_IOS_FFI_FLEET=0)"; exit; }
client="${CMUX_CI_CLIENT:-$HOME/.local/bin/cmux-ci}"
out="$tmp/link-ffi-fleet"
rm -rf "$out"
start=$SECONDS
status=0
# Queued: at most 10 min (the pool boots a VM for it in 1-3). Running: at most 8 (it takes 1.5-2.5).
if [[ -x "$client" ]]; then
  # The fleet builds a pushed commit: the pull request head (the merge commit's second parent) when the base left
  # the FFI inputs as they were, else the merge commit itself (GitHub serves it by SHA).
  ref="$(git rev-parse HEAD)"
  head="$(git rev-parse -q --verify 'HEAD^2' 2>/dev/null || true)"
  if [[ -n "$head" && -n "$key" ]] && [[ "$(python3 -I scripts/ci/ios_link_ffi_key.py --ref "$head" 2>/dev/null)" == "$key" ]]; then
    ref="$head"
  fi
  echo "CmuxMobileLinkFFI.xcframework: the build fleet builds $ref (cmux-ci client)"
  "$client" ios-build --what ffi --ref "$ref" --out "$out" --timeout 480 --queue-timeout 600 || status=$?
elif [[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" && "${GITHUB_SHA:-}" == "$(git rev-parse HEAD 2>/dev/null)" ]]; then
  echo "CmuxMobileLinkFFI.xcframework: the build fleet builds this run's commit (OIDC route)"
  python3 -I scripts/ci/fleet_ios_build.py --what ffi --out "$out" --timeout 480 --queue-timeout 600 || status=$?
elif [[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ]]; then
  # A dispatched ios fast verdict (ios-fast-verdict-dispatch.yml) checks out the pull request's merge commit, while
  # its token names the branch it was dispatched on. The route built that branch's tip, and a pull request that
  # changed the FFI got the base's framework under its own bindings: run 46437201221 (cmux#66704 at e0f30ad2) crashed
  # every test bundle with "UniFFI API checksum mismatch". scripts/ci/ios_fast_verdict.sh's app build has the same
  # guard.
  mac_build "this checkout ($(git rev-parse HEAD 2>/dev/null)) is not the token's commit (${GITHUB_SHA:-none}), so the public route cannot build it"
  exit
else
  mac_build "no build fleet client and no OIDC token on ${RUNNER_NAME:-this runner}"
  exit
fi
if [[ "$status" != 0 || ! -f "$out/CmuxMobileLinkFFI.xcframework/Info.plist" ]]; then
  if [[ "$status" == 1 ]]; then
    echo "::error title=CmuxMobileLinkFFI.xcframework::the build fleet's build failed (its reason is above). A 'bindings' failure is CmuxMobileLinkFFI.swift drift: run cmux-next-ios/rust/scripts/build-xcframework.sh and commit the result (the base autofix, scripts/ios-ffi-bindings.sh, does it too)"
    exit 1
  fi
  # No verdict (a queue or run timeout, an unreachable controller, no output): a fleet outage, not this change's red.
  # Re-running met the same outage (cmux#59376, run 46198306598 attempts 1 and 2: the fleet job never started), so
  # this job builds it here instead of failing before any test runs.
  echo "::warning title=CmuxMobileLinkFFI.xcframework::no answer from the build fleet (exit $status after $((SECONDS - start)) s); building on this Mac instead"
  mac_build "no answer from the build fleet (exit $status)"
  exit
fi
mkdir -p "$dest"
rm -rf "$xcf"
cp -c -R "$out/CmuxMobileLinkFFI.xcframework" "$dest/" 2>/dev/null || { rm -rf "$xcf"; cp -R "$out/CmuxMobileLinkFFI.xcframework" "$dest/"; }
[[ -z "$key" ]] || printf '%s\n' "$key" > "$mark"
echo "fleet-built xcframework after $((SECONDS - start)) s"
