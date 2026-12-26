#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: $0 /path/to/release/cmux-tui" >&2
  exit 2
fi

BIN_DIR="$(cd "$(dirname "$1")" && pwd)"
BIN="$BIN_DIR/$(basename "$1")"
RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cmux-remote-release-smoke.XXXXXX")"
DAEMON_PID=""
export HOME="$RUN_DIR/home"
export XDG_CACHE_HOME="$RUN_DIR/xdg-cache"
export XDG_CONFIG_HOME="$RUN_DIR/xdg-config"
export XDG_DATA_HOME="$RUN_DIR/xdg-data"
export XDG_STATE_HOME="$RUN_DIR/xdg-state"
mkdir -p "$HOME" "$XDG_CACHE_HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"

cleanup() {
  if [[ -n "$DAEMON_PID" ]]; then
    kill "$DAEMON_PID" 2>/dev/null || true
    wait "$DAEMON_PID" 2>/dev/null || true
  fi
  rm -rf "$RUN_DIR"
}
trap cleanup EXIT

# Every malloc of a Linux package is mimalloc's, C code's too (crates/cmux-tui/src/one_allocator.rs).
if [[ "$(uname -s)" == Linux ]] && ! "$BIN" __one-allocator >&2; then
  echo "the release binary allocates from more than one allocator" >&2
  exit 1
fi
# Ten days of opening and closing terminals, in half a minute, leave the daemon as big as two did.
if [[ "$(uname -s)" == Linux ]] && ! python3 "$(dirname "${BASH_SOURCE[0]}")/smoke-daemon-memory.py" "$BIN" >&2; then
  echo "the release daemon keeps memory it is done with" >&2
  exit 1
fi

"$BIN" server start \
  --session release-smoke \
  --socket "$RUN_DIR/mux.sock" \
  --remote-state-dir "$RUN_DIR/daemon-state" \
  --remote-link-socket "$RUN_DIR/link.sock" \
  --remote-admin-socket "$RUN_DIR/admin.sock" \
  >"$RUN_DIR/daemon.stdout.log" \
  2>"$RUN_DIR/daemon.stderr.log" &
DAEMON_PID=$!

# The link socket comes after the daemon's start. The old bound was 200 x 0.05 s sleeps (about 10 s); on
# 2026-12-09 the x86_64-unknown-linux-musl leg's daemon took 9015 ms to its first answer
# (registry.session_locks 6100 ms), so the smoke failed twice in a row, tree 05d93555 was never published,
# and NIGHTLY stopped publishing. The smoke checks the remote transport, not start time: wait on a
# wall-clock deadline and print how long it took.
LINK_WAIT_SECONDS="${CMUX_TUI_RELEASE_SMOKE_LINK_SECONDS:-90}"
LINK_WAIT_START=$SECONDS
while (( SECONDS - LINK_WAIT_START < LINK_WAIT_SECONDS )); do
  [[ -S "$RUN_DIR/link.sock" ]] && break
  if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
    cat "$RUN_DIR/daemon.stderr.log" >&2
    echo "release daemon exited before publishing its Unix link" >&2
    exit 1
  fi
  sleep 0.05
done

if [[ ! -S "$RUN_DIR/link.sock" ]]; then
  cat "$RUN_DIR/daemon.stderr.log" >&2
  echo "release daemon did not publish its Unix link within ${LINK_WAIT_SECONDS} s" >&2
  exit 1
fi
echo "release daemon published its Unix link after $(( SECONDS - LINK_WAIT_START )) s" >&2

if ! timeout --kill-after=2s 20s "$BIN" remote rpc \
  "unix://$RUN_DIR/link.sock" \
  --state-dir "$RUN_DIR/client-state" \
  --lanes single \
  --connect-timeout-seconds 10 \
  --request '{"type":"capabilities"}' \
  >"$RUN_DIR/rpc.json" \
  2>"$RUN_DIR/rpc.stderr.log"; then
  cat "$RUN_DIR/daemon.stderr.log" >&2
  cat "$RUN_DIR/rpc.stderr.log" >&2
  echo "release client did not complete a trusted Unix RPC" >&2
  exit 1
fi

if ! grep -q '"type":"capabilities"' "$RUN_DIR/rpc.json" \
  || ! grep -q '"capabilities":\[' "$RUN_DIR/rpc.json"; then
  cat "$RUN_DIR/rpc.json" >&2
  echo "release RPC returned an unexpected response" >&2
  exit 1
fi
