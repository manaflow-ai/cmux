#!/usr/bin/env bash
# nightly.yml build-nightly-app: "Build the cmux-next iPhone host (cmux-mobile-host)". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
#
# The step's notes, moved from nightly.yml:
# The cmux mobile iPhone host (cmux-next-ios/rust/crates/cmux-mobile-host), which
# Settings > Mobile runs: the "Bundle cmux-mobile-host" phase script
# copies it to Resources/bin, and sign-cmux-bundle-helpers.sh signs it
# with the app's Developer ID, hardened runtime and the helper
# entitlements before notarization, like every Mach-O there.
# It builds in the background too, and is bundled with the Chief after
# xcodebuild. An unsigned resume restores the app and builds neither.
set -euo pipefail
# Both helpers are keyed by their inputs (build-mobile-host.sh, build-screen-sharing-helper.sh), but their default
# cache is the checkout's target/, which the job's checkout clean empties: in 13 replayed nightly-next prebuilds
# (2026-12-10/11) both rebuilt every time, cmux-mobile-host 149-219 s on an unchanged key,
# the Screen Sharing helper 65-106 s. An owned runner keeps them per host, outside any checkout and shared by
# every runner slot on the Mac, so a push that changes neither key reuses them. Writes stage and mv, so two
# slots building at once never see a half-written binary; each root keeps its 8 newest keys.
is_owned_mac=0
case "${RUNNER_NAME:-}" in *-glaeda|*-glaeda-*) is_owned_mac=1 ;; esac
if [ "$is_owned_mac" = 0 ] && [ "${RUNNER_OS:-$(uname -s | sed 's/^Darwin$/macOS/')}" = macOS ] && [ -d /Users/Shared/cmux-build-fleet ] && [ -n "${RUNNER_NAME:-}" ] && [[ "${RUNNER_NAME}" != blacksmith-* ]] && [[ "${RUNNER_NAME}" != "GitHub Actions"* ]] && [[ "${RUNNER_ENVIRONMENT:-self-hosted}" == self-hosted ]]; then
  is_owned_mac=1
fi
case "$is_owned_mac" in
  1)
    helper_cache="$HOME/Library/Caches/cmux-nightly-next/host-caches"
    : "${CMUX_NEXT_MOBILE_HOST_CACHE:=$helper_cache/cmux-mobile-host}"
    : "${CMUX_NEXT_SCREEN_HELPER_CACHE:=$helper_cache/screen-sharing-helper}"
    export CMUX_NEXT_MOBILE_HOST_CACHE CMUX_NEXT_SCREEN_HELPER_CACHE
    for root in "$CMUX_NEXT_MOBILE_HOST_CACHE" "$CMUX_NEXT_SCREEN_HELPER_CACHE"; do
      mkdir -p "$root"
      { ls -1dt "$root"/*/ 2>/dev/null || true; } | tail -n +9 | while IFS= read -r old; do rm -rf "$old"; done
    done
    # last-good-mobile-host.sh, in a later step, reads the same root.
    echo "CMUX_NEXT_MOBILE_HOST_CACHE=$CMUX_NEXT_MOBILE_HOST_CACHE" >> "$GITHUB_ENV"
    echo "CMUX_NEXT_SCREEN_HELPER_CACHE=$CMUX_NEXT_SCREEN_HELPER_CACHE" >> "$GITHUB_ENV"
    ;;
esac
hostd_bin="$RUNNER_TEMP/cmux-next-mobile-host/cmux-mobile-host"
# With a builder key (the "Resolve the iPhone host build identity" step), the reuse wrapper copies a
# digest-verified host published under that exact key, or builds from source and stores it.
build=(env CMUX_NEXT_MOBILE_HOST_ARCHS="$NIGHTLY_COMPILE_ARCHS" scripts/cmux-next/build-mobile-host.sh --output "$hostd_bin")
if [ -n "${REUSE_KEY:-}" ] && [ -n "${TOOLCHAIN_KEY:-}" ]; then
  build=(python3 scripts/ci/nightly_mobile_host_reuse.py build --key "$REUSE_KEY" \
    --toolchain-key "$TOOLCHAIN_KEY" --archs "$NIGHTLY_COMPILE_ARCHS" \
    --cache "$GITHUB_WORKSPACE/.nightly-mobile-host" --output "$hostd_bin")
fi
python3 scripts/ci/background_build.py start --state "$RUNNER_TEMP/nightly-helper-builds" mobile-host -- \
  nice -n 10 "${build[@]}"
echo "CMUX_NEXT_MOBILE_HOST_PENDING_BIN=$hostd_bin" >> "$GITHUB_ENV"
# The Screen Sharing helper (plans/cmux-next/screen-sharing-helper.md) builds beside it the same
# way: bundled after xcodebuild (app-bundle-chief-and-mobile-host.sh) into
# Contents/Library/<app> Helper.app, which sign-cmux-bundle.sh stamps for the final
# bundle id and signs with the app's Developer ID before notarization.
screen_helper_bin="$RUNNER_TEMP/cmux-next-screen-sharing-helper/cmux-screen-sharing"
python3 scripts/ci/background_build.py start --state "$RUNNER_TEMP/nightly-helper-builds" screen-sharing-helper -- \
  nice -n 10 env CMUX_NEXT_SCREEN_HELPER_ARCHS="$NIGHTLY_COMPILE_ARCHS" scripts/cmux-next/build-screen-sharing-helper.sh --output "$screen_helper_bin"
echo "CMUX_NEXT_SCREEN_HELPER_PENDING_BIN=$screen_helper_bin" >> "$GITHUB_ENV"
