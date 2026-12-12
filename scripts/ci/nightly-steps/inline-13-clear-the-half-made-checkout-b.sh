#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job check-nightly-app-store-shelf).
set -eo pipefail
echo "::warning::checkout failed (slow or full work disk); cleaning the workspace and retrying once"
df -h "$GITHUB_WORKSPACE" || true
sleep 20
find "$GITHUB_WORKSPACE" -mindepth 1 -maxdepth 1 -exec rm -rf {} + || true
