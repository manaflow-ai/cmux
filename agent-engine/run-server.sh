#!/usr/bin/env bash
# Launcher for cmux agent-engine server.
# Resolves a compatible Node.js (>= 22.16) and execs dist/bin.mjs.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

is_compatible_node() {
  local bin="$1"
  [[ -x "$bin" ]] || return 1
  local ver
  ver="$("$bin" -p 'process.versions.node' 2>/dev/null || true)"
  [[ -n "$ver" ]] || return 1
  local major minor
  IFS='.' read -r major minor _ <<<"$ver"
  [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] || return 1
  if (( major > 22 )); then
    return 0
  fi
  if (( major == 22 && minor >= 16 )); then
    return 0
  fi
  return 1
}

find_node() {
  local candidate=""

  # 1. Explicit override or bundled node next to the launcher / app bundle.
  for candidate in \
    "${CMUX_AGENT_ENGINE_NODE:-}" \
    "${CMUX_BUNDLED_NODE:-}" \
    "$SCRIPT_DIR/bin/node" \
    "$SCRIPT_DIR/../bin/node" \
    "$HOME/.vite-plus/bin/node" \
    "/opt/homebrew/bin/node" \
    "/usr/local/bin/node"
  do
    if [[ -n "$candidate" ]] && is_compatible_node "$candidate"; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  # 2. Volta shims
  for candidate in \
    "${VOLTA_HOME:-$HOME/.volta}/bin/node"
  do
    if is_compatible_node "$candidate"; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  # 3. nvm / fnm / mise versioned installs (highest version first)
  local versioned=()
  local dir
  for dir in \
    "${NVM_DIR:-$HOME/.nvm}/versions/node" \
    "${FNM_DIR:-$HOME/.local/share/fnm}/node-versions" \
    "$HOME/Library/Application Support/fnm/node-versions" \
    "${MISE_DATA_DIR:-$HOME/.local/share/mise}/installs/node"
  do
    if [[ -d "$dir" ]]; then
      while IFS= read -r candidate; do
        [[ -n "$candidate" ]] && versioned+=("$candidate")
      done < <(find "$dir" -maxdepth 3 -type f -name node -path '*/bin/node' 2>/dev/null | sort -rV)
    fi
  done
  for candidate in "${versioned[@]:-}"; do
    if [[ -n "$candidate" ]] && is_compatible_node "$candidate"; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  # 4. PATH fallback
  if candidate="$(command -v node 2>/dev/null || true)" && [[ -n "$candidate" ]] && is_compatible_node "$candidate"; then
    printf '%s\n' "$candidate"
    return 0
  fi

  return 1
}

NODE_BIN="$(find_node || true)"
if [[ -z "$NODE_BIN" ]]; then
  echo "cmux agent-engine requires Node.js >= 22.16 (checked bundled bin/node, Homebrew, /usr/local, nvm, fnm, volta, mise, PATH)." >&2
  exit 1
fi

ENTRY=""
for candidate in \
  "$SCRIPT_DIR/dist/bin.mjs" \
  "$SCRIPT_DIR/apps/server/dist/bin.mjs"
do
  if [[ -f "$candidate" ]]; then
    ENTRY="$candidate"
    break
  fi
done

if [[ -z "$ENTRY" ]]; then
  echo "cmux agent-engine server bundle not found (expected dist/bin.mjs or apps/server/dist/bin.mjs under $SCRIPT_DIR)." >&2
  exit 1
fi

exec "$NODE_BIN" "$ENTRY" "$@"
