#!/usr/bin/env bash
# nightly.yml find-nightly-next-recovery and prepare-live-code-variant, "Pack the signer's scripts and license source facts".
# Moved verbatim out of the workflow to keep nightly.yml under its size budget (tests/test_ci_workflow_file_size.py). It sits
# in cmux-owned .github/scripts, not the cmux-infra copy under scripts/ci, so it runs at github.sha as the inline
# block did (shell: bash, so set -eo pipefail first, as GitHub ran it).
set -eo pipefail
# Why: 2026-12-14-signer-license-facts.md
set -euo pipefail
[ "$(git rev-parse HEAD)" = "$GITHUB_SHA" ] || { echo "::error title=Signer scripts::checkout is $(git rev-parse HEAD), not $GITHUB_SHA"; exit 1; }
! git config -f .gitmodules --get submodule.ghostty-next.path >/dev/null 2>&1 || bash scripts/ci/init-submodule.sh ghostty-next
d="$RUNNER_TEMP/signer-kit" && rm -rf "$d" && mkdir -p "$d/.signer" && t="$d/scripts-ci.tar"
bash scripts/verify-app-bundle-licenses.sh --source-facts "$d/.signer/license-source-facts.env"
GIT_NO_LAZY_FETCH=1 git archive -o "$t" HEAD LICENSE cmux-tui/build-support/notices scripts \
  ':(exclude)scripts/measure' ':(exclude)scripts/perf-bench' ':(exclude)scripts/bench' ':(exclude)scripts/gallery-matrix' \
  ':(exclude)scripts/fuzz' ':(exclude)scripts/nightly-sim' ':(exclude)scripts/journeys' ':(exclude)scripts/**/tests' ':(exclude)scripts/**/test_*'
tar -rf "$t" -C "$d" .signer/license-source-facts.env
echo "sha256=$({ sha256sum "$t" 2>/dev/null || shasum -a 256 "$t"; } | cut -d' ' -f1)" >> "$GITHUB_OUTPUT"
