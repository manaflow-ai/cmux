#!/usr/bin/env bash
# nightly-next-prebuild: pack the unsigned app for nightly-next-one's take step.
set -euo pipefail
release_one_job() {
  if [ "${CMUX_NIGHTLY_KEEP_STATE:-}" = "1" ]; then
    state_script=scripts/ci/nightly_build_state.py
    [[ -n "${PUBLISH_TOOLING:-}" && -f "$PUBLISH_TOOLING/ci/nightly_build_state.py" ]] && state_script="$PUBLISH_TOOLING/ci/nightly_build_state.py"
    [[ -f "$state_script" ]] && python3 "$state_script" release || true
  fi
}
trap release_one_job EXIT
python3 scripts/ci/nightly_prebuild.py pack
