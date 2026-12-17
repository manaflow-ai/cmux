#!/usr/bin/env bash
# Detector: the nightly takes and releases the one-job lease with one copy of nightly_build_state.py.
# one-job.sh (cmux-infra, PUBLISH_TOOLING) releases it with cmux-infra's copy, which waits for a live holder
# and then builds cold (cmux-infra #3389, #3394). Run 48370324090's nightly-next-prebuild (2026-12-09) took it
# with this repo's older copy and failed at once: "one-job is held by run 48367376141".
# Fails when a nightly step calls this repo's copy for prepare or mark-built without preferring PUBLISH_TOOLING's.
set -uo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
fail=0
while IFS= read -r hit; do
  echo "FAIL: calls this repo's nightly_build_state.py directly, not PUBLISH_TOOLING's: $hit" >&2
  fail=1
done < <(grep -nE 'python3 scripts/ci/nightly_build_state\.py (prepare [a-z]|mark-built)' \
  "$root/.github/workflows/nightly.yml" "$root"/scripts/ci/nightly-steps/*.sh 2>/dev/null)
grep -q 'PUBLISH_TOOLING/ci/nightly_build_state.py' "$root/scripts/ci/nightly-steps/app-start-release-derived-data-empty.sh" \
  || { echo "FAIL: app-start-release-derived-data-empty.sh does not prefer PUBLISH_TOOLING's nightly_build_state.py" >&2; fail=1; }
(( fail == 0 )) && echo "ok: the one-job lease is taken with PUBLISH_TOOLING's nightly_build_state.py"
exit "$fail"
