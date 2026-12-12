#!/usr/bin/env bash
# nightly.yml prepare-nightly-variant-primary: "Package prepared app for signing". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
set -euo pipefail
if [[ "${CHANNEL_RELEASE_TAG:-}" == nightly-next || "${CHANNEL_RELEASE_TAG:-}" == rc ]]; then
  mobile_host="build-universal/Build/Products/Release/cmux.app/Contents/Resources/bin/cmux-mobile-host"
  if [[ ! -x "$mobile_host" ]]; then
    echo "error: $CHANNEL_RELEASE_TAG app is missing executable Contents/Resources/bin/cmux-mobile-host" >&2
    exit 1
  fi
fi
mkdir -p prepared-app-handoff
tar -C build-universal/Build/Products/Release -czf prepared-app-handoff/cmux-prepared-app.tar.gz cmux.app
