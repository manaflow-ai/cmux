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

out="$(mktemp -d "${TMPDIR:-/tmp}/launch-matrix-growth-status.XXXXXX")"
printf 'old run\n' >"$out/growth.log"
growth_log_prepare "$out/growth.log"
test ! -s "$out/growth.log"
archive=("$out"/growth.log.previous.*)
test -f "${archive[0]}"
test "$(cat "${archive[0]}")" = 'old run'

echo "launch-matrix growth status: ok"
