#!/usr/bin/env bash
# split-spring.sh build-cache-env and app-cache pruning:
# - resolves persistent CMUX_HOST_HELPER_CACHE_ROOT even when $HOME is an ephemeral step temp dir
# - configures persistent Cargo target dirs under $CI_SHARED_CACHE_DIR/split-spring-cargo
# - disables dsymutil via CMUX_RELOAD_XCODEBUILD_SETTINGS while preserving explicit caller overrides
# - prunes unpinned cached apps to keep_unpinned while preserving pinned apps
set -euo pipefail

root="$(cd "$(dirname "$0")/../../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/split-spring-cache-env.XXXXXX")"
trap 'rm -rf "$work"' EXIT
sed -n '/^# >>> build-cache-env/,/^# <<< build-cache-env/p' "$root/scripts/measure/split-spring.sh" > "$work/helpers.sh"
grep -q '^split_spring_configure_build_caches()' "$work/helpers.sh" || { echo "FAIL: missing helper block"; exit 1; }

# 1. Account home host cache + shared cargo dirs + default dsymutil skip
(
  unset CMUX_HOST_HELPER_CACHE_ROOT CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR CMUX_NEXT_MOBILE_HOST_TARGET_DIR \
    CMUX_NEXT_SCREEN_HELPER_TARGET_DIR CMUX_TUI_CLIENT_TARGET_DIR CMUX_NEXT_ACPMUX_TARGET_DIR \
    CMUX_RELOAD_XCODEBUILD_SETTINGS CMUX_RELOAD_COMPILATION_CACHE CARGO_PROFILE_RELEASE_LTO \
    CARGO_PROFILE_RELEASE_CODEGEN_UNITS CMUX_CI_STEP_CLASS
  export HOME="$work/ephemeral-home"
  export SPLIT_SPRING_ACCOUNT_HOME="$work/account-home"
  export CI_SHARED_CACHE_DIR="$work/shared-cache"
  mkdir -p "$HOME" "$SPLIT_SPRING_ACCOUNT_HOME/Library/Caches" "$CI_SHARED_CACHE_DIR"
  # shellcheck disable=SC1091
  source "$work/helpers.sh"
  split_spring_configure_build_caches
  [[ "$CMUX_HOST_HELPER_CACHE_ROOT" == "$work/account-home/Library/Caches/cmux-nightly-next/host-caches" ]] || {
    echo "FAIL: unexpected CMUX_HOST_HELPER_CACHE_ROOT=$CMUX_HOST_HELPER_CACHE_ROOT" >&2; exit 1; }
  [[ "$CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR" == "$work/shared-cache/split-spring-cargo/optchat-chief" ]] || {
    echo "FAIL: unexpected chief target dir" >&2; exit 1; }
  [[ "$CMUX_NEXT_MOBILE_HOST_TARGET_DIR" == "$work/shared-cache/split-spring-cargo/cmux-mobile-host" ]] || {
    echo "FAIL: unexpected mobile target dir" >&2; exit 1; }
  [[ "$CMUX_NEXT_SCREEN_HELPER_TARGET_DIR" == "$work/shared-cache/split-spring-cargo/screen-sharing-helper" ]] || {
    echo "FAIL: unexpected screen target dir" >&2; exit 1; }
  [[ "$CMUX_TUI_CLIENT_TARGET_DIR" == "$work/shared-cache/cmux-tui-client-target" ]] || {
    echo "FAIL: unexpected tui target dir: $CMUX_TUI_CLIENT_TARGET_DIR" >&2; exit 1; }
  [[ -z "${CMUX_RELOAD_COMPILATION_CACHE:-}" ]] || { echo "FAIL: should leave CAS in reload.sh auto mode" >&2; exit 1; }
  [[ "$CARGO_PROFILE_RELEASE_LTO" == "thin" ]] || { echo "FAIL: missing thin LTO" >&2; exit 1; }
  [[ "$CARGO_PROFILE_RELEASE_CODEGEN_UNITS" == "16" ]] || { echo "FAIL: missing 16 CGUs" >&2; exit 1; }
  [[ "$CMUX_RELOAD_XCODEBUILD_SETTINGS" == *"DEBUG_INFORMATION_FORMAT=dwarf"* ]] || {
    echo "FAIL: missing DEBUG_INFORMATION_FORMAT=dwarf" >&2; exit 1; }
  [[ "$CMUX_RELOAD_XCODEBUILD_SETTINGS" == *"DWARF_DSYM_FILE_SHOULD_ACCOMPANY_PRODUCT=NO"* ]] || {
    echo "FAIL: missing DWARF_DSYM_FILE_SHOULD_ACCOMPANY_PRODUCT=NO" >&2; exit 1; }
)

# 2. Explicit caller overrides are preserved
(
  export CMUX_HOST_HELPER_CACHE_ROOT="$work/custom-helper"
  export CMUX_RELOAD_XCODEBUILD_SETTINGS="DEBUG_INFORMATION_FORMAT=dwarf-with-dsym OTHER_FLAG=1"
  export CMUX_RELOAD_COMPILATION_CACHE="0"
  export CARGO_PROFILE_RELEASE_LTO="fat"
  export CI_SHARED_CACHE_DIR="$work/shared-cache"
  # shellcheck disable=SC1091
  source "$work/helpers.sh"
  split_spring_configure_build_caches
  [[ "$CMUX_HOST_HELPER_CACHE_ROOT" == "$work/custom-helper" ]] || { echo "FAIL: overrode helper cache"; exit 1; }
  [[ "$CMUX_RELOAD_COMPILATION_CACHE" == "0" ]] || { echo "FAIL: overrode CAS setting"; exit 1; }
  [[ "$CARGO_PROFILE_RELEASE_LTO" == "fat" ]] || { echo "FAIL: overrode LTO setting"; exit 1; }
  [[ "$CMUX_RELOAD_XCODEBUILD_SETTINGS" == "DEBUG_INFORMATION_FORMAT=dwarf-with-dsym OTHER_FLAG=1" ]] || {
    echo "FAIL: overrode caller DEBUG_INFORMATION_FORMAT: $CMUX_RELOAD_XCODEBUILD_SETTINGS" >&2; exit 1; }
)

# 3. Pruning keeps pinned apps and caps unpinned apps to keep_unpinned
(
  # shellcheck disable=SC1091
  source "$work/helpers.sh"
  c="$work/apps"
  mkdir -p "$c/old1" "$c/old2" "$c/pinned" "$c/newest"
  touch -t 202601010101 "$c/old1/ok"
  touch -t 202601010102 "$c/old2/ok"
  touch -t 202601010103 "$c/pinned/ok"
  touch "$c/pinned/pin"
  touch "$c/newest/ok"
  split_spring_prune_app_cache "$c" 1
  [[ ! -d "$c/old1" && ! -d "$c/old2" ]] || { echo "FAIL: old unpinned entries not pruned"; exit 1; }
  [[ -d "$c/pinned" && -d "$c/newest" ]] || { echo "FAIL: pinned or newest entry pruned"; exit 1; }
)

echo "PASS split-spring-cache-env"
