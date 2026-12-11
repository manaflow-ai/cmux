#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job dispatch-published-in).
set -e
set -euo pipefail
mkdir -p "$(dirname "$RECORD_FILE")"
python3 scripts/ci/nightly_published_build.py pack > "$RUNNER_TEMP/dispatch-input.json"
