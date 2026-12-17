#!/usr/bin/env bash
# The live web UI of a tagged DEV build (`reload.sh --tag T --launch`, on by default): this
# checkout's webviews Vite server on a port of its own, which the tagged app loads every page and
# the agent chat from (CMUX_NEXT_PAGES_DEV_URL and CMUX_NEXT_AGENT_PANE_DEV_URL in its launch
# environment; Debug builds only, PageDevServer.swift). A save under webviews/src/ then shows in the
# running DEV app in about a second, React state kept, with no rebuild and no relaunch.
#
#   dev-live-web.sh port  [--tree DIR]   # the port this checkout's server uses (picks a free one)
#   dev-live-web.sh start [--tree DIR] [--port N]
#                                        # start the server, or reuse the one running; prints its URL
#   dev-live-web.sh url   [--tree DIR]   # the running server's URL; exit 1 when none answers
#   dev-live-web.sh stop  [--tree DIR]
#   dev-live-web.sh status [--tree DIR]
#
# One server per checkout, shared by all of its tags. It never writes ~/.config/cmux-next/web-dev.json,
# which every running cmux NEXT app watches (a NIGHTLY included): it runs web-overlay.sh with a state
# and config folder of this checkout's own, so the pick web-overlay.sh writes lands in a file no app
# reads, and only the app launched with the variables loads this server. `cmux live start` is the
# path for the app you use every day (docs/cmux-next/hot-reload.md).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
usage() { awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"; exit "${1:-0}"; }

cmd="${1:-}"; [[ -n "$cmd" ]] || usage 1; shift
tree="$ROOT" port=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --tree) tree="$2"; shift 2 ;;
    --port) port="$2"; shift 2 ;;
    -h|--help) usage 0 ;;
    *) usage 1 ;;
  esac
done
tree="$(cd "$tree" && pwd -P)"
[[ -f "$tree/webviews/package.json" ]] || { echo "dev-live-web: no webviews/ in $tree" >&2; exit 1; }

key="$(printf '%s' "$tree" | shasum | cut -c1-12)"
state="${CMUX_DEV_LIVE_WEB_STATE_DIR:-$HOME/Library/Caches/cmux-next/dev-live-web}/$key"
mkdir -p "$state"
# web-bundle-key.py is the build's source-of-truth for every web input, including uncommitted
# files and the catalogs that gen-strings.mjs turns into ignored generated sources. Keep one key per
# running server so a later DEV start cannot silently reuse a server from an older checkout state.
source_key_file="$state/source.key"
# web-overlay.sh's own folders, kept apart from `cmux live`'s (its state, its web-dev.json, its overlay).
export CMUX_WEB_SLOT_STATE_DIR="$state/slot"
export CMUX_NEXT_CONFIG_FILE="$state/config/cmux-next.json"
export CMUX_WEB_OVERLAY_DIR="$state/overlay"
# The DEV app is built from this tree, so its web ABI is the tree's own: no installed app to check against.
export CMUX_WEB_OVERLAY_APP="$state/no-app"
# The React Compiler transform cache is keyed by each file's text, so every checkout shares `cmux live`'s.
export CMUX_VITE_TRANSFORM_CACHE="${CMUX_VITE_TRANSFORM_CACHE:-$HOME/Library/Caches/cmux-next/web-slot/transforms}"

answers() { curl -fsS -o /dev/null --max-time 3 "http://127.0.0.1:$1/agent-pane/index.html" 2>/dev/null; }

source_key() {
  python3 "$tree/scripts/cmux-next/web-bundle-key.py" "$tree" --source
}

# Whether the server web-overlay.sh started for this tree still runs on port $1.
ours() {
  local pid
  [[ "$(cat "$CMUX_WEB_SLOT_STATE_DIR/dev-server.tree" 2>/dev/null)" == "$tree:$1" ]] || return 1
  pid="$(cat "$CMUX_WEB_SLOT_STATE_DIR/dev-server.pid" 2>/dev/null)"
  [[ "$pid" =~ ^[0-9]+$ && "$(basename "$(ps -o comm= -p "$pid" 2>/dev/null)")" == bun ]]
}

# The port: the one recorded while its server is ours or nothing holds it, else the first free one
# from a spot this tree's path picks in 4300-4699 (a port another server answers on is never used:
# web-overlay.sh would take that server, another tree's, for this one).
pick_port() {
  local recorded p i
  recorded="$(cat "$state/port" 2>/dev/null || true)"
  if [[ "$recorded" =~ ^[0-9]+$ ]] && { ours "$recorded" || ! answers "$recorded"; }; then
    echo "$recorded"; return
  fi
  p=$((4300 + 16#${key:0:6} % 400))
  for i in $(seq 0 39); do
    local candidate=$((4300 + (p - 4300 + i) % 400))
    if ! answers "$candidate" && ! lsof -nP -iTCP:"$candidate" -sTCP:LISTEN >/dev/null 2>&1; then
      echo "$candidate" >"$state/port"; echo "$candidate"; return
    fi
  done
  echo "dev-live-web: no free port in 4300-4699" >&2; exit 1
}

case "$cmd" in
  port)
    pick_port
    ;;
  start)
    [[ -n "$port" ]] || port="$(pick_port)"
    echo "$port" >"$state/port"
    # One start at a time per tree (two tags of one checkout reloading together): a later one waits.
    lock="$state/start.lock"
    for _ in $(seq 1 300); do
      mkdir "$lock" 2>/dev/null && break
      # A lock older than 10 minutes belongs to a start that died.
      if [[ -n "$(find "$lock" -maxdepth 0 -mmin +10 2>/dev/null)" ]]; then rmdir "$lock" 2>/dev/null || true; continue; fi
      sleep 1
    done
    trap 'rmdir "$lock" 2>/dev/null || true' EXIT
    current_source_key="$(source_key)"
    recorded_source_key="$(cat "$source_key_file" 2>/dev/null || true)"
    if ours "$port" && answers "$port" && [[ "$recorded_source_key" == "$current_source_key" ]]; then
      echo "dev-live-web: http://127.0.0.1:$port/ from $tree (already running)"
    else
      if ours "$port" && answers "$port"; then
        echo "dev-live-web: web sources changed; restarting the dev server"
        bash "$tree/scripts/cmux-next/web-overlay.sh" server off >/dev/null 2>&1 || true
      fi
      if ! bash "$tree/scripts/cmux-next/web-overlay.sh" server --local --worktree "$tree" --port "$port" >"$state/start.log" 2>&1; then
        echo "dev-live-web: the dev server did not start (log: $state/start.log)" >&2
        tail -n 5 "$state/start.log" >&2 || true
        exit 1
      fi
      echo "dev-live-web: http://127.0.0.1:$port/ from $tree (log: $CMUX_WEB_SLOT_STATE_DIR/dev-server.log)"
      printf '%s\n' "$current_source_key" >"$source_key_file"
    fi
    echo "http://127.0.0.1:$port/"
    ;;
  url)
    port="$(cat "$state/port" 2>/dev/null || true)"
    [[ "$port" =~ ^[0-9]+$ ]] && ours "$port" && answers "$port" || exit 1
    echo "http://127.0.0.1:$port/"
    ;;
  stop)
    bash "$tree/scripts/cmux-next/web-overlay.sh" server off >/dev/null 2>&1 || true
    rm -f "$source_key_file"
    echo "dev-live-web: stopped the dev server of $tree"
    ;;
  status)
    port="$(cat "$state/port" 2>/dev/null || true)"
    if [[ "$port" =~ ^[0-9]+$ ]] && ours "$port" && answers "$port"; then
      echo "running: http://127.0.0.1:$port/ from $tree (log: $CMUX_WEB_SLOT_STATE_DIR/dev-server.log)"
    else
      echo "not running for $tree"
    fi
    ;;
  *) usage 1 ;;
esac
