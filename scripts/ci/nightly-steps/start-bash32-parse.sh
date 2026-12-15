#!/usr/bin/env bash
# nightly.yml: start the bash 3.2 parse of the signing scripts (moved out of the workflow, 480,000-byte guard).
set -euo pipefail
checker=scripts/ci/check-bash32-parse.sh
workflow="$PWD/.github/workflows/nightly.yml"
if [ -d .nightly-signing-control ]; then
  checker=.nightly-signing-control/$checker
  workflow="$PWD/.nightly-signing-control/.github/workflows/nightly.yml"
fi
CMUX_PARSE_ROOT="$PWD" python3 scripts/ci/background_build.py start --state "$RUNNER_TEMP/nightly-helper-builds" bash32-parse -- "$checker" "$workflow"
