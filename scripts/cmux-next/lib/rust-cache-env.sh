#!/usr/bin/env bash
# Shared opt-in/auto-detect helper for live host kache daemons and cross-channel
# Cargo incremental-disable unification across Rust helper and CI builds.
#
# Rule #0 (Yield-If-Set): if CMUX_RUST_CACHE=off, do nothing. If RUSTC_WRAPPER
# (or CARGO_BUILD_RUSTC_WRAPPER) is already set by the caller, preserve it
# untouched. When that active wrapper is a compiler cache (sccache or kache,
# including when wrapped inside cargo-giant-lock.sh), disable Cargo incremental
# across dev/release/test/bench profiles so Cargo never disables cache sharing
# via CARGO_PROFILE_*_INCREMENTAL=true (which takes precedence over
# CARGO_INCREMENTAL=0). Non-cache wrappers (e.g. rustc-parallel-acpmux.sh) keep
# their caller incremental settings untouched.
#
# Otherwise, if /opt/kache/kache is executable and the host kache daemon UNIX
# socket accepts a connection within 1 s, export RUSTC_WRAPPER and disable
# Cargo incremental across all profiles.
cmux_next_rust_cache_disable_incremental() {
  export CARGO_INCREMENTAL=0
  if [[ "${CARGO_PROFILE_DEV_INCREMENTAL:-}" != "false" && "${CARGO_PROFILE_DEV_INCREMENTAL:-}" != "0" ]]; then
    export CARGO_PROFILE_DEV_INCREMENTAL=false
  fi
  if [[ "${CARGO_PROFILE_RELEASE_INCREMENTAL:-}" != "false" && "${CARGO_PROFILE_RELEASE_INCREMENTAL:-}" != "0" ]]; then
    export CARGO_PROFILE_RELEASE_INCREMENTAL=false
  fi
  if [[ "${CARGO_PROFILE_TEST_INCREMENTAL:-}" != "false" && "${CARGO_PROFILE_TEST_INCREMENTAL:-}" != "0" ]]; then
    export CARGO_PROFILE_TEST_INCREMENTAL=false
  fi
  if [[ "${CARGO_PROFILE_BENCH_INCREMENTAL:-}" != "false" && "${CARGO_PROFILE_BENCH_INCREMENTAL:-}" != "0" ]]; then
    export CARGO_PROFILE_BENCH_INCREMENTAL=false
  fi
}

cmux_next_rust_cache_is_cache_wrapper() {
  local wrapper="${1:-}"
  [[ -n "$wrapper" ]] || return 1
  local base="${wrapper##*/}"
  case "$base" in
    sccache|kache) return 0 ;;
    cargo-giant-lock.sh)
      local inner="${CARGO_GROUPS_INNER_WRAPPER:-}"
      case "${inner##*/}" in
        sccache|kache) return 0 ;;
      esac
      ;;
  esac
  return 1
}

cmux_next_rust_cache_env() {
  if [[ "${CMUX_RUST_CACHE:-on}" == off ]]; then
    return 0
  fi
  local active_wrapper="${RUSTC_WRAPPER:-${CARGO_BUILD_RUSTC_WRAPPER:-}}"
  if [[ -n "$active_wrapper" ]]; then
    if cmux_next_rust_cache_is_cache_wrapper "$active_wrapper"; then
      cmux_next_rust_cache_disable_incremental
    fi
    return 0
  fi
  local kache_bin="${CMUX_KACHE_BIN:-/opt/kache/kache}"
  [[ -x "$kache_bin" ]] || return 0
  local kache_sock="${CMUX_KACHE_SOCKET:-}"
  if [[ -z "$kache_sock" ]]; then
    case "${OSTYPE:-}" in
      darwin*) kache_sock="/var/run/kache/daemon.sock" ;;
      *)       kache_sock="/run/kache/daemon.sock" ;;
    esac
  fi
  [[ -S "$kache_sock" ]] || return 0
  if command -v python3 >/dev/null 2>&1 && python3 -I -c '
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(1.0)
try:
    s.connect(sys.argv[1])
finally:
    s.close()
' "$kache_sock" 2>/dev/null; then
    export RUSTC_WRAPPER="$kache_bin"
    cmux_next_rust_cache_disable_incremental
  fi
}
