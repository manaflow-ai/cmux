#!/usr/bin/env bash
set -euo pipefail
# A resumed Release can keep the app but lose any subset of the helper processes.
# Leave completed verdicts (including failures) for the normal bundle gates.
state="$RUNNER_TEMP/nightly-helper-builds"
ensure_helper() {
  local name="$1" pid_file="$state/$1.pid" status="$state/$1.status"
  shift
  if [[ -f "$pid_file" ]] && ! kill -0 "$(cat "$pid_file")" 2>/dev/null && [[ ! -f "$status" ]]; then
    mv "$pid_file" "$pid_file.interrupted"
  fi
  [[ -f "$pid_file" || -f "$status" ]] || python3 scripts/ci/background_build.py start --state "$state" "$name" -- \
    nice -n 10 env "$@"
}
ensure_helper optchat-chief CMUX_NEXT_OPTCHAT_CHIEF_ARCHS="$NIGHTLY_COMPILE_ARCHS" CMUX_NEXT_OPTCHAT_CHIEF_INPUT_KEYED=1 \
  scripts/cmux-next/build-optchat-chief.sh --output "${CMUX_NEXT_OPTCHAT_CHIEF_PENDING_BIN:?}"
ensure_helper mobile-host CMUX_NEXT_MOBILE_HOST_ARCHS="$NIGHTLY_COMPILE_ARCHS" \
  scripts/cmux-next/build-mobile-host.sh --output "${CMUX_NEXT_MOBILE_HOST_PENDING_BIN:?}"
ensure_helper screen-sharing-helper CMUX_NEXT_SCREEN_HELPER_ARCHS="$NIGHTLY_COMPILE_ARCHS" \
  scripts/cmux-next/build-screen-sharing-helper.sh --output "${CMUX_NEXT_SCREEN_HELPER_PENDING_BIN:?}"
