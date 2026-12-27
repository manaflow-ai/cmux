#!/usr/bin/env bash
# Shared host-level Rust helper binary caches across Nightly, RC, DEV Daily
# (dev-product-components.sh), and Dev/Debug/Bench/Release reloads (reload.sh).
#
# Nightly and RC (scripts/ci/nightly-steps/chief-build.sh and
# app-build-mobile-host.sh) keep content-keyed helper binaries per host under
# $HOME/Library/Caches/cmux-nightly-next/host-caches/{optchat-chief,cmux-mobile-host,screen-sharing-helper}
# with CMUX_NEXT_OPTCHAT_CHIEF_INPUT_KEYED=1. Pointing DEV Daily and reload.sh
# at the exact same host cache root lets every channel reuse warm helper builds
# produced by any other channel on the same Mac instead of falling back to
# ephemeral in-checkout target/hosted directories.
#
# Explicit caller overrides always win (default assignment via :=). Set
# CMUX_SHARED_HELPER_CACHES=0 to opt out of host-cache path defaults.
cmux_export_shared_helper_caches() {
  export CMUX_NEXT_OPTCHAT_CHIEF_INPUT_KEYED="${CMUX_NEXT_OPTCHAT_CHIEF_INPUT_KEYED:-1}"
  [[ "${CMUX_SHARED_HELPER_CACHES:-1}" != 0 ]] || return 0
  [[ "$(uname -s)" == Darwin && -n "${HOME:-}" ]] || return 0
  local helper_cache_root="${CMUX_HOST_HELPER_CACHE_ROOT:-$HOME/Library/Caches/cmux-nightly-next/host-caches}"
  : "${CMUX_NEXT_OPTCHAT_CHIEF_CACHE:=$helper_cache_root/optchat-chief}"
  : "${CMUX_NEXT_MOBILE_HOST_CACHE:=$helper_cache_root/cmux-mobile-host}"
  : "${CMUX_NEXT_SCREEN_HELPER_CACHE:=$helper_cache_root/screen-sharing-helper}"
  export CMUX_NEXT_OPTCHAT_CHIEF_CACHE CMUX_NEXT_MOBILE_HOST_CACHE CMUX_NEXT_SCREEN_HELPER_CACHE
}
