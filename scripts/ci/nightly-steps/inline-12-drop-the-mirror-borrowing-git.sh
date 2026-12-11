#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job resolve-nightly-cmux-tui-client).
set -eo pipefail
d="$GITHUB_WORKSPACE"
if grep -qs 'cmux.git/objects' "$d/.git/objects/info/alternates"; then rm -rf -- "$d/.git"; fi

