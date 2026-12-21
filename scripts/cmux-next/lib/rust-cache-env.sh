#!/usr/bin/env bash
# Shared opt-in/auto-detect helper for live host kache daemons across Rust helper builds.
#
# Rule #0 (Yield-If-Set): if RUSTC_WRAPPER is already set by the caller (e.g. sccache,
# rustc-parallel-acpmux.sh, or a custom kache config) or CMUX_RUST_CACHE=off, do nothing.
# Otherwise, if /opt/kache/kache is executable and the host kache daemon UNIX socket
# accepts a connection within 1 s, export RUSTC_WRAPPER and disable Cargo incremental
# (including CARGO_PROFILE_RELEASE_INCREMENTAL=false, which takes precedence over
# CARGO_INCREMENTAL=0 in Cargo for --release builds).
cmux_next_rust_cache_env() {
  if [[ -n "${RUSTC_WRAPPER:-}" || "${CMUX_RUST_CACHE:-on}" == off ]]; then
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
    export CARGO_INCREMENTAL=0
    if [[ "${CARGO_PROFILE_RELEASE_INCREMENTAL:-}" != "false" && "${CARGO_PROFILE_RELEASE_INCREMENTAL:-}" != "0" ]]; then
      export CARGO_PROFILE_RELEASE_INCREMENTAL=false
    fi
  fi
}
