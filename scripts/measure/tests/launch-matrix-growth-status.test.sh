#!/usr/bin/env bash
# A failed tee must fail a growth measurement even when an earlier complete log
# would otherwise let the summary produce a stale verdict.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1090
source "$here/../launch-matrix.sh"

growth_status_ok 0 0 0 0
! growth_status_ok 0 1 0 0
! growth_status_ok 0 0 1 0
! growth_status_ok 0 0 0 1
echo "launch-matrix growth status: ok"
