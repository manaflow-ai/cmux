#!/usr/bin/env bash
# Build and stage the cmux agent server (`agent-engine` web + server bundle)
# for cmux-next.
#
# CI and fleet reload jobs call this script (preserving the historical
# `build-acpmux.sh` entrypoint invoked by fleet component builders). It keeps
# a commit-addressed staged directory under `agent-engine/target/hosted/agent-server`
# so tagged reloads reuse the result without rebuilding. Works on both Linux
# build hosts (x86_64/arm64) and macOS. Never builds when `--cached-only` is used.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

usage() {
  sed -n '2,9p' "$0" | sed 's/^# //'
  cat <<'USAGE'

Usage: build-acpmux.sh [--output PATH] [--cached-only] [--print-path] [--check-build-allowed]
  --check-build-allowed  exit 0 when this host may build agent-server on a miss
Environment:
  CMUX_AGENT_SERVER_STAGE  prebuilt staged agent-server directory to reuse
  CMUX_AGENT_SERVER_CACHE  cache root (default: agent-engine/target/hosted/agent-server)
USAGE
}

build_allowed() { [[ -n "${CI:-}${GITHUB_ACTIONS:-}${CMUX_FLEET_BUILD_TAG:-}${NX_JOB_ID:-}${CMUX_AGENT_SERVER_ALLOW_BUILD:-}" ]]; }
cached_only=0
print_path=0
output=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output) output="${2:?missing path after --output}"; shift 2 ;;
    --cached-only) cached_only=1; shift ;;
    --print-path) print_path=1; shift ;;
    --check-build-allowed) build_allowed; exit $? ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

engine_root="$repo_root/agent-engine"
[[ -f "$engine_root/package.json" && -f "$engine_root/apps/server/package.json" ]] || {
  echo "error: in-tree agent-engine is missing at $engine_root" >&2
  exit 1
}

source_commit="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || echo "dev")"
cache_root="${CMUX_AGENT_SERVER_CACHE:-${CMUX_NEXT_ACPMUX_CACHE:-$engine_root/target/hosted/agent-server}}"
cache_dir="$cache_root/in-tree-$source_commit/agent-server"
cache_ref="$cache_dir.ref"

sha256_of() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

is_staged_valid() {
  local dir="$1"
  [[ -d "$dir" && -x "$dir/run-server.sh" && -f "$dir/dist/bin.mjs" && -d "$dir/dist/client" ]]
}

write_run_server_script() {
  local dest="$1/run-server.sh"
  cat > "$dest" <<'EOF_RUN'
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
EOF_RUN
  chmod 755 "$dest"
}

copy_stage_to_output() {
  local src_dir="$1" dst="$2"
  rm -rf "$dst"
  mkdir -p "$(dirname "$dst")"
  cp -PR "$src_dir" "$dst"
  if [[ -f "$src_dir.ref" ]]; then
    cp -f "$src_dir.ref" "$dst.ref"
  fi
}

# Seed from an explicit prebuilt stage if supplied.
if [[ -n "${CMUX_AGENT_SERVER_STAGE:-}" ]] && is_staged_valid "$CMUX_AGENT_SERVER_STAGE" && ! is_staged_valid "$cache_dir"; then
  mkdir -p "$(dirname "$cache_dir")"
  rm -rf "$cache_dir.tmp.$$"
  cp -R "$CMUX_AGENT_SERVER_STAGE" "$cache_dir.tmp.$$"
  mv -f "$cache_dir.tmp.$$" "$cache_dir"
  printf '%s\n' "commit=$source_commit" "source=stage-override" "sha256=$(sha256_of "$cache_dir/dist/bin.mjs")" > "$cache_ref"
fi

# Seed from a fleet-built app bundle when NX_APP is provided.
if [[ -n "${NX_APP:-}" ]] && ! is_staged_valid "$cache_dir"; then
  app_stage="$NX_APP/Contents/Resources/agent-server"
  app_commit="$(awk -F= '$1 == "commit" { print $2; exit }' "$app_stage/agent-server.version" 2>/dev/null || true)"
  if is_staged_valid "$app_stage" && [[ "$app_commit" == "$source_commit" ]]; then
    mkdir -p "$(dirname "$cache_dir")"
    rm -rf "$cache_dir.tmp.$$"
    cp -R "$app_stage" "$cache_dir.tmp.$$"
    mv -f "$cache_dir.tmp.$$" "$cache_dir"
    printf '%s\n' "commit=$source_commit" "source=nx-app" "sha256=$(sha256_of "$cache_dir/dist/bin.mjs")" > "$cache_ref"
    echo "agent-server from NX_APP $NX_APP" >&2
  fi
fi

# Reuse an already-built in-tree dist only when it was already cleanly staged into $cache_dir.
if is_staged_valid "$cache_dir"; then
  if [[ "$print_path" -eq 1 ]]; then
    printf '%s\n' "$cache_dir"
  else
    echo "agent-server already cached at $cache_dir"
  fi
  if [[ -n "$output" && "$output" != "$cache_dir" ]]; then
    copy_stage_to_output "$cache_dir" "$output"
  fi
  exit 0
fi

if [[ "$cached_only" -eq 1 ]]; then
  [[ "$print_path" -eq 1 ]] || echo "error: no cached agent-server at $cache_dir" >&2
  exit 1
fi

build_allowed || {
  echo "error: agent-server is not cached; build on CI/fleet/Freestyle or set CMUX_AGENT_SERVER_STAGE" >&2
  exit 1
}

resolve_pnpm() {
  if command -v pnpm >/dev/null 2>&1; then
    printf '%s\n' "pnpm"
  elif [[ -x "$HOME/.vite-plus/fallback-bin/pnpm" ]]; then
    printf '%s\n' "$HOME/.vite-plus/fallback-bin/pnpm"
  elif command -v npx >/dev/null 2>&1; then
    printf '%s\n' "npx --yes pnpm@12.14.0"
  elif command -v corepack >/dev/null 2>&1; then
    export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
    printf '%s\n' "corepack pnpm"
  else
    return 1
  fi
}

command -v node >/dev/null 2>&1 || { echo "error: node is required to build agent-server" >&2; exit 1; }
pnpm_cmd="$(resolve_pnpm || true)"
[[ -n "$pnpm_cmd" ]] || { echo "error: pnpm, corepack, or npx is required to build agent-server" >&2; exit 1; }

echo "==> building agent-engine (web + server) for $source_commit" >&2
(
  cd "$engine_root"
  # shellcheck disable=SC2086
  $pnpm_cmd install --no-frozen-lockfile
  # shellcheck disable=SC2086
  T3CODE_WEB_SOURCEMAP=false $pnpm_cmd --filter @t3tools/web build
  # shellcheck disable=SC2086
  $pnpm_cmd --filter t3 build:bundle
  mkdir -p "$engine_root/apps/server/dist/client"
  cp -R "$engine_root/apps/web/dist/." "$engine_root/apps/server/dist/client/"
)

[[ -f "$engine_root/apps/server/dist/bin.mjs" ]] || {
  echo "error: agent-engine build did not produce apps/server/dist/bin.mjs" >&2
  exit 1
}
[[ -d "$engine_root/apps/server/dist/client" ]] || {
  echo "error: agent-engine build did not produce apps/server/dist/client" >&2
  exit 1
}

# Stage ONLY the minimal hoisted runtime-external dependencies required by dist/bin.mjs
# (never dereference pnpm's workspace node_modules with `cp -RL`).
target_os="${CMUX_AGENT_SERVER_TARGET_OS:-darwin}"
case "${CMUX_NEXT_ACPMUX_ARCHS:-arm64}" in
  x86_64|x64) target_cpu="x64" ;;
  *) target_cpu="arm64" ;;
esac
case "$(uname -s)" in
  Darwin) host_os="darwin" ;;
  Linux) host_os="linux" ;;
  *) host_os="linux" ;;
esac

stage_helper="$repo_root/scripts/cmux-next/stage-agent-server-externals.mjs"
[[ -f "$stage_helper" ]] || {
  echo "error: missing staging helper $stage_helper" >&2
  exit 1
}

stage_tmp="$(mktemp -d "${TMPDIR:-/tmp}/cmux-agent-server-stage.XXXXXX")"
trap 'rm -rf "$stage_tmp"' EXIT

echo "==> staging runtime-external node_modules for ${target_os}-${target_cpu}" >&2
node "$stage_helper" --prepare \
  --engine-root "$engine_root" \
  --stage-dir "$stage_tmp" \
  --target-os "$target_os" \
  --target-cpu "$target_cpu" \
  --host-os "$host_os"

(
  cd "$stage_tmp"
  # shellcheck disable=SC2086
  $pnpm_cmd install --prod --no-frozen-lockfile
)

mkdir -p "$stage_tmp/dist"
cp -PR "$engine_root/apps/server/dist/." "$stage_tmp/dist/"

node "$stage_helper" --prune \
  --engine-root "$engine_root" \
  --stage-dir "$stage_tmp" \
  --target-os "$target_os" \
  --target-cpu "$target_cpu" \
  --host-os "$host_os"

write_run_server_script "$stage_tmp"

stage_kb="$(du -sk "$stage_tmp" | awk '{print $1}')"
stage_human="$(du -sh "$stage_tmp" | awk '{print $1}')"
echo "==> staged agent-server size: $stage_human (${stage_kb} KiB)" >&2
max_stage_kb="${CMUX_AGENT_SERVER_MAX_STAGE_KB:-524288}"
if [[ "$stage_kb" -gt "$max_stage_kb" ]]; then
  echo "error: staged agent-server (${stage_human}) exceeds ${max_stage_kb} KiB cap" >&2
  du -sh "$stage_tmp"/* "$stage_tmp"/node_modules/* 2>/dev/null | sort -hr | head -n 20 >&2 || true
  exit 1
fi

mkdir -p "$(dirname "$cache_dir")"
staged="$cache_dir.tmp.$$"
rm -rf "$staged" "$cache_dir"
cp -PR "$stage_tmp" "$staged"
rm -rf "$stage_tmp"
trap - EXIT
mv -f "$staged" "$cache_dir"
printf '%s\n' "commit=$source_commit" "source=in-tree" "sha256=$(sha256_of "$cache_dir/dist/bin.mjs")" > "$cache_ref"

# On CI/fleet builders, reclaim workspace build node_modules and intermediate dist
# immediately so downstream app bundling and zip steps keep ample free disk.
if [[ -n "${CI:-}${GITHUB_ACTIONS:-}${CMUX_FLEET_BUILD_TAG:-}${NX_JOB_ID:-}" && "${CMUX_AGENT_SERVER_KEEP_BUILD_DEPS:-0}" != "1" ]]; then
  rm -rf \
    "$engine_root/node_modules" \
    "$engine_root"/apps/*/node_modules \
    "$engine_root"/packages/*/node_modules \
    "$engine_root/apps/web/dist" \
    "$engine_root/apps/server/dist"
  echo "==> reclaimed agent-engine build node_modules" >&2
fi

if [[ -n "$output" && "$output" != "$cache_dir" ]]; then
  copy_stage_to_output "$cache_dir" "$output"
  [[ "$print_path" -eq 1 ]] && printf '%s\n' "$output"
  echo "built agent-server at $output" >&2
elif [[ "$print_path" -eq 1 ]]; then
  printf '%s\n' "$cache_dir"
else
  echo "built agent-server at $cache_dir" >&2
fi
