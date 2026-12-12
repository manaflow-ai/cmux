#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job build-nightly-app).
set -e
set -euo pipefail
if [ -f .node-version ]; then
  echo "node_version=$(tr -d '[:space:]' < .node-version)" >> "$GITHUB_OUTPUT"
else
  echo "node_version=24.22.1" >> "$GITHUB_OUTPUT"  # web-bundle-key.py PRE_NODE_VERSION_FILE_NODE
fi

