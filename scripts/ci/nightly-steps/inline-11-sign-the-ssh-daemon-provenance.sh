#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job attest-nightly-remote-daemon).
set -e
npm ci --prefix scripts/ci/attest-offline --ignore-scripts --no-audit --no-fund
node scripts/ci/attest-offline/sign.mjs "$RUNNER_TEMP/cmuxd-remote.sigstore.json" remote-daemon-assets/cmuxd-remote-*

