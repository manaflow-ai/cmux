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
# In fleet CI steps (CI_SHARED_CACHE_DIR set), $HOME is a fresh per-step temp
# directory, so resolving the real account home (or falling back to
# $CI_SHARED_CACHE_DIR/host-helper-caches) plus persistent Cargo target dirs
# prevents ~9 min of cold Rust helper compiles on every reload.sh invocation.
#
# Explicit caller overrides always win (default assignment via :=). Set
# CMUX_SHARED_HELPER_CACHES=0 to opt out of host-cache path defaults.
cmux_export_shared_helper_caches() {
  export CMUX_NEXT_OPTCHAT_CHIEF_INPUT_KEYED="${CMUX_NEXT_OPTCHAT_CHIEF_INPUT_KEYED:-1}"
  [[ "${CMUX_SHARED_HELPER_CACHES:-1}" != 0 ]] || return 0
  local _os="${CMUX_HELPER_CACHE_UNAME_S:-$(uname -s)}"
  [[ "$_os" == Darwin && -n "${HOME:-}" ]] || return 0
  local _shared_cache="${CI_SHARED_CACHE_DIR:-${CMUX_CI_CACHE_DIR:-}}"
  local helper_cache_root="${CMUX_HOST_HELPER_CACHE_ROOT:-}"
  if [[ -z "$helper_cache_root" && -n "$_shared_cache" ]]; then
    local _acct_home="${CMUX_HELPER_CACHE_ACCOUNT_HOME:-}"
    if [[ -z "$_acct_home" && "$(uname -s)" == Darwin ]] && command -v dscl >/dev/null 2>&1; then
      _acct_home="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory 2>/dev/null | awk '{print $2}' || true)"
    fi
    if [[ -n "$_acct_home" && -d "$_acct_home" ]]; then
      local _acct_candidate="$_acct_home/Library/Caches/cmux-nightly-next/host-caches"
      if mkdir -p "$_acct_candidate" 2>/dev/null && [[ -w "$_acct_candidate" ]]; then
        helper_cache_root="$_acct_candidate"
      fi
    fi
    if [[ -z "$helper_cache_root" ]]; then
      local _shared_candidate="${_shared_cache%/}/host-helper-caches"
      if mkdir -p "$_shared_candidate" 2>/dev/null && [[ -w "$_shared_candidate" ]]; then
        helper_cache_root="$_shared_candidate"
      fi
    fi
  fi
  : "${helper_cache_root:=$HOME/Library/Caches/cmux-nightly-next/host-caches}"
  : "${CMUX_NEXT_OPTCHAT_CHIEF_CACHE:=$helper_cache_root/optchat-chief}"
  : "${CMUX_NEXT_MOBILE_HOST_CACHE:=$helper_cache_root/cmux-mobile-host}"
  : "${CMUX_NEXT_SCREEN_HELPER_CACHE:=$helper_cache_root/screen-sharing-helper}"
  export CMUX_NEXT_OPTCHAT_CHIEF_CACHE CMUX_NEXT_MOBILE_HOST_CACHE CMUX_NEXT_SCREEN_HELPER_CACHE

  if [[ -n "$_shared_cache" ]]; then
    local _cargo_root="${_shared_cache%/}/helper-cargo-targets"
    if mkdir -p "$_cargo_root" 2>/dev/null && [[ -w "$_cargo_root" ]]; then
      : "${CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR:=$_cargo_root/optchat-chief}"
      : "${CMUX_NEXT_MOBILE_HOST_TARGET_DIR:=$_cargo_root/cmux-mobile-host}"
      : "${CMUX_NEXT_SCREEN_HELPER_TARGET_DIR:=$_cargo_root/screen-sharing-helper}"
      : "${CMUX_NEXT_ACPMUX_TARGET_DIR:=$_cargo_root/acpmux}"
      : "${CMUX_TUI_CLIENT_TARGET_DIR:=${_shared_cache%/}/cmux-tui-client-target}"
      export CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR CMUX_NEXT_MOBILE_HOST_TARGET_DIR \
        CMUX_NEXT_SCREEN_HELPER_TARGET_DIR CMUX_NEXT_ACPMUX_TARGET_DIR CMUX_TUI_CLIENT_TARGET_DIR
    fi
  fi
}
