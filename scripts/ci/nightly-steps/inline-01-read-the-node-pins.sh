#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job decide).
set -e
set -euo pipefail
echo "node_version=$(tr -d '[:space:]' < .node-version)" >> "$GITHUB_OUTPUT"
echo "node_version_22=$(tr -d '[:space:]' < .node-version-22)" >> "$GITHUB_OUTPUT"

