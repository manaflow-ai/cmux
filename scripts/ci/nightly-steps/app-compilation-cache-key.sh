#!/usr/bin/env bash
# nightly.yml build-nightly-app: "Compute Xcode compilation cache key". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
set -euo pipefail
# The key is OS, arch and toolchain. An owned mini (runner
# <member>-glaeda[-K]) runs the same Xcode build as an ephemeral
# runner but compiles in another workspace path, so its cache
# entries would mostly miss there and push the ephemeral entry out
# of the prefix restore. Fold its workspace path into the toolchain
# hash: each lineage restores only its own, and the ephemeral key is
# unchanged.
identity="$(xcodebuild -version)"
is_owned_mac=0
case "${RUNNER_NAME:-}" in *-glaeda|*-glaeda-*) is_owned_mac=1 ;; esac
if [ "$is_owned_mac" = 0 ] && [ "${RUNNER_OS:-$(uname -s | sed 's/^Darwin$/macOS/')}" = macOS ] && [ -d /Users/Shared/cmux-build-fleet ] && [ -n "${RUNNER_NAME:-}" ] && [[ "${RUNNER_NAME}" != blacksmith-* ]] && [[ "${RUNNER_NAME}" != "GitHub Actions"* ]] && [[ "${RUNNER_ENVIRONMENT:-self-hosted}" == self-hosted ]]; then
  is_owned_mac=1
fi
case "$is_owned_mac" in
  1)
    identity="$identity"$'\n'"owned-workspace:$GITHUB_WORKSPACE"
    if [ "${CACHE_KEY_TRACK}" = nightly-next ] || [ "${CACHE_KEY_TRACK}" = rc ]; then identity="$identity"$'\n'"track:nightly-next"; fi
    ;;
esac
echo "toolchain=$(printf '%s\n' "$identity" | shasum -a 256 | awk '{print $1}')" >> "$GITHUB_OUTPUT"
