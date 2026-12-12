#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job build-nightly-app).
set -e
set -euo pipefail
products="build-universal/Build/Products/Release"
./scripts/strip-release-bundle.sh "$products/cmux.app"

