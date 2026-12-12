#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job publish-nightly).
set -e
python3 scripts/verify_remote_daemon_release.py \
  --manifest "nightly-out/cmuxd-remote-manifest-${NIGHTLY_BUILD}.json" \
  --assets-dir nightly-out

