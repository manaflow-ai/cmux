#!/usr/bin/env bash
# Plan and limits walk on the published NIGHTLY (lifecycle p2, step 9), fresh state root; signed out unless the
# stack test account's secrets are set. `cmux-ci test --setup kernel-free --artifact DIR -- bash scripts/measure/plan-limits-nightly-probe.sh`
# runs it on a fleet Mac and brings the report and screenshots back through $FAST_CHECKS_OUT.
set -euo pipefail
cd "$(dirname "$0")/../.."
status=0
python3 scripts/measure/accounts-nightly-launch.py probe=plan-limits "$@" || status=$?
if [ -n "${FAST_CHECKS_OUT:-}" ]; then
  latest=$(ls -td .build/accounts-nightly-probe/run-* 2>/dev/null | head -1 || true)
  if [ -n "$latest" ]; then
    cp -R "$latest"/. "$FAST_CHECKS_OUT"/
    cat "$latest/summary.md" 2>/dev/null || cat "$latest/launcher-error.json" 2>/dev/null || true
    tail -40 "$latest/run.log" 2>/dev/null || true
  fi
fi
exit "$status"
