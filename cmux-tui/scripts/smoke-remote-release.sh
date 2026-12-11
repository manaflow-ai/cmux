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

"$BIN" server start \
  --session release-smoke \
  --socket "$RUN_DIR/mux.sock" \
  --remote-state-dir "$RUN_DIR/daemon-state" \
  --remote-link-socket "$RUN_DIR/link.sock" \
  --remote-admin-socket "$RUN_DIR/admin.sock" \
  >"$RUN_DIR/daemon.stdout.log" \
  2>"$RUN_DIR/daemon.stderr.log" &
DAEMON_PID=$!

# A deadline, not a count of sleeps: a loaded runner can take more than ten
# seconds to start the release daemon (run 48410365530), and a daemon that
# dies still fails at once through the kill -0 check below.
LINK_WAIT_SECONDS="${CMUX_TUI_SMOKE_LINK_WAIT_SECONDS:-60}"
LINK_DEADLINE=$((SECONDS + LINK_WAIT_SECONDS))
while (( SECONDS < LINK_DEADLINE )); do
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
  echo "release daemon did not publish its Unix link within ${LINK_WAIT_SECONDS}s" >&2
  exit 1
fi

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
