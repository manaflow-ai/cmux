#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job prepare-nightly-variant-primary).
set -eo pipefail
if [ "$GITHUB_REF_NAME" != nightly-next ] && ! git config -f .gitmodules --get submodule.ghostty-next.path >/dev/null 2>&1; then
  echo "no ghostty-next submodule on $GITHUB_REF_NAME; nothing to initialize"; exit 0
fi
bash scripts/ci/init-submodule.sh ghostty-next


