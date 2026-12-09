#!/usr/bin/env bash
# nightly.yml build-nightly-app: "Build the web bundles (cmux-next)". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
# The hand-off from build-nightly-inputs first, then the bundles R2 holds for this source key
# (RESTORED, "Restore the published web bundles (cmux-next)"), then a build here.
set -euo pipefail
# Every path below runs build-web-bundles.sh in-tree, which writes the App Store packages
# (sync-app-runtime.sh --store); with the store key (STORE_SIGNING_KEY, secret CMUX_STORE_SIGNING_KEY of
# env artifacts on nightly-next) it signs cmux's own, which then list as Verified. The key lives only in
# a 0600 file under RUNNER_TEMP for this step and is never printed; without it the packages ship unsigned.
scripts/ci/store-signing-key.sh start
cache_scratch=""
trap 'scripts/ci/store-signing-key.sh stop; if [[ -n "$cache_scratch" ]]; then rm -rf -- "$cache_scratch"; fi' EXIT
if [ -s "$RUNNER_TEMP/cmux-store-signing-key/key.pem" ]; then
  export CMUX_STORE_SIGNING_KEY_FILE="$RUNNER_TEMP/cmux-store-signing-key/key.pem"
fi
if python3 scripts/ci/nightly_inputs.py install-web "$RUNNER_TEMP/nightly-inputs/web"; then
  exit 0
else
  status=$?
fi
[ "$status" = 3 ] || echo "::warning title=Web bundles hand-off::installing the handed-off web bundles failed (status $status); building them here"
if [ "${RESTORED:-}" = true ] && scripts/cmux-next/build-web-bundles.sh --from web-bundles-out; then
  echo "installed the web bundles R2 holds for this source key"
  exit 0
fi
# An installed adapter may hand off the same directory layout. Keep --from's completeness,
# inspector and package checks on a cache hit as well as on a newly built entry.
cache_library="scripts/ci/lib/compile-output-cache.sh"
if [[ "${CMUX_COMPILE_CACHE_HELPER:-}" == /* && -f "${CMUX_COMPILE_CACHE_HELPER:-}" &&
      -x "${CMUX_COMPILE_CACHE_HELPER:-}" && -f "$cache_library" ]] &&
   cache_scratch="$(mktemp -d "$RUNNER_TEMP/cmux-web-output.XXXXXX")"; then
  # The adapter atomically installs an absent destination within this owned temporary directory.
  cache_output="$cache_scratch/products"
  source "$cache_library"
  if cmux_compile_cache_run web-bundles "$PWD" "$cache_output" \
    Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane -- \
    bash scripts/ci/nightly-steps/web-bundles-cache-producer.sh "$cache_output"; then
    if scripts/cmux-next/build-web-bundles.sh --from "$cache_output"; then
      exit 0
    fi
    echo "::warning title=Web bundles cache::restored bundles failed verification; building them here"
  else
    exit "$?"
  fi
fi
scripts/cmux-next/build-web-bundles.sh --force
