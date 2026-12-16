#!/usr/bin/env bash
# decide "Hand this run's ci-infra/stable commit to later jobs" (step shell: bash).
set -eo pipefail
sha=${CI_INFRA_REF_SHA:-}
m="${GLAEDA_GIT_MIRROR_DIR:-/Users/Shared/cmux-build-fleet/git}/cmux.git"
if ! [[ "$sha" =~ ^[0-9a-f]{40}$ ]] && [ -z "${CI_INFRA_PIN:-}" ] && [ -d "$m" ]; then
  sha=$(git --git-dir="$m" rev-parse --verify -q "refs/heads/ci-infra/stable^{commit}" 2>/dev/null) || sha=
fi
if [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then echo "sha=$sha" >> "$GITHUB_OUTPUT"; echo "ci-infra/stable for this run: ${sha:0:12}"
else echo "no local ci-infra/stable commit: later jobs each resolve ci-infra/stable"; fi
