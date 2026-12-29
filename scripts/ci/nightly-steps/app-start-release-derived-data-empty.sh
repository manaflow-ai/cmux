#!/usr/bin/env bash
# nightly.yml build-nightly-app: "Start Release DerivedData empty". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
#
# The step's notes, moved from nightly.yml:
# The build's settings key the kept DerivedData (nightly_build_state.py BUILD_SETTINGS).
set -euo pipefail
# Every runner but one starts from an empty tree. An incremental
# build can keep stale autolink and force-load data in objects it
# did not recompile after the module graph changed, and those objects
# then link into the app. Warm state that stays: the compilation cache restored into it
# below (content-keyed, with explicit module dependencies in each
# key) and the Swift package checkouts in .spm-cache.
# The exception is the dedicated nightly-next builder and every runner of
# the nightly-only minis: nightly_build_state.py keeps its DerivedData and builds
# each tip on it. It never starts empty because of what changed (Xcode
# rebuilds in place, nightly_build_state.py): only its first build or a
# nearly full data volume do. Output
# `mode`: clean or incremental.
scripts/ci/clear-dirs.sh build-universal
mkdir -p build-universal
if [ "${CMUX_PREBUILT_APP:-}" = "1" ]; then
  echo "NEXT Release build: prebuilt app already taken (CMUX_PREBUILT_APP=1); skipping one-job lease"
  exit 0
fi
if [ "${DECIDE_TRACK}" = nightly-next ] || [ "${DECIDE_TRACK}" = rc ]; then
  # A trusted worker keeps only its package checkouts and its
  # content-keyed compilation cache on disk, and deletes the build
  # state that earlier revisions kept. Elsewhere NEXT restores no
  # compilation cache, so its build is fully cold.
  # cmux-infra's copy (PUBLISH_TOOLING, ci-stable) is the one one-job.sh releases the lease with, and it waits
  # for a live holder, then builds cold, instead of failing: run 48370324090's nightly-next-prebuild on cmux7s
  # failed at once (2026-12-09 18:23Z) with "one-job is held by run 48367376141" from this repo's older copy,
  # which cmux-infra #3389 and #3394 had already fixed. Falls back to this repo's copy when no tooling is staged.
  state_script=scripts/ci/nightly_build_state.py
  [[ -n "${PUBLISH_TOOLING:-}" && -f "$PUBLISH_TOOLING/ci/nightly_build_state.py" ]] && state_script="$PUBLISH_TOOLING/ci/nightly_build_state.py"
  python3 "$state_script" prepare "$DECIDE_TRACK"
  exit 0
fi
is_owned_mac=0
case "${RUNNER_NAME:-}" in *-glaeda|*-glaeda-*) is_owned_mac=1 ;; esac
if [ "$is_owned_mac" = 0 ] && [ "${RUNNER_OS:-$(uname -s | sed 's/^Darwin$/macOS/')}" = macOS ] && [ -d /Users/Shared/cmux-build-fleet ] && [ -n "${RUNNER_NAME:-}" ] && [[ "${RUNNER_NAME}" != blacksmith-* ]] && [[ "${RUNNER_NAME}" != "GitHub Actions"* ]] && [[ "${RUNNER_ENVIRONMENT:-self-hosted}" == self-hosted ]]; then
  is_owned_mac=1
fi
case "$is_owned_mac" in
  1)
    # Earlier jobs linked build-universal to a tree kept per channel
    # and toolchain. Delete this channel's trees, so no later change
    # can link one back and they stop using disk. Another channel's
    # trees (for example cmux-nightly-rc-*) are not touched.
    # The name ends in the 64-digit toolchain hash (plus the suffix
    # clear-dirs.sh adds when a delete did not finish), so the match
    # never reaches another name with the same prefix. The
    # nightly-next track keeps its state under
    # ~/Library/Caches/cmux-nightly-next, which this never touches.
    shopt -s nullglob
    stale=()
    for tree in "$HOME"/Library/Developer/Xcode/DerivedData/cmux-nightly-${DECIDE_CHANNEL}-*; do
      if [[ "${tree##*/}" =~ ^cmux-nightly-${DECIDE_CHANNEL}-[0-9a-f]{64}(\.stale\..+)?$ ]]; then
        stale+=("$tree")
      fi
    done
    if [ "${#stale[@]}" -gt 0 ]; then
      scripts/ci/clear-dirs.sh "${stale[@]}"
    fi
    ;;
esac
