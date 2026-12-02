#!/usr/bin/env bash
# Launches the bundled cmux agent-server (Node.js ESM server + web client).
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

find_node() {
  if [[ -n "${CMUX_AGENT_SERVER_NODE:-}" && -x "${CMUX_AGENT_SERVER_NODE}" ]]; then
    printf '%s\n' "$CMUX_AGENT_SERVER_NODE"
    return 0
  fi
  if [[ -x "$script_dir/bin/node" ]]; then
    printf '%s\n' "$script_dir/bin/node"
    return 0
  fi
  for candidate in \
    "$(command -v node 2>/dev/null || true)" \
    "$HOME/.vite-plus/bin/node" \
    "/opt/homebrew/bin/node" \
    "/usr/local/bin/node" \
    "$HOME/.volta/bin/node" \
    "$HOME/.local/share/mise/shims/node" \
    "$HOME/.asdf/shims/node"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  if [[ -d "$HOME/.nvm/versions/node" ]]; then
    local nvm_node
    nvm_node="$(ls -1d "$HOME/.nvm/versions/node"/*/bin/node 2>/dev/null | sort -V | tail -n 1 || true)"
    if [[ -n "$nvm_node" && -x "$nvm_node" ]]; then
      printf '%s\n' "$nvm_node"
      return 0
    fi
  fi
  return 1
}

node_bin="$(find_node || true)"
if [[ -z "$node_bin" ]]; then
  echo "error: cmux agent-server requires Node.js (>=22.16) on PATH or bundled at $script_dir/bin/node" >&2
  exit 127
fi

# Normalize --t3-home <path> to --base-dir <path> and export T3CODE_HOME / CMUX_AGENT_SERVER_HOME.
args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --t3-home)
      if [[ $# -lt 2 ]]; then
        echo "error: --t3-home requires a path" >&2
        exit 2
      fi
      export T3CODE_HOME="$2"
      export CMUX_AGENT_SERVER_HOME="$2"
      args+=("--base-dir" "$2")
      shift 2
      ;;
    --t3-home=*)
      val="${1#--t3-home=}"
      export T3CODE_HOME="$val"
      export CMUX_AGENT_SERVER_HOME="$val"
      args+=("--base-dir" "$val")
      shift
      ;;
    *)
      args+=("$1")
      shift
      ;;
  esac
done

if [[ -n "${CMUX_AGENT_SERVER_HOME:-}" && -z "${T3CODE_HOME:-}" ]]; then
  export T3CODE_HOME="$CMUX_AGENT_SERVER_HOME"
fi

if [[ "${CMUX_TELEMETRY_ENABLED:-}" == "0" || "${CMUX_TELEMETRY_ENABLED:-}" == "false" ]]; then
  export T3CODE_TELEMETRY_ENABLED=false
elif [[ "${CMUX_TELEMETRY_ENABLED:-}" == "1" || "${CMUX_TELEMETRY_ENABLED:-}" == "true" ]]; then
  export T3CODE_TELEMETRY_ENABLED=true
fi

export NODE_PATH="$script_dir/node_modules${NODE_PATH:+:$NODE_PATH}"
cd "$script_dir"
exec "$node_bin" "$script_dir/dist/bin.mjs" start "${args[@]}"
