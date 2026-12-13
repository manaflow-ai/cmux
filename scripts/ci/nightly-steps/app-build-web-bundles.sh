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
trap 'scripts/ci/store-signing-key.sh stop' EXIT
if [ -s "$RUNNER_TEMP/cmux-store-signing-key/key.pem" ]; then
  export CMUX_STORE_SIGNING_KEY_FILE="$RUNNER_TEMP/cmux-store-signing-key/key.pem"
fi
ensure_cloud_v2_bridge() {
  # nightly_inputs.py install-web only carries the web bundles, not cloud-ts/out/cmux-cloud-v2-bridge.
  # Build the bridge here where Bun is on PATH and NIGHTLY_COMPILE_ARCHS selects universal on RC.
  if [ -x scripts/cmux-next/build-cloud-v2-bridge.sh ] && [ -f cloud-ts/apps/cmux-bridge/src/main.ts ]; then
    scripts/cmux-next/build-cloud-v2-bridge.sh
  fi
}
if python3 scripts/ci/nightly_inputs.py install-web "$RUNNER_TEMP/nightly-inputs/web"; then
  ensure_cloud_v2_bridge
  exit 0
else
  status=$?
fi
[ "$status" = 3 ] || echo "::warning title=Web bundles hand-off::installing the handed-off web bundles failed (status $status); building them here"
if [ "${RESTORED:-}" = true ] && scripts/cmux-next/build-web-bundles.sh --from web-bundles-out; then
  echo "installed the web bundles R2 holds for this source key"
  ensure_cloud_v2_bridge
  exit 0
fi
scripts/cmux-next/build-web-bundles.sh --force
ensure_cloud_v2_bridge
