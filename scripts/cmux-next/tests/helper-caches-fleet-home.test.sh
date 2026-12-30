#!/usr/bin/env bash
# Unit tests for scripts/lib/helper-caches.sh fleet ephemeral-$HOME resolution and Cargo target defaults.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
lib="$root/scripts/lib/helper-caches.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FAIL helper-caches-fleet-home: $*" >&2; exit 1; }

# 1. Local macOS run (CI_SHARED_CACHE_DIR unset) uses $HOME/Library/Caches/cmux-nightly-next/host-caches.
(
  unset CI_SHARED_CACHE_DIR CMUX_HOST_HELPER_CACHE_ROOT CMUX_NEXT_OPTCHAT_CHIEF_CACHE \
    CMUX_NEXT_MOBILE_HOST_CACHE CMUX_NEXT_SCREEN_HELPER_CACHE CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR \
    CMUX_TUI_CLIENT_TARGET_DIR CMUX_SHARED_HELPER_CACHES
  export CMUX_HELPER_CACHE_UNAME_S=Darwin
  export HOME="$tmp/local-home"
  mkdir -p "$HOME"
  # shellcheck source=scripts/lib/helper-caches.sh
  source "$lib"
  cmux_export_shared_helper_caches
  [[ "$CMUX_NEXT_OPTCHAT_CHIEF_CACHE" == "$HOME/Library/Caches/cmux-nightly-next/host-caches/optchat-chief" ]] || fail "local chief cache: $CMUX_NEXT_OPTCHAT_CHIEF_CACHE"
  [[ -z "${CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR:-}" ]] || fail "local run should not set target dir"
)

# 2. Fleet step with ephemeral $HOME resolves real account home host cache + shared Cargo target dirs.
(
  unset CMUX_HOST_HELPER_CACHE_ROOT CMUX_NEXT_OPTCHAT_CHIEF_CACHE CMUX_NEXT_MOBILE_HOST_CACHE \
    CMUX_NEXT_SCREEN_HELPER_CACHE CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR CMUX_NEXT_MOBILE_HOST_TARGET_DIR \
    CMUX_NEXT_SCREEN_HELPER_TARGET_DIR CMUX_NEXT_ACPMUX_TARGET_DIR CMUX_TUI_CLIENT_TARGET_DIR
  export CMUX_HELPER_CACHE_UNAME_S=Darwin
  export HOME="$tmp/ephemeral-step-home"
  export CMUX_HELPER_CACHE_ACCOUNT_HOME="$tmp/real-account-home"
  export CI_SHARED_CACHE_DIR="$tmp/fleet-shared"
  mkdir -p "$HOME" "$CMUX_HELPER_CACHE_ACCOUNT_HOME" "$CI_SHARED_CACHE_DIR"
  # shellcheck source=scripts/lib/helper-caches.sh
  source "$lib"
  cmux_export_shared_helper_caches
  exp_root="$CMUX_HELPER_CACHE_ACCOUNT_HOME/Library/Caches/cmux-nightly-next/host-caches"
  [[ "$CMUX_NEXT_OPTCHAT_CHIEF_CACHE" == "$exp_root/optchat-chief" ]] || fail "fleet chief cache: $CMUX_NEXT_OPTCHAT_CHIEF_CACHE"
  [[ "$CMUX_NEXT_MOBILE_HOST_CACHE" == "$exp_root/cmux-mobile-host" ]] || fail "fleet mobile cache: $CMUX_NEXT_MOBILE_HOST_CACHE"
  [[ "$CMUX_NEXT_SCREEN_HELPER_CACHE" == "$exp_root/screen-sharing-helper" ]] || fail "fleet screen cache: $CMUX_NEXT_SCREEN_HELPER_CACHE"
  [[ "$CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR" == "$CI_SHARED_CACHE_DIR/helper-cargo-targets/optchat-chief" ]] || fail "fleet chief target: $CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR"
  [[ "$CMUX_TUI_CLIENT_TARGET_DIR" == "$CI_SHARED_CACHE_DIR/cmux-tui-client-target" ]] || fail "fleet tui target: $CMUX_TUI_CLIENT_TARGET_DIR"
)

# 3. Fleet step without account home falls back to $CI_SHARED_CACHE_DIR/host-helper-caches and honors overrides.
(
  unset CMUX_HOST_HELPER_CACHE_ROOT CMUX_NEXT_OPTCHAT_CHIEF_CACHE CMUX_NEXT_MOBILE_HOST_CACHE \
    CMUX_NEXT_SCREEN_HELPER_CACHE
  export CMUX_HELPER_CACHE_UNAME_S=Darwin
  export HOME="$tmp/ephemeral-2"
  export CMUX_HELPER_CACHE_ACCOUNT_HOME="$tmp/nonexistent-account"
  export CI_SHARED_CACHE_DIR="$tmp/fleet-shared-2"
  export CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR="$tmp/custom-chief-target"
  mkdir -p "$HOME" "$CI_SHARED_CACHE_DIR"
  # shellcheck source=scripts/lib/helper-caches.sh
  source "$lib"
  cmux_export_shared_helper_caches
  [[ "$CMUX_NEXT_OPTCHAT_CHIEF_CACHE" == "$CI_SHARED_CACHE_DIR/host-helper-caches/optchat-chief" ]] || fail "shared fallback chief cache: $CMUX_NEXT_OPTCHAT_CHIEF_CACHE"
  [[ "$CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR" == "$tmp/custom-chief-target" ]] || fail "caller override clobbered"
)

echo "PASS helper-caches-fleet-home"

# 5. Fleet step with only CMUX_CI_CACHE_DIR set (ci-step worker convention) gets the same host cache & Cargo targets.
(
  unset CI_SHARED_CACHE_DIR CMUX_HOST_HELPER_CACHE_ROOT CMUX_NEXT_OPTCHAT_CHIEF_CACHE     CMUX_NEXT_MOBILE_HOST_CACHE CMUX_NEXT_SCREEN_HELPER_CACHE CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR     CMUX_NEXT_MOBILE_HOST_TARGET_DIR CMUX_NEXT_SCREEN_HELPER_TARGET_DIR CMUX_NEXT_ACPMUX_TARGET_DIR     CMUX_TUI_CLIENT_TARGET_DIR
  export CMUX_HELPER_CACHE_UNAME_S=Darwin
  export HOME="$tmp/ephemeral-cmux-ci"
  export CMUX_HELPER_CACHE_ACCOUNT_HOME="$tmp/nonexistent-account"
  export CMUX_CI_CACHE_DIR="$tmp/fleet-cmux-ci/"
  mkdir -p "$HOME" "$tmp/fleet-cmux-ci"
  # shellcheck source=scripts/lib/helper-caches.sh
  source "$lib"
  cmux_export_shared_helper_caches
  [[ "$CMUX_NEXT_OPTCHAT_CHIEF_CACHE" == "$tmp/fleet-cmux-ci/host-helper-caches/optchat-chief" ]] || fail "cmux-ci chief cache: $CMUX_NEXT_OPTCHAT_CHIEF_CACHE"
  [[ "$CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR" == "$tmp/fleet-cmux-ci/helper-cargo-targets/optchat-chief" ]] || fail "cmux-ci chief target: $CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR"
  [[ "$CMUX_TUI_CLIENT_TARGET_DIR" == "$tmp/fleet-cmux-ci/cmux-tui-client-target" ]] || fail "cmux-ci tui target: $CMUX_TUI_CLIENT_TARGET_DIR"
)
