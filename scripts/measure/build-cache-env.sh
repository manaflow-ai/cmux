#!/usr/bin/env bash
# Shared build-cache environment configuration for macOS measure scripts that invoke scripts/reload.sh.
#
# Fleet steps run under a fresh per-step HOME, so reload.sh misses the host account's pre-warmed
# host-helper cache (optchat-chief, cmux-mobile-host, screen-sharing-helper) and runs cold Cargo + dsymutil
# + non-CAS xcodebuild compiles (~15-30 min wasted per build). Sourcing this file and calling
# measure_configure_build_caches before reload.sh reuses persistent host-helper caches, shares the host
# cmux-tui Cargo target dir, bounds per-helper Cargo target dirs under CI_SHARED_CACHE_DIR, enables Xcode
# Compilation Cache (including for --config bench builds), and skips dsymutil on ephemeral bench builds
# while respecting caller overrides.
#
# Usage:
#   source scripts/measure/build-cache-env.sh
#   measure_configure_build_caches [CARGO_SUBDIR]

measure_configure_build_caches() {
  local subdir="${1:-shared}"
  if [[ -z "${CMUX_HOST_HELPER_CACHE_ROOT:-}" ]]; then
    local account_home="${CMUX_MEASURE_ACCOUNT_HOME:-}"
    if [[ -z "$account_home" && "$(uname -s)" == Darwin ]] && command -v dscl >/dev/null 2>&1; then
      account_home="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory 2>/dev/null | awk '{print $2}' || true)"
    fi
    [[ -n "$account_home" && -d "$account_home" ]] || account_home="${HOME:-}"
    local host_cache_candidate=""
    if [[ -n "$account_home" ]]; then
      host_cache_candidate="$account_home/Library/Caches/cmux-nightly-next/host-caches"
    fi
    if [[ -n "$host_cache_candidate" ]] && mkdir -p "$host_cache_candidate" 2>/dev/null && [[ -w "$host_cache_candidate" ]]; then
      export CMUX_HOST_HELPER_CACHE_ROOT="$host_cache_candidate"
    elif [[ -n "${CI_SHARED_CACHE_DIR:-}" ]] && mkdir -p "$CI_SHARED_CACHE_DIR/host-helper-caches" 2>/dev/null && [[ -w "$CI_SHARED_CACHE_DIR/host-helper-caches" ]]; then
      export CMUX_HOST_HELPER_CACHE_ROOT="$CI_SHARED_CACHE_DIR/host-helper-caches"
    fi
  fi

  if [[ -n "${CI_SHARED_CACHE_DIR:-}" ]]; then
    local cargo_base="$CI_SHARED_CACHE_DIR/measure-cargo/$subdir"
    if mkdir -p "$cargo_base" 2>/dev/null && [[ -w "$cargo_base" ]]; then
      local cap_kib=$(( ${CMUX_MEASURE_CARGO_CAP_GIB:-8} * 1024 * 1024 ))
      local can_prune=0
      case "${CMUX_CI_STEP_CLASS:-}" in
        ""|exclusive|isolated) can_prune=1 ;;
      esac
      local helper target_dir used_kib
      for helper in optchat-chief cmux-mobile-host screen-sharing-helper acpmux; do
        target_dir="$cargo_base/$helper"
        if [[ "$can_prune" == 1 && -d "$target_dir" ]]; then
          used_kib="$(du -sk "$target_dir" 2>/dev/null | cut -f1 || true)"
          if [[ "${used_kib:-0}" -gt "$cap_kib" ]]; then
            rm -rf "$target_dir"
          fi
        fi
        mkdir -p "$target_dir" 2>/dev/null || true
      done
      # Exact env vars read by scripts/cmux-next/build-{optchat-chief,mobile-host,screen-sharing-helper,acpmux}.sh.
      # cmux-tui reuses the host-wide $CI_SHARED_CACHE_DIR/cmux-tui-client-target (which build-cmux-tui-client.sh
      # guards with flock + .cmux-last-root) so fallback cmux-tui compiles stay incremental across all steps.
      export CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR="${CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR:-$cargo_base/optchat-chief}"
      export CMUX_NEXT_MOBILE_HOST_TARGET_DIR="${CMUX_NEXT_MOBILE_HOST_TARGET_DIR:-$cargo_base/cmux-mobile-host}"
      export CMUX_NEXT_SCREEN_HELPER_TARGET_DIR="${CMUX_NEXT_SCREEN_HELPER_TARGET_DIR:-$cargo_base/screen-sharing-helper}"
      export CMUX_TUI_CLIENT_TARGET_DIR="${CMUX_TUI_CLIENT_TARGET_DIR:-$CI_SHARED_CACHE_DIR/cmux-tui-client-target}"
      export CMUX_NEXT_ACPMUX_TARGET_DIR="${CMUX_NEXT_ACPMUX_TARGET_DIR:-$cargo_base/acpmux}"
    fi
  fi

  # Enable Xcode Compilation Cache (CAS + fleet-cas) even for --config bench reloads (reload.sh auto disables
  # CAS when BENCH_HOOKS=1, forcing ~12m cold Swift compiles even though CAS keys hash OTHER_SWIFT_FLAGS).
  if [[ -z "${CMUX_RELOAD_COMPILATION_CACHE:-}" ]]; then
    export CMUX_RELOAD_COMPILATION_CACHE=1
  fi

  # Measure builds are ephemeral bench apps and never ship dSYMs; skipping dsymutil saves ~1-2 min/build.
  if [[ " ${CMUX_RELOAD_XCODEBUILD_SETTINGS:-} " != *" DEBUG_INFORMATION_FORMAT="* ]]; then
    CMUX_RELOAD_XCODEBUILD_SETTINGS="${CMUX_RELOAD_XCODEBUILD_SETTINGS:+$CMUX_RELOAD_XCODEBUILD_SETTINGS }DEBUG_INFORMATION_FORMAT=dwarf DWARF_DSYM_FILE_SHOULD_ACCOMPANY_PRODUCT=NO"
    export CMUX_RELOAD_XCODEBUILD_SETTINGS
  fi
}
