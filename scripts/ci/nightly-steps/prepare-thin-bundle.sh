#!/usr/bin/env bash
# nightly.yml prepare-nightly-variant-primary: "Thin bundle to the variant architecture". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
set -euo pipefail
./scripts/cmux-next/drop-cef-without-arch.sh build-universal/Build/Products/Release/cmux.app "$NIGHTLY_VARIANT"
# The remote browser host dropper comes with cmux's x86_64 RC support (cmux#78428). A build tree without it (every
# feat-cmux-next source before that lands, and every older source a retry rebuilds) has no x86_64 variant to cut, so
# the arm64 nightly skips it; a non-arm64 variant still needs it and stops here (2026-12-09: the unguarded call failed
# nightly-next-one with exit 127 after the build compiled). tests/test_nightly_step_script_paths.py guards this class.
if [[ -f ./scripts/cmux-next/drop-remote-browser-host-without-arch.sh ]]; then
  ./scripts/cmux-next/drop-remote-browser-host-without-arch.sh build-universal/Build/Products/Release/cmux.app "$NIGHTLY_VARIANT"
elif [[ "$NIGHTLY_VARIANT" != arm64 ]]; then
  echo "::error::scripts/cmux-next/drop-remote-browser-host-without-arch.sh is not in this build tree; a $NIGHTLY_VARIANT variant needs it"
  exit 1
fi
./scripts/thin-app-bundle.sh build-universal/Build/Products/Release/cmux.app "$NIGHTLY_VARIANT"
