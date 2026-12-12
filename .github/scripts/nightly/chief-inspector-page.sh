#!/usr/bin/env bash
# nightly.yml build-nightly-app: "Build the OptChat Chief memory inspector page (cmux-next)".
# Moved out of the workflow to keep nightly.yml under GitHub's workflow file size limit.
# Why: docs/ci/nightly-workflow-notes/2026-12-11-chief-inspector-page.md
set -euo pipefail
inspector_dir="$RUNNER_TEMP/cmux-next-optchat-inspector"
scripts/cmux-next/build-optchat-inspector-web.sh --out "$inspector_dir"
echo "CMUX_NEXT_OPTCHAT_INSPECTOR_PAGE=$inspector_dir/index.html" >> "$GITHUB_ENV"
