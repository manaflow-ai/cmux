#!/usr/bin/env bash
# nightly.yml "Restore pinned Go for the SSH daemon assets": fill the runner's tool cache with the CI bucket's verified
# Go archive so the next actions/setup-go step (go-version-file: daemon/remote/go.mod) finds it instead of downloading it
# from GitHub (205 s in run 49853848626). Moved out of the workflow to keep nightly.yml under its size budget.
# An older source tree or a stable CI overlay that predates `restore go` keeps setup-go unchanged; a failed or slow
# restore (60 s) also falls through to setup-go.
set -euo pipefail
export TOOLCHAIN_R2_ALL=1
tool="$GITHUB_WORKSPACE/scripts/ci/toolchain-r2.sh"
grep -q '^restore_go()' "$tool" 2>/dev/null || exit 0
version="$(awk '$1 == "toolchain" && $2 ~ /^go[0-9]+[.][0-9]+[.][0-9]+$/ {print substr($2,3); exit}' daemon/remote/go.mod)"
[[ -n "$version" ]] || exit 0
CI_TIMEOUT_IMPL=perl bash "$GITHUB_WORKSPACE/scripts/ci/timeout.sh" --kill-after=2s 60s bash "$tool" restore go "$version"
