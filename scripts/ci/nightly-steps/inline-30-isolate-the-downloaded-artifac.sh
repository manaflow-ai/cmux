#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job nightly-next-deltas).
set -e
input="$(mktemp -d "$RUNNER_TEMP/nightly-delta-input.XXXXXX")"
echo "path=$input" >> "$GITHUB_OUTPUT"
