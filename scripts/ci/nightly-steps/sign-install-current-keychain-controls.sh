#!/usr/bin/env bash
# build-sign-notarize-nightly, unsigned resume: the workflow commit's keychain controls replace the build tree's.
set -euo pipefail
# Why: 2026-12-10-source-bound-notices-and-entitlements-st-l3390.md
for control in scripts/ci/signing-keychain.sh scripts/ci/lib/signing-runtime-guard.sh scripts/import-apple-developer-id-intermediates.sh; do
  cp ".nightly-signing-control/$control" "$control"
done
echo "Unsigned resume signing controls: $GITHUB_SHA" >> "$GITHUB_STEP_SUMMARY"
