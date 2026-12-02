#!/usr/bin/env bash
# Xcode "Bundle agent-server" phase (historically "Bundle acpmux") for cmux-next.
# Copies the staged agent-engine server (`dist/bin.mjs`, `dist/claude-history-worker.mjs`,
# `dist/client/`, `run-server.sh`, and runtime `node_modules/`) into
# `$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/agent-server/`.
# Never triggers a heavy build during an ordinary local Xcode compile.
set -euo pipefail

repo_root="${SRCROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
resources_dir="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}"
dest_dir="$resources_dir/agent-server"
legacy_bin_dir="$resources_dir/bin"

# Compatibility shim for bundle manifests/tools that still inspect Contents/Resources/bin/acpmux.
write_legacy_compat_shim() {
  mkdir -p "$legacy_bin_dir"
  cat > "$legacy_bin_dir/acpmux" <<'EOF_COMPAT'
#!/usr/bin/env bash
# Compatibility shim forwarding to the bundled cmux agent-server.
set -euo pipefail
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$script_dir/../agent-server/run-server.sh" "$@"
EOF_COMPAT
  chmod 755 "$legacy_bin_dir/acpmux"
  cp -f "$dest_dir/agent-server.version" "$legacy_bin_dir/acpmux.version"
}

src_dir=""
if [[ -n "${CMUX_AGENT_SERVER_DIR:-}" && -d "${CMUX_AGENT_SERVER_DIR}" ]]; then
  src_dir="$CMUX_AGENT_SERVER_DIR"
elif [[ -n "${CMUX_AGENT_SERVER_STAGE:-}" && -d "${CMUX_AGENT_SERVER_STAGE}" ]]; then
  src_dir="$CMUX_AGENT_SERVER_STAGE"
elif [[ -n "${CMUX_NEXT_ACPMUX_BIN:-}" && -d "${CMUX_NEXT_ACPMUX_BIN}" ]]; then
  src_dir="$CMUX_NEXT_ACPMUX_BIN"
else
  cached="$("$repo_root/scripts/cmux-next/build-acpmux.sh" --cached-only --print-path 2>/dev/null || true)"
  if [[ -n "$cached" && -d "$cached" ]]; then
    src_dir="$cached"
  fi
fi

commit="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || echo unknown)"
source_kind="none"

rm -rf "$dest_dir"
mkdir -p "$dest_dir"

if [[ -n "$src_dir" && -f "$src_dir/dist/bin.mjs" ]]; then
  cp -PR "$src_dir/." "$dest_dir/"
  chmod 755 "$dest_dir/run-server.sh"
  if [[ -f "$src_dir.ref" ]]; then
    commit="$(awk -F= '$1 == "commit" { print $2; exit }' "$src_dir.ref" 2>/dev/null || echo "$commit")"
    source_kind="$(awk -F= '$1 == "source" { print $2; exit }' "$src_dir.ref" 2>/dev/null || echo staged)"
  else
    source_kind="staged"
  fi
  cat > "$dest_dir/agent-server.version" <<EOF_VERSION
commit=$commit
source=$source_kind
mode=agent-engine
EOF_VERSION
  write_legacy_compat_shim
  bundled_size="$(du -sh "$dest_dir" 2>/dev/null | awk '{print $1}' || echo unknown)"
  echo "bundled agent-server ($source_kind, $commit, $bundled_size) into $dest_dir"
elif [[ "${CONFIGURATION:-Debug}" == Release && "${CMUX_AGENT_SERVER_ALLOW_MISSING:-0}" != "1" ]]; then
  echo "error: staged agent-server not found for Release bundle; run scripts/cmux-next/build-acpmux.sh or set CMUX_AGENT_SERVER_DIR" >&2
  exit 1
else
  # Debug / local compile without a prebuilt agent-server: emit a clear stub run-server.sh
  # so the Xcode outputPaths contract is satisfied and CMUX_AGENT_SERVER_DIR can override at runtime.
  cat > "$dest_dir/run-server.sh" <<'EOF_STUB'
#!/usr/bin/env bash
echo "error: agent-server bundle was not staged at build time; run scripts/cmux-next/build-acpmux.sh or set CMUX_AGENT_SERVER_DIR" >&2
exit 1
EOF_STUB
  chmod 755 "$dest_dir/run-server.sh"
  cat > "$dest_dir/agent-server.version" <<EOF_VERSION
commit=$commit
source=unstaged-debug
mode=agent-engine
EOF_VERSION
  write_legacy_compat_shim
  echo "note: agent-server not staged; wrote debug placeholder at $dest_dir (set CMUX_AGENT_SERVER_DIR or run build-acpmux.sh)"
fi
