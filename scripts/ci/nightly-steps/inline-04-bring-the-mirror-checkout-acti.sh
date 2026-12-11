#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job build-nightly-app).
set -eo pipefail
cd "$GITHUB_WORKSPACE"
c="${GLAEDA_GIT_MIRROR_DIR:-/Users/Shared/cmux-build-fleet/git}/cmux.git"
mkdir -p .github/actions/mirror-checkout
git -c safe.directory="$c" --git-dir="$c" archive "$SHA" -- .github/actions/mirror-checkout/action.yml | tar -x && echo "ready=true" >> "$GITHUB_OUTPUT"
