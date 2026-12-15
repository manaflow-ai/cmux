#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job build-nightly-app).
set -e
set -euo pipefail
app="build-universal/Build/Products/Release/cmux.app"
scripts/ci/check-password-import-readers.sh "$app/Contents/MacOS/cmux"

